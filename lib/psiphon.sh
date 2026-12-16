#!/usr/bin/env bash

# Reviewed v1.3 installer (the annotated tag resolves to this commit).
PSIPHON_UPSTREAM_VERSION=1.3
PSIPHON_UPSTREAM_COMMIT=3e48128ffcf32fead66e330b1749e1981a9e1c9f
PSIPHON_INSTALLER_SHA256=1428beeaab91de159e5354308a8b30948ca6c406bfa37a5d5298071e0f6319d2
PSIPHON_IMAGE=swarupsengupta2007/psiphon@sha256:ed678abc7145e0fb550eb889a5dfed74bd8495bca16b958d6b7ac582d869bfe6
_psiphon_service=vps-psiphon.service
_psiphon_timer=vps-psiphon-watchdog.timer
_psiphon_watchdog=vps-psiphon-watchdog.service
_psiphon_environment=/etc/default/vps-psiphon
_psiphon_gemini_check=/usr/local/sbin/vps-psiphon-gemini-check
_psiphon_upstream_watchdog=/usr/local/sbin/vps-psiphon-watchdog
_psiphon_watchdog_dir=/usr/local/libexec/vps-psiphon
_psiphon_watchdog_dropin=/etc/systemd/system/vps-psiphon-watchdog.service.d/55-gemini-failover.conf
_psiphon_watchdog_timer_dropin=/etc/systemd/system/vps-psiphon-watchdog.timer.d/55-gemini-failover.conf
_psiphon_watchdog_lock=/run/lock/vps-psiphon-watchdog.lock
_psiphon_watchdog_state=/var/lib/vps-psiphon-watchdog.state
_psiphon_config_dir=/opt/vps-psiphon/config
_psiphon_default_region_pool='NL DE SE FI GB US'
_psiphon_exit_wait=45
_psiphon_install_paths=(
    /etc/default/vps-psiphon
    /etc/systemd/system/vps-psiphon.service
    /etc/systemd/system/vps-psiphon-watchdog.service
    /etc/systemd/system/vps-psiphon-watchdog.timer
    /usr/local/sbin/vps-psiphon
    /usr/local/sbin/vps-psiphon-run
    /usr/local/sbin/vps-psiphon-prestart
    "$_psiphon_upstream_watchdog"
    "$_psiphon_gemini_check"
    /usr/local/sbin/vps-psiphon-advance-region
    /opt/vps-psiphon
    "$_psiphon_watchdog_dir/watchdog"
    "$_psiphon_watchdog_dir/gemini-check"
    "$_psiphon_watchdog_dropin"
    "$_psiphon_watchdog_timer_dropin"
)

_psiphon_marker() {
    printf '%s/psiphon.json\n' "$STATE_DIR"
}

psiphon_is_managed() {
    local file
    file=$(_psiphon_marker) || return 1
    [[ -f $file && ! -L $file ]] && [[ $(stat -c '%u %a' -- "$file") == '0 600' ]] || return 1
    jq -e '
        .schema == 1 and .upstream == "Chara-Freedom/vps-psiphon" and
        (.commit | test("^[a-f0-9]{40}$")) and
        (.version | test("^[0-9]+\\.[0-9]+(\\.[0-9]+)?$")) and
        (.image | test("^swarupsengupta2007/psiphon(@sha256:[a-f0-9]{64}|:[A-Za-z0-9._-]+)?$")) and
        (.region | test("^(|[A-Z]{2}(,[A-Z]{2})*)$")) and
        (.port | type == "number" and . >= 1 and . <= 65535 and . == floor)
    ' "$file" >/dev/null 2>&1
}

_psiphon_existing_install() {
    local path state
    for path in "${_psiphon_install_paths[@]}" "$(_psiphon_marker)"; do
        if [[ -e $path || -L $path ]]; then return 0; fi
    done
    state=$(systemctl show -p LoadState --value "$_psiphon_service" 2>/dev/null) || state=not-found
    if [[ -n $state && $state != not-found ]]; then return 0; fi
    _node_docker container inspect vps-psiphon >/dev/null 2>&1
}

_psiphon_region() {
    local raw part out=''
    local -a items=()
    raw=$(LC_ALL=C tr '[:lower:]' '[:upper:]' <<< "$1") || return 1
    if [[ -z $raw || $raw == AUTO ]]; then
        printf '\n'
        return 0
    fi
    [[ $raw != *, && $raw != *$'\n'* ]] || { fail 'Проверьте список регионов Psiphon.'; return 1; }
    IFS=',' read -ra items <<< "$raw"
    for part in "${items[@]}"; do
        part=${part//[[:space:]]/}
        case $part in
            AE|AR|AT|AU|BE|BG|BR|CA|CH|CL|CO|CZ|DE|DK|EE|ES|FI|FR|GB|GR|HK|HR|HU|ID|IE|IN|IS|IT|JP|KE|KR|LT|LV|MX|MY|NL|NO|NZ|PL|PT|RO|RS|SE|SG|SK|TW|UA|US|ZA)
                out+=${out:+,}$part ;;
            *) fail 'Укажите auto или коды стран из списка Psiphon (например NL или NL,DE,SE).'; return 1 ;;
        esac
    done
    printf '%s\n' "$out"
}

_psiphon_default_port() {
    local port listeners
    for ((port = 1080; port <= 1090; port++)); do
        listeners=$(ss -H -ltn "sport = :$port") || return 1
        if [[ -z $listeners ]]; then printf '%s\n' "$port"; return 0; fi
    done
    warn 'Порты с 1080 по 1090 заняты. Укажите другой свободный TCP-порт.'
    printf '\n'
}

_psiphon_input_port() {
    valid_port "$1" || { fail 'Укажите корректный порт SOCKS5.'; return 1; }
    printf '%s\n' "$1"
}

_psiphon_docker_ready() {
    local context version mode
    context=$(env -u DOCKER_CONTEXT -u DOCKER_HOST docker context show 2>/dev/null) ||
        { fail 'Для Psiphon нужен работающий локальный Docker Engine.'; return 1; }
    [[ $context == default ]] || { fail 'Для Psiphon нужен локальный контекст Docker default.'; return 1; }
    version=$(_node_docker version --format '{{.Server.Version}}') || return 1
    if [[ ! $version =~ ^([0-9]+)\.[0-9]+\.[0-9]+ || ${BASH_REMATCH[1]} -lt 28 ]]; then
        fail 'Для безопасной публикации SOCKS5 на loopback нужен Docker Engine 28 или новее.'
        return 1
    fi
    if [[ -e /etc/docker/daemon.json ]] &&
        ! jq -e '.["allow-direct-routing"] != true' /etc/docker/daemon.json >/dev/null; then
        fail 'Psiphon требует стандартный Docker bridge без прямой маршрутизации.'
        return 1
    fi
    if ! _node_docker network inspect --format '{{json .Options}}' bridge |
        jq -e '
            def nat($family):
                .["com.docker.network.bridge.gateway_mode_" + $family] // "nat"
                | . == "nat" or . == "isolated";
            nat("ipv4") and nat("ipv6") and
            (.["com.docker.network.bridge.trusted_host_interfaces"] // "") == ""
        ' >/dev/null; then
        fail 'Psiphon требует стандартный Docker bridge без прямой маршрутизации.'
        return 1
    fi
    mode=$(_node_docker container inspect --format '{{.HostConfig.NetworkMode}}' remnanode 2>/dev/null) || mode=
    if [[ -n $mode && $mode != host ]]; then
        fail 'Remnanode должен работать в сети хоста для доступа к 127.0.0.1.'
        return 1
    fi
}

_psiphon_port_bindings_ok() {
    local port=$1 bindings
    bindings=$(_node_docker container inspect --format '{{json .HostConfig.PortBindings}}' vps-psiphon 2>/dev/null) ||
        return 1
    jq -e --arg port "$port" '
        . == {($port + "/tcp"): [{HostIp: "127.0.0.1", HostPort: $port}]}
    ' <<< "$bindings" >/dev/null
}

_psiphon_socks_ready() {
    python3 - "$1" <<'PY'
import socket
import sys

try:
    with socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=2) as connection:
        connection.sendall(b"\x05\x01\x00")
        with connection.makefile("rb") as reply:
            sys.exit(reply.read(2) != b"\x05\x00")
except OSError:
    sys.exit(1)
PY
}

_psiphon_tunnel_connected() {
    local logs
    logs=$(_node_docker logs --tail 160 vps-psiphon 2>&1) || return 1
    jq -Ren '[inputs | fromjson? | select(.noticeType == "Tunnels") | .data.count]
        | last | type == "number" and . > 0' <<< "$logs" >/dev/null
}

_psiphon_wait_exit() {
    local port=$1 report=$2 deadline=$((SECONDS + _psiphon_exit_wait))
    while true; do
        ui_install_checkpoint || return
        if _psiphon_socks_ready "$port" && _psiphon_tunnel_connected; then return 0; fi
        if (( SECONDS >= deadline )); then break; fi
        sleep 1
    done
    warn "Туннель Psiphon не подключился за ${_psiphon_exit_wait} с."
    if [[ $report == setup-result ]]; then return 22; fi
    return 2
}

_psiphon_env_region() {
    local region
    [[ -f $_psiphon_environment && ! -L $_psiphon_environment ]] || return 1
    region=$(awk -F= '/^EGRESS_REGION=/{print $2; found=1; exit} END {exit !found}' "$_psiphon_environment") || return 1
    [[ $region =~ ^(|[A-Z]{2})$ ]] || return 1
    printf '%s\n' "$region"
}

_psiphon_settings_region() {
    local saved current
    saved=$(jq -er '.region' "$(_psiphon_marker)") || return 1
    current=$(_psiphon_env_region 2>/dev/null) || { printf '%s\n' "$saved"; return; }
    if [[ $saved == *,* ]]; then
        # The watchdog rotates the active country. Preserve the configured
        # cycle, starting at its current position during a reinstall.
        if [[ ,$saved, == *,"${current}",* && ${saved%%,*} != "$current" ]]; then
            saved="$current${saved#*,"$current"},${saved%%,"$current"*}"
        fi
        printf '%s\n' "$saved"
    else
        printf '%s\n' "$current"
    fi
}

_psiphon_external_endpoint() {
    local port=$1
    [[ -f $_psiphon_environment && ! -L $_psiphon_environment ]] &&
        [[ $(_psiphon_env_port) == "$port" ]] &&
        systemctl is-active --quiet "$_psiphon_service" &&
        _psiphon_port_bindings_ok "$port" && _psiphon_socks_ready "$port"
}

_psiphon_verify_timer() {
    systemctl is-enabled --quiet "$_psiphon_timer" || return 1
    [[ ${1:-} == paused-timer ]] || systemctl is-active --quiet "$_psiphon_timer"
}

_psiphon_verify_config() {
    local region=${1%%,*} port=$2 image=$3 config actual
    systemctl is-active --quiet "$_psiphon_service" || return 1
    _psiphon_port_bindings_ok "$port" || return 1
    [[ -f $_psiphon_environment && ! -L $_psiphon_environment ]] &&
        [[ $(stat -c '%u %a' -- "$_psiphon_environment") == '0 600' ]] || return 1
    config=$(awk '/^(IMAGE|BIND|SOCKS_PORT|PUBLISH_HTTP|EGRESS_REGION)=/' "$_psiphon_environment" | LC_ALL=C sort) ||
        return 1
    [[ $config == "$(printf '%s\n' 'BIND=127.0.0.1' "EGRESS_REGION=$region" "IMAGE=$image" 'PUBLISH_HTTP=0' "SOCKS_PORT=$port")" ]] ||
        return 1
    actual=$(_node_docker container inspect --format '{{.State.Status}} {{.Config.Image}}' vps-psiphon) || return 1
    [[ $actual == "running $image" ]] || return 1
    jq -e --argjson port "$port" --arg region "$region" '
        .DisableLocalHTTPProxy == true and .LocalSocksProxyPort == $port and .EgressRegion == $region
    ' "$_psiphon_config_dir/psiphon.config" >/dev/null
}

_psiphon_verify() {
    _psiphon_verify_timer "${4:-}" && _psiphon_verify_config "$1" "$2" "$3" && _psiphon_socks_ready "$2"
}

_psiphon_env_port() {
    local port=''
    if [[ -f $_psiphon_environment && ! -L $_psiphon_environment ]]; then
        port=$(awk -F= '/^SOCKS_PORT=/{print $2; exit}' "$_psiphon_environment" 2>/dev/null) || port=''
        port=${port%\"}
        port=${port#\"}
        port=${port%\'}
        port=${port#\'}
    fi
    if valid_port "${port:-}"; then
        printf '%s\n' "$port"
    else
        printf '1080\n'
    fi
}

_psiphon_env_version() {
    local line=''
    [[ -f $_psiphon_environment && ! -L $_psiphon_environment ]] || return 1
    IFS= read -r line < "$_psiphon_environment" || return 1
    if [[ $line =~ psiphon_install\.sh[[:space:]]+v?([0-9]+\.[0-9]+(\.[0-9]+)?) ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}"
        return 0
    fi
    return 1
}

psiphon_active_port() {
    if psiphon_is_managed; then
        jq -er '.port' "$(_psiphon_marker)"
        return
    fi
    if _psiphon_existing_install; then
        _psiphon_env_port
        return 0
    fi
    return 1
}

# Only the probe holding gemini-check.lock writes this file. Status readers see
# either the complete previous result or the complete replacement.
_psiphon_save_gemini_result() (
    local region=$1 port=$2 verdict=$3 history=$STATE_DIR/gemini-history.json input=/dev/null temp
    if [[ -e $history || -L $history ]]; then
        [[ -f $history && ! -L $history ]] || return 1
        if [[ $verdict != reply ]]; then input=$history; fi
    fi
    temp=$(mktemp "$STATE_DIR/.gemini-history.XXXXXX") || return 1
    trap 'rm -f -- "$temp"' EXIT
    jq -n --rawfile previous "$input" --arg region "${region:-auto}" --argjson port "$port" --arg verdict "$verdict" '
        def prior_reply:
            try ($previous | fromjson | .last_success
                | select(.verdict == "reply" and (.region | test("^(auto|[A-Z]{2})$")) and
                    (.port | type == "number" and . == floor and . >= 1 and . <= 65535) and
                    (.at | fromdateiso8601 >= 0))
                | {at, region, port, verdict}) catch null;
        {at: (now | floor | todateiso8601), region: $region, port: $port, verdict: $verdict} as $check
        | {last_check: $check, last_success: (if $verdict == "reply" then $check else (prior_reply // null) end)}
    ' > "$temp" && mv -fT -- "$temp" "$history"
)

_psiphon_gemini_message() {
    case $1 in
        reply) echo 'Gemini ответил на тестовое сообщение.' ;;
        captcha) echo 'Google запросил проверку необычного трафика (CAPTCHA).' ;;
        page_challenge) echo 'Запрос страницы обычным curl перенаправлен на /sorry.' ;;
        request_challenge) echo 'Запрос сообщения Gemini перенаправлен на /sorry.' ;;
        forbidden) echo 'Gemini вернул HTTP 403 для этого выхода.' ;;
        rate_limited) echo 'Google ограничил частоту запросов (HTTP 429).' ;;
        refused) echo 'Gemini отклонил сообщение для этого выхода.' ;;
        no_reply) echo 'Туннель не получил ответ Gemini.' ;;
        inconclusive) echo 'Ответ Gemini не подтверждён.' ;;
        *) return 1 ;;
    esac
}

_psiphon_gemini_history() {
    local current_region=${1:-auto} current_port=$2 history=$STATE_DIR/gemini-history.json rows
    local at region port verdict message label='Последняя проверка Gemini' other
    if [[ ! -e $history ]]; then
        info 'Сохранённых проверок Gemini пока нет.'
        return 0
    fi
    if ! [[ -f $history && ! -L $history ]] || ! rows=$(jq -er '
        .last_check as $check | $check, (.last_success | select(. != null and . != $check))
        | [.at, .region, .port, .verdict] | @tsv
    ' "$history" 2>/dev/null); then
        warn 'Не удалось прочитать историю проверок Gemini.'
        return 0
    fi
    while IFS=$'\t' read -r at region port verdict; do
        if ! [[ $at =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ && $region =~ ^(auto|[A-Z]{2})$ ]] ||
            ! valid_port "$port" || ! message=$(_psiphon_gemini_message "$verdict"); then
            warn 'Не удалось прочитать историю проверок Gemini.'
            return 0
        fi
        other=''
        if [[ -n $current_port && ( $region != "$current_region" || $port != "$current_port" ) ]]; then
            other=' (другой регион или порт)'
        fi
        info "$label · $at · $region, 127.0.0.1:$port$other · $message"
        label='Последний успешный тест Gemini'
    done <<< "$rows"
}

psiphon_check_gemini() (
    local port=${1:-} mode=${2:-check} report=${3:-} region checked_region output status=0 verdict result message
    local gate=$STATE_DIR/gemini-check.lock fd=${4:-} expected_ip=${5:-} now deadline reason keep_deadline=no
    if [[ -z $port ]]; then
        port=$(psiphon_active_port) || { warn 'Сначала настройте Psiphon в [2] → [3].'; return 4; }
    fi
    if ! valid_port "$port" || [[ ! -f $_psiphon_environment || $(_psiphon_env_port) != "$port" ]]; then
        warn 'Порт в настройках Psiphon не соответствует проверяемому туннелю.'
        return 4
    fi
    if [[ ! -f $_psiphon_gemini_check || ! -x $_psiphon_gemini_check ]]; then
        warn 'В этой установке Psiphon отсутствует проверка ответов Gemini.'
        return 4
    fi
    if [[ -z $fd ]]; then
        exec {fd}>>"$gate" || return 4
    elif ! [[ $fd =~ ^[0-9]+$ && $gate -ef /proc/self/fd/$fd ]]; then
        fail 'Проверка Gemini потеряла блокировку.'
        return 4
    fi
    if ! flock -n "$fd"; then
        warn 'Проверка Gemini уже выполняется. Новый запрос не отправлен.'
        return 4
    fi
    now=$(date +%s) || return 4
    if read -r deadline reason < "$gate" && [[ $deadline =~ ^[1-9][0-9]{0,9}$ ]] &&
       (( deadline > now && deadline - now <= 300 )) &&
       [[ $reason == google || $mode == check ]]; then
        if [[ ${UI_INTERACTIVE:-no} != yes ]]; then
            warn "Пауза между проверками Gemini. Повторите через $((deadline - now)) с. Новый запрос не отправлен."
            return 4
        fi
        # A manual probe must not shorten a previous 429 or CAPTCHA backoff for unattended callers.
        if [[ $reason == google ]]; then keep_deadline=yes; fi
    fi
    if [[ $mode == check ]] && systemctl is-active --quiet "$_psiphon_watchdog"; then
        warn 'Сейчас выполняется фоновая проверка Psiphon. Повторите позже. Новый запрос не отправлен.'
        return 4
    fi
    if ! _psiphon_socks_ready "$port"; then
        warn "SOCKS5 на 127.0.0.1:$port не отвечает. Сообщение Gemini не отправлено."
        if [[ $report == setup-result ]]; then return 22; fi
        return 2
    fi
    region=$(_psiphon_env_region) || { warn 'Не удалось прочитать регион Psiphon.'; return 4; }
    if [[ $keep_deadline == no ]]; then printf '%s check\n' "$((now + 60))" > "$gate" || return 4; fi
    info "Проверяю ответ Gemini через SOCKS5 127.0.0.1:$port (регион ${region:-auto}, ожидание до 3 минут)…"
    local probe_stage adaptation=0 timeout_command
    local -a probe=("$_psiphon_gemini_check")
    probe_stage=$(mktemp -d "$STATE_DIR/.gemini-probe.XXXXXXXX") || return 4
    trap 'rm -rf -- "$probe_stage"' EXIT
    python3 "$PROJECT_DIR/lib/psiphon-gemini.py" "$_psiphon_gemini_check" "$probe_stage/check" || adaptation=$?
    case $adaptation in
        0) probe=(bash "$probe_stage/check") ;;
        2) ;; # The installed helper uses a different layout.
        *) warn 'Не удалось подготовить проверку Gemini.'; return 4 ;;
    esac
    # Ubuntu 26.04's uutils timeout can leave the probe group holding locks after Ctrl-C.
    timeout_command=$(type -P gnutimeout) || timeout_command=timeout
    output=$(NO_PROXY='' no_proxy='' "$timeout_command" --foreground 0 \
        "$timeout_command" -k 5s 180s "${probe[@]}" 2>&1) || status=$?
    case "$status:$output" in
        0:'ok — Gemini replies,'*) verdict=reply; result=0 ;;
        3:CAPTCHA*) verdict=captcha; result=3 ;;
        2:'inconclusive (page sent to /sorry without browser fingerprint)'*) verdict=page_challenge; result=3 ;;
        2:'inconclusive (StreamGenerate sent to /sorry)'*) verdict=request_challenge; result=3 ;;
        2:'inconclusive (page answered 429,'*|2:'inconclusive (StreamGenerate answered 429)'*)
            verdict=rate_limited; result=3 ;;
        2:'inconclusive (page answered 403,'*|2:'inconclusive (StreamGenerate answered 403)'*)
            verdict=forbidden; result=1 ;;
        1:REFUSED*) verdict=refused; result=1 ;;
        124:*|137:*|2:'inconclusive (no reply)'*|2:'inconclusive (page answered 000,'*|2:'inconclusive (page answered nothing,'*|\
        2:"inconclusive (page answered 5"[0-9][0-9],*|2:"inconclusive (StreamGenerate answered 5"[0-9][0-9]\)*)
            verdict=no_reply; result=2 ;;
        2:'inconclusive (an answer without a place'*) verdict=inconclusive; result=2 ;;
        *) verdict=inconclusive; result=4 ;;
    esac
    if (( result == 3 )); then
        printf '%s google\n' "$(($(date +%s) + 300))" > "$gate" || return 4
    fi
    if ! checked_region=$(_psiphon_env_region) ||
       [[ $checked_region != "$region" || $(_psiphon_env_port) != "$port" ]]; then
        warn 'Во время проверки изменился выход Psiphon. Повторите проверку текущего туннеля.'
        return 4
    fi
    if [[ -n $expected_ip && $(_psiphon_exit_ip "$port") != "$expected_ip" ]]; then
        warn 'Во время проверки не удалось подтвердить прежний выходной IP Psiphon.'
        return 4
    fi
    _psiphon_save_gemini_result "$region" "$port" "$verdict" || warn 'Не удалось сохранить историю проверок Gemini.'
    message=$(_psiphon_gemini_message "$verdict") || return 4
    if [[ $verdict == inconclusive ]]; then message+=" Код проверки $status."; fi
    if (( result == 0 )); then info "${region:-auto} · $message"; else warn "${region:-auto} · $message"; fi
    # Distinguish failures that may depend on the exit from local setup errors.
    if [[ $report == setup-result ]]; then
        case $result in
            1) return 21 ;;
            2) return 22 ;;
            3) return 23 ;;
        esac
    fi
    return "$result"
)

_psiphon_probe_exit() {
    local port=$1 mode=$2 report=$3 ip_file=${4:-} previous=${5:-} address=''
    if [[ -n $ip_file ]]; then
        address=$(_psiphon_exit_ip "$port" 2>/dev/null) || address=''
        printf '%s\n' "${address:-$previous}" > "$ip_file" || return 1
    fi
    if [[ -n $previous ]]; then
        if [[ -z $address || $address == "$previous" ]]; then
            warn 'Смену выходного IP Psiphon не удалось подтвердить.'
            return 5
        fi
        info "Выходной IP Psiphon изменился ($previous → $address)."
        psiphon_check_gemini "$port" "$mode" "$report" '' "$address"
    else
        psiphon_check_gemini "$port" "$mode" "$report"
    fi
}

psiphon_outbound() {
    local port=${1:-}
    if [[ -z $port ]]; then
        port=$(psiphon_active_port) || { fail 'Сначала настройте Psiphon.'; return 1; }
    fi
    valid_port "$port" || { fail 'Укажите корректный порт SOCKS5.'; return 1; }
    jq -n --argjson port "$port" '{
        tag: "psiphon-out", protocol: "socks", settings: {address: "127.0.0.1", port: $port}
    }'
}

_psiphon_latest_release() {
    local metadata
    metadata=$(curl -fsSL --proto '=https' --connect-timeout 6 --max-time 15 \
        'https://api.github.com/repos/Chara-Freedom/vps-psiphon/releases/latest' 2>/dev/null) || return 1
    jq -er '.tag_name | strings | select(test("^v?(0|[1-9][0-9]*)\\.[0-9]+(\\.[0-9]+)?$"))' <<< "$metadata"
}

_psiphon_tag_commit() {
    local tag=$1 ref_json object_type object_sha
    ref_json=$(curl -fsSL --proto '=https' --connect-timeout 6 --max-time 15 \
        "https://api.github.com/repos/Chara-Freedom/vps-psiphon/git/ref/tags/$tag" 2>/dev/null) || return 1
    object_type=$(jq -er '.object.type' <<< "$ref_json") || return 1
    object_sha=$(jq -er '.object.sha | strings | select(test("^[a-f0-9]{40}$"))' <<< "$ref_json") || return 1
    if [[ $object_type == tag ]]; then
        ref_json=$(curl -fsSL --proto '=https' --connect-timeout 6 --max-time 15 \
            "https://api.github.com/repos/Chara-Freedom/vps-psiphon/git/tags/$object_sha" 2>/dev/null) || return 1
        object_sha=$(jq -er '.object.sha | strings | select(test("^[a-f0-9]{40}$"))' <<< "$ref_json") || return 1
    fi
    printf '%s\n' "$object_sha"
}

_psiphon_installer_image() {
    local image
    image=$(sed -nE 's/^IMAGE="\$\{IMAGE:-([^"}]+)\}"$/\1/p; s/^IMAGE=([^[:space:]]+)$/\1/p' "$1" | head -n 1)
    image=${image%\"}
    image=${image#\"}
    [[ $image =~ ^swarupsengupta2007/psiphon(@sha256:[a-f0-9]{64}|:[A-Za-z0-9._-]+)?$ ]] || return 1
    printf '%s\n' "$image"
}

_psiphon_build_watchdog() {
    local stage=$1
    shift
    python3 "$PROJECT_DIR/lib/psiphon-watchdog.py" "$@" "$stage" &&
        bash -n "$stage/watchdog" && bash -n "$stage/gemini-check"
}

_psiphon_publish_watchdog_file() {
    local source=$1 destination=$2 mode=$3 temporary
    temporary=$(mktemp "${destination%/*}/.psiphon-watchdog.XXXXXX") || return 1
    if install -m "$mode" -- "$source" "$temporary" && mv -Tf -- "$temporary" "$destination"; then
        return 0
    fi
    rm -f -- "$temporary"
    return 1
}

_psiphon_install_watchdog() (
    local stage path launch lock_fd=${1:-} restart_timer=no
    local -a paths=("$_psiphon_watchdog_dir/watchdog" "$_psiphon_watchdog_dir/gemini-check"
        "$_psiphon_watchdog_dropin" "$_psiphon_watchdog_timer_dropin")
    stage=$(mktemp -d "$STATE_DIR/.psiphon-watchdog.XXXXXX") || return 1
    trap 'rm -rf -- "$stage"' EXIT
    if [[ -z $lock_fd ]]; then
        exec {lock_fd}> "$_psiphon_watchdog_lock" || return 1
        flock -w 180 "$lock_fd" || return 1
    elif [[ ! $_psiphon_watchdog_lock -ef /proc/self/fd/$lock_fd ]]; then
        return 1
    fi
    _psiphon_build_watchdog "$stage" "$_psiphon_upstream_watchdog" "$_psiphon_gemini_check" ||
        { fail 'Установленные проверки Psiphon несовместимы с автосменой выхода Gemini.'; return 1; }
    printf '[Service]\nExecStart=\nExecStart=%s/watchdog\n' "$_psiphon_watchdog_dir" > "$stage/dropin" || return 1
    printf '%s\n' '[Timer]' 'OnBootSec=' 'OnUnitActiveSec=' 'OnActiveSec=60s' \
        'OnUnitInactiveSec=60s' 'AccuracySec=5s' > "$stage/timer" || return 1
    for path in "$_psiphon_watchdog_dir" "${_psiphon_watchdog_dropin%/*}" "${_psiphon_watchdog_timer_dropin%/*}" "${paths[@]}"; do
        [[ ! -L $path ]] || { fail "Обнаружена сторонняя ссылка $path."; return 1; }
    done
    if [[ -e $_psiphon_watchdog_dropin ]] && ! cmp -s "$stage/dropin" "$_psiphon_watchdog_dropin"; then
        fail "Обнаружены внешние настройки systemd в $_psiphon_watchdog_dropin."
        return 1
    fi
    if [[ -e $_psiphon_watchdog_timer_dropin ]] && ! cmp -s "$stage/timer" "$_psiphon_watchdog_timer_dropin"; then
        fail "Обнаружены внешние настройки systemd в $_psiphon_watchdog_timer_dropin."
        return 1
    fi
    launch=$(systemctl show -p ExecStart --value "$_psiphon_watchdog") || return 1
    if [[ $launch == *"path=$_psiphon_watchdog_dir/watchdog ;"* ]] &&
        cmp -s "$stage/watchdog" "${paths[0]}" && cmp -s "$stage/gemini-check" "${paths[1]}" &&
        cmp -s "$stage/dropin" "${paths[2]}" && cmp -s "$stage/timer" "${paths[3]}" &&
        [[ -x ${paths[0]} && -x ${paths[1]} ]]; then
        return 0
    fi
    if [[ ! -e ${paths[3]} ]] && systemctl is-active --quiet "$_psiphon_timer"; then restart_timer=yes; fi
    path_snapshot "$stage" "${paths[@]}" || return 1
    if mkdir -p -- "$_psiphon_watchdog_dir" "${_psiphon_watchdog_dropin%/*}" "${_psiphon_watchdog_timer_dropin%/*}" &&
        _psiphon_publish_watchdog_file "$stage/watchdog" "${paths[0]}" 0755 &&
        _psiphon_publish_watchdog_file "$stage/gemini-check" "${paths[1]}" 0755 &&
        _psiphon_publish_watchdog_file "$stage/dropin" "${paths[2]}" 0644 &&
        _psiphon_publish_watchdog_file "$stage/timer" "${paths[3]}" 0644 && systemctl daemon-reload &&
        launch=$(systemctl show -p ExecStart --value "$_psiphon_watchdog") &&
        [[ $launch == *"path=$_psiphon_watchdog_dir/watchdog ;"* ]] &&
        { [[ $restart_timer == no ]] || systemctl restart "$_psiphon_timer"; }; then
        return 0
    fi
    if ! path_restore "$stage" "${paths[@]}" || ! systemctl daemon-reload ||
        { [[ $restart_timer == yes ]] && ! systemctl restart "$_psiphon_timer"; }; then
        trap - EXIT
        warn "Резервная копия watchdog Psiphon сохранена в $stage."
    fi
    fail 'Не удалось подключить автосмену выхода Gemini.'
)

_psiphon_prepare_source() {
    local stage=$1 tag commit upstream_image adapted_version adapted_commit adapted_image
    if tag=$(_psiphon_latest_release) && commit=$(_psiphon_tag_commit "$tag") &&
        [[ $commit != "$PSIPHON_UPSTREAM_COMMIT" ]]; then
        if curl -q --proto '=https' --fail --silent --show-error --connect-timeout 8 --max-time 25 \
            --max-filesize 262144 --output "$stage/upstream.sh" \
            "https://raw.githubusercontent.com/Chara-Freedom/vps-psiphon/$commit/psiphon_install.sh" &&
           bash -n "$stage/upstream.sh" 2>/dev/null &&
           _psiphon_adapt_installer "$stage/upstream.sh" "$stage/install.sh" 2>/dev/null &&
           bash -n "$stage/install.sh" 2>/dev/null &&
           _psiphon_build_watchdog "$stage" --installer "$stage/upstream.sh" 2>/dev/null; then
            upstream_image=$(_psiphon_installer_image "$stage/upstream.sh" 2>/dev/null || :)
            adapted_version=${tag#v}
            adapted_commit=$commit
            adapted_image=${upstream_image:-$PSIPHON_IMAGE}
            printf '%s\t%s\t%s\n' "$adapted_version" "$adapted_commit" "$adapted_image"
            return 0
        fi
        warn "Свежий выпуск vps-psiphon ($tag) не прошёл проверку адаптера. Проверенный резервный выпуск — $PSIPHON_UPSTREAM_VERSION."
    fi
    printf '%s\t%s\t%s\n' "$PSIPHON_UPSTREAM_VERSION" "$PSIPHON_UPSTREAM_COMMIT" "$PSIPHON_IMAGE"
}

psiphon_latest_version() {
    local tag
    if tag=$(_psiphon_latest_release); then
        printf '%s\n' "${tag#v}"
    else
        printf '%s\n' "$PSIPHON_UPSTREAM_VERSION"
    fi
}

_psiphon_download_installer() {
    local destination=$1 checksum
    curl -q --proto '=https' --fail --silent --show-error --connect-timeout 8 --max-time 25 \
        --max-filesize 262144 --output "$destination" \
        "https://raw.githubusercontent.com/Chara-Freedom/vps-psiphon/$PSIPHON_UPSTREAM_COMMIT/psiphon_install.sh" ||
        { fail 'Не удалось скачать проверенный установщик Psiphon.'; return 1; }
    checksum=$(sha256sum < "$destination") || return 1
    [[ ${checksum%% *} == "$PSIPHON_INSTALLER_SHA256" ]] ||
        { fail 'Контрольная сумма установщика Psiphon не совпала.'; return 1; }
}

_psiphon_adapt_installer() {
    python3 - "$1" "$2" <<'PY'
import sys
from pathlib import Path

source, target = map(Path, sys.argv[1:])
text = source.read_text()
continuation = chr(92) + "\n"
edits = [
    # The wizard sends and checks the sample prompt after the SOCKS5 configuration is verified.
    ("/usr/local/sbin/$P status\n", ""),
    # Fail closed if the launcher could not read the image config template.
    ('rm -f "$cfg.new"\n', 'rm -f "$cfg.new"\n[ -f "$cfg" ] || exit 1\n'),
    # Upstream --no-http disables publication, not the internal listener.
    ("  setline DisableTactics true\n",
     '  setkey LocalSocksProxyPort "$SOCKS_PORT"\n'
     "  setline DisableLocalHTTPProxy true\n"
     "  setline DisableTactics true\n"),
    # The image's stock healthcheck checks its HTTP listener, which we disable.
    ('  "${PUB[@]}" ' + continuation,
     '  "${PUB[@]}" ' + continuation
     + """  --health-cmd 'netstat -ltn | grep -Eq ":${SOCKS_PORT}[[:space:]]"' """ + continuation),
]
for original, replacement in edits:
    if text.count(original) != 1:
        sys.exit("Ожидаемый фрагмент установщика Psiphon отсутствует или повторяется.")
    text = text.replace(original, replacement, 1)
target.write_text(text)
PY
}

_psiphon_rollback_install() {
    local backup=$1 old_active=$2 old_enabled=$3
    local old_timer_active=$4 old_timer_enabled=$5
    local errors=0 state unit
    for unit in "$_psiphon_timer" "$_psiphon_watchdog" "$_psiphon_service"; do
        state=$(systemctl show -p LoadState --value "$unit") || { errors=1; continue; }
        if [[ $state != not-found ]]; then systemctl stop "$unit" || errors=1; fi
    done
    for unit in "$_psiphon_timer" "$_psiphon_service"; do
        if [[ $(enabled "$unit") == yes ]]; then systemctl disable "$unit" || errors=1; fi
    done
    if _node_docker container inspect vps-psiphon >/dev/null 2>&1; then
        _node_docker container rm --force vps-psiphon >/dev/null || errors=1
    fi
    path_restore "$backup" "${_psiphon_install_paths[@]}" || errors=1
    systemctl daemon-reload || errors=1
    restore_service "$_psiphon_service" "$old_active" "$old_enabled" || errors=1
    restore_service "$_psiphon_timer" "$old_timer_active" "$old_timer_enabled" || errors=1
    return "$errors"
}

_psiphon_finish_install() {
    local status=$1 stage=$2 touched=$3 rollback_fd restored_region
    shift 3
    if (( status != 0 )) && [[ $touched == yes ]]; then
        trap '' INT TERM HUP
        # Keep the original failure in the four lines shown by the install UI.
        # If the log cannot be created, still perform the rollback.
        exec {rollback_fd}>"$stage/rollback.log" || exec {rollback_fd}>&2
        if ! _psiphon_rollback_install "$stage" "$@" >&"$rollback_fd" 2>&1; then
            warn 'Не удалось полностью отменить изменения Psiphon.'
            printf 'Резервная копия: %s\n' "$stage" >&2
            if [[ -s $stage/rollback.log ]]; then printf 'Журнал: %s/rollback.log\n' "$stage" >&2; fi
            return 1
        fi
        if psiphon_is_managed && restored_region=$(_psiphon_env_region); then
            warn "В настройках Psiphon восстановлен регион ${restored_region:-auto}."
        else
            warn 'Изменения установки Psiphon отменены.'
        fi
    fi
    rm -rf -- "$stage"
}

_psiphon_install() (
    local region=$1 port=$2 mode=${3:-configure} managed=no stage path listeners touched=no
    local report=${4:-} action=${5:-apply} ip_file=${6:-} previous_ip=${7:-} cache extras
    local old_active=no old_enabled=no old_timer_active=no old_timer_enabled=no
    local resolved target_version target_commit target_image installed old_version old_commit old_image guard_fd
    _psiphon_docker_ready || return 1
    path=/etc/systemd/system/$_psiphon_service.d
    if [[ -e $path || -L $path ]]; then
        fail "Обнаружены внешние настройки systemd в $path."
        return 1
    fi
    path=${_psiphon_watchdog_timer_dropin%/*}
    if [[ -e $path || -L $path ]]; then
        [[ -d $path && ! -L $path ]] || { fail "Обнаружены внешние настройки systemd в $path."; return 1; }
        extras=$(find "$path" -mindepth 1 -maxdepth 1 ! -path "$_psiphon_watchdog_timer_dropin" -print -quit) || return 1
        [[ -z $extras ]] || { fail "Обнаружены внешние настройки systemd в $path."; return 1; }
    fi
    if psiphon_is_managed; then
        managed=yes
        for path in "${_psiphon_install_paths[@]}"; do
            [[ ! -L $path ]] || { fail "Обнаружена сторонняя ссылка $path."; return 1; }
        done
    elif _psiphon_existing_install; then
        fail 'Обнаружен сторонний vps-psiphon. Сохранены его файлы и сервис.'
        return 1
    fi
    listeners=$(ss -H -ltn "sport = :$port") || return 1
    if [[ -n $listeners ]] &&
        { [[ $managed != yes ]] || ! _psiphon_port_bindings_ok "$port"; }; then
        fail "Порт TCP $port занят. Укажите свободный порт SOCKS5."
        return 1
    fi
    stage=$(mktemp -d "$STATE_DIR/.psiphon.XXXXXX") || return 1
    trap '_psiphon_finish_install "$?" "$stage" "$touched" "$old_active" "$old_enabled" "$old_timer_active" "$old_timer_enabled" || exit 1' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP

    resolved=$(_psiphon_prepare_source "$stage") || return 1
    IFS=$'\t' read -r target_version target_commit target_image <<< "$resolved"
    if [[ $managed == yes ]]; then
        installed=$(jq -er '[.version, .commit, .image] | @tsv' "$(_psiphon_marker)") || return 1
        IFS=$'\t' read -r old_version old_commit old_image <<< "$installed"
        if dpkg --compare-versions "$target_version" lt "$old_version"; then
            if [[ $mode == update ]]; then
                warn "Совместимого обновления для Psiphon $old_version пока нет."
                return 0
            fi
            fail "Для перенастройки Psiphon $old_version нужен совместимый выпуск не старше установленного."
            return 1
        fi
        if [[ $mode == update && $target_version == "$old_version" &&
            $target_commit == "$old_commit" && $target_image == "$old_image" ]] &&
            _psiphon_verify "$region" "$port" "$old_image"; then
            _psiphon_install_watchdog || return 1
            info "Psiphon $old_version уже работает на выбранном совместимом выпуске."
            return 0
        fi
    fi
    if [[ $target_commit == "$PSIPHON_UPSTREAM_COMMIT" ]]; then
        _psiphon_download_installer "$stage/upstream.sh" || return 1
        _psiphon_adapt_installer "$stage/upstream.sh" "$stage/install.sh" || return 1
        bash -n "$stage/install.sh" || return 1
        _psiphon_build_watchdog "$stage" --installer "$stage/upstream.sh" || return 1
    fi
    storage_guard image || return 1
    exec {guard_fd}> "$_psiphon_watchdog_lock" || return 1
    flock -w 180 "$guard_fd" || return 1
    old_active=$(active "$_psiphon_service") || return 1
    old_enabled=$(enabled "$_psiphon_service") || return 1
    old_timer_active=$(active "$_psiphon_timer") || return 1
    old_timer_enabled=$(enabled "$_psiphon_timer") || return 1
    path_snapshot "$stage" "${_psiphon_install_paths[@]}" || return 1
    touched=yes
    if [[ $old_timer_active == yes ]]; then systemctl stop "$_psiphon_timer" || return 1; fi
    if [[ $action == ip && $managed == yes ]]; then
        cache=$_psiphon_config_dir/ca.psiphon.PsiphonTunnel.tunnel-core
        if [[ -e $cache || -L $cache ]]; then
            [[ $(realpath -e -- "$_psiphon_config_dir") == "$_psiphon_config_dir" && ! -L $cache ]] ||
                { fail 'Хранилище Psiphon не соответствует управляемой установке.'; return 1; }
            systemctl stop "$_psiphon_service" && mv -T -- "$cache" "$stage/exit-cache" || return 1
        fi
    fi
    info "Настраивается Psiphon $target_version с автосменой IP. Ожидание туннеля до 2 минут."
    if ! env -u DOCKER_HOST -u DOCKER_CONTEXT -u BASH_ENV -u ENV -u NAME -u HTTP_PORT -u DEVICE_REGION \
        bash "$stage/install.sh" --region "$region" --socks-port "$port" --bind-loopback \
        --bulk-test-mb 0 --impersonate --no-http --no-watchdog --tunnel-pool 1 --image "$target_image" \
        > "$stage/install.log" 2>&1; then
        warn 'Установка с браузерной проверкой не завершилась. Повторяю без неё.'
        if ! env -u DOCKER_HOST -u DOCKER_CONTEXT -u BASH_ENV -u ENV -u NAME -u HTTP_PORT -u DEVICE_REGION \
            bash "$stage/install.sh" --region "$region" --socks-port "$port" --bind-loopback \
            --bulk-test-mb 0 --no-impersonate --no-http --no-watchdog --tunnel-pool 1 --image "$target_image" \
            > "$stage/install.log" 2>&1; then
            tail -n 10 -- "$stage/install.log" >&2
            return 1
        fi
    fi
    if [[ -f $_psiphon_environment && ! -L $_psiphon_environment ]]; then
        sed -i -E \
            -e 's/^MIN_THROUGHPUT_KBPS=.*/MIN_THROUGHPUT_KBPS=0/' \
            -e "s/^DENY_REGIONS=.*/DENY_REGIONS='RU BY IR SY CU KP CN VE'/" \
            "$_psiphon_environment" || return 1
        if grep -Fxq "REGION_POOL=''" "$_psiphon_environment"; then
            sed -i -E "s/^REGION_POOL=.*/REGION_POOL='$_psiphon_default_region_pool'/" "$_psiphon_environment" || return 1
        fi
        chmod 0600 -- "$_psiphon_environment" || return 1
    fi
    # Keep rotations paused until the new SOCKS5 configuration and Gemini probe are checked.
    _psiphon_verify_config "$region" "$port" "$target_image" ||
        { fail 'Не удалось подтвердить безопасную конфигурацию SOCKS5 Psiphon.'; return 1; }
    _psiphon_install_watchdog "$guard_fd" || return 1
    if [[ $mode == configure ]]; then
        _psiphon_wait_exit "$port" "$report" || return
        _psiphon_probe_exit "$port" configure "$report" "$ip_file" "$previous_ip" || return
    elif ! _psiphon_socks_ready "$port"; then
        fail "SOCKS5 на 127.0.0.1:$port не отвечает после обновления."
        return 1
    fi
    jq -n --arg version "$target_version" --arg commit "$target_commit" \
        --arg image "$target_image" --arg region "$region" --argjson port "$port" '{
        schema: 1, upstream: "Chara-Freedom/vps-psiphon", version: $version, commit: $commit,
        image: $image, region: $region, port: $port
    }' > "$stage/marker.json" || return 1
    if ! systemctl enable --now "$_psiphon_timer" || ! _psiphon_verify_timer; then
        fail 'Не удалось запустить таймер watchdog Psiphon.'
        return 1
    fi
    chmod 0600 "$stage/marker.json" && mv -f -- "$stage/marker.json" "$(_psiphon_marker)" || return 1
    if [[ $mode == update ]]; then info "Установлен совместимый выпуск Psiphon $target_version."; fi
)

psiphon_select_settings() {
    local region='' port=1080
    if psiphon_is_managed; then
        region=$(_psiphon_settings_region) || return 1
        if [[ $region == CA ]]; then region=''; fi
        port=$(jq -r '.port' "$(_psiphon_marker)") || return 1
    elif _psiphon_existing_install; then
        PSIPHON_PORT=$(_psiphon_env_port) || return 1
        if ! _psiphon_external_endpoint "$PSIPHON_PORT"; then
            fail 'Для существующего Psiphon нужен действующий SOCKS5, опубликованный только на 127.0.0.1 без HTTP-порта.'
            return 1
        fi
        PSIPHON_REGION=$(_psiphon_env_region) || return 1
        info "Будет использован действующий внешний Psiphon на 127.0.0.1:$PSIPHON_PORT."
        return 0
    elif command -v ss >/dev/null; then
        port=$(_psiphon_default_port) || return 1
    fi
    PSIPHON_REGION=$(wizard_input 'Регион Psiphon (auto или код страны, например NL, DE, SE)' "${region:-auto}" _psiphon_region) || return
    # shellcheck disable=SC2034 # Read by the calling installation wizard.
    PSIPHON_PORT=$(wizard_input 'Локальный порт SOCKS5' "$port" _psiphon_input_port)
} 9<&- # Read-only probes must not pass the operation lock to their helpers.

psiphon_apply_settings() {
    local region=$1 port=$2 image current
    local report=${3:-} action=${4:-apply} ip_file=${5:-} previous_ip=${6:-}
    if psiphon_is_managed; then
        current=$(_psiphon_settings_region) || return 1
        image=$(jq -er '.image' "$(_psiphon_marker)") || return 1
        if [[ $current == "$region" && $(jq -er '.port' "$(_psiphon_marker)") == "$port" &&
              $(enabled "$_psiphon_service") == yes ]] &&
            _psiphon_verify_timer && _psiphon_verify_config "$region" "$port" "$image"; then
            if [[ $action == ip ]]; then
                psiphon_reconnect_same_region "${region%%,*}" "$port" "$ip_file" "$previous_ip"
                return
            fi
            _psiphon_wait_exit "$port" "$report" || return
            _psiphon_probe_exit "$port" check "$report" "$ip_file"
            return
        fi
    elif _psiphon_existing_install; then
        _psiphon_external_endpoint "$port" || { fail 'Внешний SOCKS5 Psiphon недоступен.'; return 1; }
        psiphon_check_gemini "$port" check "$report"
        return
    fi
    _psiphon_install "$region" "$port" configure "$report" "$action" "$ip_file" "$previous_ip"
}

# Keep an existing country list, starting at the country the operator chose.
_psiphon_region_first() {
    local chosen=$1 regions=$2 prefix
    if [[ -z $chosen ]]; then printf '\n'; return; fi
    if [[ ,$regions, == *,"$chosen",* ]]; then
        prefix=${regions%%"$chosen"*}
        printf '%s\n' "${regions#"$prefix"}${prefix:+,${prefix%,}}"
    else
        printf '%s\n' "$chosen${regions:+,$regions}"
    fi
}

_psiphon_exit_choice() {
    local region=$1 answer
    if [[ -n $region ]]; then
        info "  [1] Сменить IP в $region" >&2
    else
        info '  [1] Переподключиться в режиме auto' >&2
    fi
    info '  [2] Сменить регион' >&2
    info '  [0] Назад' >&2
    while answer=$(prompt '  Действие →' 0); do
        case $answer in
            1) printf 'ip\n'; return ;;
            2) printf 'region\n'; return ;;
            0|q|Q) printf 'cancel\n'; return ;;
            *) warn 'Выберите 1, 2 или 0.' ;;
        esac
    done
    return 1
}

_psiphon_retry_loop() {
    local action=$1 status=$2 ip_file=$3
    shift 3
    local chosen attempted=' ' candidate suggested current previous_ip='' pool
    local -a candidates=()
    while true; do
        ui_install_checkpoint || return
        current=${PSIPHON_REGION%%,*}
        case $action in
            choose)
                action=$(_psiphon_exit_choice "$current") || {
                    ui_install_checkpoint || return
                    return "$status"
                }
                ;;
            cancel) return "$status" ;;
            region)
                pool=${PSIPHON_RETRY_POOL:-$PSIPHON_REGION}
                suggested=''
                read -r -a candidates <<< "${pool//,/ } $_psiphon_default_region_pool"
                for candidate in "${candidates[@]}"; do
                    if [[ $candidate != "$current" && $attempted != *" $candidate "* ]]; then suggested=$candidate; break; fi
                done
                chosen=$(wizard_input 'Новый регион Psiphon (auto или код страны, 0 — назад)' \
                    "$suggested" _psiphon_new_region "$current" retry-menu) || {
                    ui_install_checkpoint || return
                    return "$status"
                }
                if [[ $chosen == 0 ]]; then action=choose; continue; fi
                if [[ $pool == *,* ]]; then
                    PSIPHON_REGION=$(_psiphon_region_first "$chosen" "$pool") || return 1
                else
                    PSIPHON_REGION=$chosen
                fi
                previous_ip=''
                action=apply
                ;;
            apply|ip)
                : > "$ip_file" || return 1
                status=0
                "$@" psiphon_apply_settings "$PSIPHON_REGION" "$PSIPHON_PORT" setup-result \
                    "$action" "$ip_file" "$previous_ip" || status=$?
                case $status in
                    0) PSIPHON_RETRY_APPLIED=yes; return 0 ;;
                    5|21|22|23) ;;
                    *) return "$status" ;;
                esac
                if ! psiphon_is_managed && _psiphon_existing_install; then return "$status"; fi
                if [[ -s $ip_file ]]; then IFS= read -r previous_ip < "$ip_file" || return 1; fi
                attempted+="$current "
                action=choose
                ;;
        esac
    done
}

_psiphon_retry_menu() {
    local action=$1 status=$2 stage result=0
    shift 2
    stage=$(mktemp -d "$STATE_DIR/.psiphon-retry.XXXXXX") || return 1
    _psiphon_retry_loop "$action" "$status" "$stage/ip" "$@" || result=$?
    rm -rf -- "$stage"
    return "$result"
}

psiphon_setup_phase() {
    local status=0 PSIPHON_RETRY_APPLIED=no
    if [[ ${UI_INTERACTIVE:-no} != yes ]]; then
        "$@" psiphon_apply_settings "$PSIPHON_REGION" "$PSIPHON_PORT"
        return
    fi
    _psiphon_retry_menu apply 0 "$@" || status=$?
    if [[ -z ${UI_INSTALL_CANCEL_FILE:-} && $status =~ ^2[123]$ ]]; then status=$((status - 20)); fi
    return "$status"
}

psiphon_configure() {
    local PSIPHON_REGION PSIPHON_PORT consent ru=no
    psiphon_select_settings || return
    if [[ $UI_INTERACTIVE == yes ]]; then ru=$(psiphon_choose_ru) || return; fi
    info "Профиль будет использовать SOCKS5 Psiphon по TCP 127.0.0.1:$PSIPHON_PORT."
    consent=$(yes_no 'Установить или перенастроить Psiphon?' n) || return 1
    [[ $consent == yes ]] || return 0
    ui_run 'Подготовка Psiphon' apt_install_missing curl python3 iproute2 || return
    if ! command -v docker >/dev/null; then ui_run 'Docker для Psiphon' node_prepare_docker || return 1; fi
    psiphon_setup_phase ui_run 'Psiphon · проверка ответа Gemini' || return
    psiphon_status || return 1
    psiphon_show_profile "$PSIPHON_PORT" "$ru"
}

psiphon_update() {
    local marker region port
    if ! psiphon_is_managed; then return 0; fi
    if [[ $(active "$_psiphon_service") != yes || $(enabled "$_psiphon_service") != yes ]]; then
        info 'Psiphon остановлен или выключен из автозагрузки. Обновление пропущено.'
        return 0
    fi
    marker=$(_psiphon_marker) || return 1
    region=$(_psiphon_settings_region) || return 1
    port=$(jq -r '.port' "$marker") || return 1
    _psiphon_install "$region" "$port" update
}

psiphon_update_action() {
    if psiphon_is_managed; then
        psiphon_update
        return
    fi
    if _psiphon_existing_install; then
        local cur='' lat=''
        cur=$(_psiphon_env_version 2>/dev/null || printf 'неизвестна')
        lat=$(psiphon_latest_version 2>/dev/null || printf 'недоступно')
        psiphon_status || :
        info "Установлен внешний vps-psiphon ($cur, актуальный релиз: ${lat#v})."
        info 'Обновляйте его через штатный установщик vps-psiphon или переустановите как управляемый модуль.'
        return 0
    fi
    info 'Psiphon не установлен.'
}

# Local observations only. An upstream watchdog may use a different file format.
psiphon_status_json() {
    local managed=false marker region port image local_state=failed timer=failed launch state='' started=''
    if psiphon_is_managed; then
        managed=true
        marker=$(_psiphon_marker) || return 1
        region=$(_psiphon_env_region 2>/dev/null) || region=$(jq -er '.region' "$marker") || return 1
        port=$(jq -er '.port' "$marker") || return 1
        image=$(jq -er '.image' "$marker") || return 1
        if _psiphon_verify_config "$region" "$port" "$image" && _psiphon_socks_ready "$port"; then
            local_state=healthy
        fi
        if _psiphon_verify_timer; then timer=healthy; fi
    elif _psiphon_existing_install; then
        port=$(_psiphon_env_port)
        region=$(_psiphon_env_region 2>/dev/null || :)
        if systemctl is-active --quiet "$_psiphon_service" 2>/dev/null && _psiphon_socks_ready "$port"; then
            local_state=healthy
        fi
        if systemctl is-active --quiet "$_psiphon_timer" 2>/dev/null; then timer=healthy; fi
    else
        printf 'null\n'
        return 0
    fi
    # External installations can also run our watchdog. Only trust its versioned report for this tunnel.
    launch=$(systemctl show -p ExecStart --value "$_psiphon_watchdog" 2>/dev/null) || launch=''
    if [[ $launch == *"path=$_psiphon_watchdog_dir/watchdog ;"* ]]; then
        state=$_psiphon_watchdog_state
        started=$(_node_docker container inspect --format '{{.State.StartedAt}}' vps-psiphon 2>/dev/null) || started=''
    fi
    python3 "$PROJECT_DIR/lib/psiphon-watchdog.py" --status "$state" "$started" "$local_state" "$timer" |
        jq -ec --argjson managed "$managed" --arg region "${region%%,*}" --argjson port "$port" \
            '. + {managed: $managed, region: $region, port: $port}'
}

psiphon_status() {
    local report row region port label=Psiphon bind=127.0.0.1 ext_ver bulk
    local managed local_state timer application reason attempt success failure retries exhausted stale
    report=$(psiphon_status_json) || return 1
    if [[ $report == null ]]; then
        info 'Psiphon не установлен.'
        if [[ -f $STATE_DIR/gemini-history.json ]]; then _psiphon_gemini_history '' ''; fi
        return 0
    fi
    row=$(jq -er '
        def stamp: if . then todateiso8601 else "—" end;
        [.managed, (if .region == "" then "auto" else .region end), .port, .local, .timer, .application,
         (.reason // "ok"), (.last_attempt | stamp), (.last_success | stamp), (.failure_class // "—"),
         (.retries // "—"), (.exhausted // false), (.stale // false)] | @tsv
    ' <<< "$report") || return 1
    IFS=$'\t' read -r managed region port local_state timer application reason attempt success failure retries exhausted stale <<< "$row"
    if [[ $managed == true ]]; then
        label='Локальная служба Psiphon'
    else
        ext_ver=$(_psiphon_env_version 2>/dev/null || :)
        label+=" (внешний${ext_ver:+, $ext_ver})"
        if [[ -f $_psiphon_environment && ! -L $_psiphon_environment ]]; then
            bind=$(awk -F= '/^BIND=/{print $2; exit}' "$_psiphon_environment" 2>/dev/null || :)
            bulk=$(awk -F= '/^BULK_TEST_MB=/{print $2; exit}' "$_psiphon_environment" 2>/dev/null || :)
            if [[ -n $bind && $bind != 127.0.0.1 ]]; then
                warn "Psiphon слушает на $bind вместо 127.0.0.1 — проверьте безопасность порта $port."
            fi
            if [[ $bulk =~ ^[1-9][0-9]*$ ]]; then
                warn "У Psiphon включён BULK_TEST_MB=$bulk (фоновый расход трафика)."
            fi
        fi
    fi
    if [[ $local_state != healthy ]]; then
        warn "$label · проверьте службу, конфигурацию и SOCKS5 127.0.0.1:$port."
    elif _psiphon_tunnel_connected; then
        info "$label работает · SOCKS5 ${bind:-127.0.0.1}:$port · регион $region."
    else
        info "$label запущен · SOCKS5 ${bind:-127.0.0.1}:$port · регион $region · туннель ещё не подтверждён."
    fi
    if [[ $timer == healthy ]]; then
        info 'Таймер watchdog Psiphon активен.'
    else
        warn "Таймер $_psiphon_timer неактивен или выключен из автозагрузки."
    fi
    if [[ $attempt != '—' ]]; then
        info "Watchdog · последняя проверка $attempt · успех $success · попыток смены IP $retries/2 · класс сбоя $failure."
    fi
    if [[ $stale == true ]]; then
        warn 'Watchdog · результат устарел, выход через Psiphon не подтверждён.'
    elif [[ $exhausted == true ]]; then
        warn 'Выход Psiphon неисправен. Попытки исчерпаны. Проверка восстановления каждые 15 минут.'
    elif [[ $application == healthy ]]; then
        info 'Watchdog · ответ Gemini через Psiphon подтверждён.'
    elif [[ $application == failed ]]; then
        warn 'Watchdog · проверка выхода Psiphon не пройдена.'
    elif [[ $reason == retrying ]]; then
        warn 'Watchdog · после смены IP ожидается проверка Gemini.'
    else
        info 'Watchdog · нет данных о доступности Gemini через текущий выход.'
    fi
    _psiphon_gemini_history "$region" "$port"
    jq -e '.status == "healthy" or .status == "unknown"' <<< "$report" >/dev/null
}

_psiphon_new_region() {
    local region
    if [[ ${3:-} == retry-menu && $1 == 0 ]]; then printf '0\n'; return; fi
    region=$(_psiphon_region "$1") || return 1
    if [[ $region == *,* || $region == "$2" || ( -z $region && ${3:-} != retry-menu ) ]]; then
        fail 'Выберите другой регион Psiphon.'
        return 1
    fi
    printf '%s\n' "$region"
}

_psiphon_menu_region_pool() {
    local raw=$1 region normalized=''
    local -a entries=()
    if [[ $raw != *,* ]]; then
        [[ -f $_psiphon_environment && ! -L $_psiphon_environment ]] || return 1
        raw=$(sed -n 's/^REGION_POOL=//p' "$_psiphon_environment") || return 1
        # Upstream writes a quoted, space-separated list. Never source the env file.
        case "$raw" in
            \'*\') raw=${raw:1:${#raw}-2} ;;
            \"*\") raw=${raw:1:${#raw}-2} ;;
        esac
        if [[ $raw == *$'\n'* || ! $raw =~ ^[a-zA-Z,[:blank:]]*$ ]]; then return 0; fi
    fi
    read -r -a entries <<< "${raw//,/ }"
    for region in "${entries[@]}"; do
        region=$(_psiphon_region "$region" 2>/dev/null) || continue
        if [[ -n $region && ,$normalized, != *,"$region",* ]]; then normalized+=${normalized:+,}$region; fi
    done
    printf '%s\n' "$normalized"
}

psiphon_check_menu() (
    local result=0 PSIPHON_RETRY_APPLIED=no
    psiphon_check_gemini '' check setup-result || result=$?
    case $result in
        21|22|23) ;;
        *) return "$result" ;;
    esac
    if [[ ${UI_INTERACTIVE:-no} != yes ]] || ! psiphon_is_managed; then return "$result"; fi
    _psiphon_managed_retry_menu "$result"
)

psiphon_connection_menu() {
    local PSIPHON_RETRY_APPLIED
    if ! psiphon_is_managed; then
        fail 'Смена выхода доступна для Psiphon, настроенного мастером в [2] → [3].'
        return 1
    fi
    while true; do
        PSIPHON_RETRY_APPLIED=no
        _psiphon_managed_retry_menu 0 || return
        [[ $PSIPHON_RETRY_APPLIED == yes ]] || return 0
    done
}

_psiphon_managed_retry_menu() {
    local status=$1 saved_region saved_active PSIPHON_REGION PSIPHON_PORT PSIPHON_RETRY_POOL
    saved_region=$(_psiphon_settings_region) || return 1
    saved_active=$(_psiphon_env_region) || return 1
    PSIPHON_REGION=$saved_region
    PSIPHON_PORT=$(psiphon_active_port) || return 1
    PSIPHON_RETRY_POOL=$(_psiphon_menu_region_pool "$saved_region") || return 1
    info "Текущий регион Psiphon · ${saved_active:-auto}."
    info 'При переподключении сеансы через Psiphon прервутся.'
    _psiphon_retry_menu choose "$status" _psiphon_run_managed_attempt "$saved_region" "$saved_active" "$PSIPHON_RETRY_POOL"
}

_psiphon_run_managed_attempt() (
    local current=$1 active_region=$2 regions=$3
    shift 3
    local locked_region locked_port locked_pool locked_active
    release_acquire_lock nowait || return 1
    require_no_pending || return 1
    if ! psiphon_is_managed || ! locked_region=$(_psiphon_settings_region) || ! locked_port=$(psiphon_active_port) ||
       ! locked_active=$(_psiphon_env_region) || ! locked_pool=$(_psiphon_menu_region_pool "$locked_region") ||
       [[ $locked_region != "$current" || $locked_active != "$active_region" || $locked_pool != "$regions" || $locked_port != "$PSIPHON_PORT" ]]; then
        fail 'Настройки Psiphon изменились. Запустите проверку ещё раз.'
        return 1
    fi
    release_run_locked "$@"
)
