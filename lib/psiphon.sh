#!/usr/bin/env bash

# Reviewed vps-psiphon 2.1 installer and multi-architecture image.
PSIPHON_UPSTREAM_VERSION=2.1
PSIPHON_UPSTREAM_COMMIT=3172bc0608f1388d0a215cd0da25bded01e580e1
PSIPHON_INSTALLER_SHA256=4715a65bd05d55180f127da53ac45ca8d730cd82bcf20add74374bac401ec7df
PSIPHON_IMAGE=swarupsengupta2007/psiphon@sha256:3cf186a38868eb89d23c6c53357565df935dd91a50dec1117e44fab29262aedc
_psiphon_service=vps-psiphon.service
_psiphon_timer=vps-psiphon-watchdog.timer
_psiphon_watchdog=vps-psiphon-watchdog.service
_psiphon_environment=/etc/default/vps-psiphon
_psiphon_gemini_check=/usr/local/sbin/vps-psiphon-gemini-check
_psiphon_advance_region=/usr/local/sbin/vps-psiphon-advance-region
_psiphon_upstream_watchdog=/usr/local/sbin/vps-psiphon-watchdog
_psiphon_watchdog_dir=/usr/local/libexec/vps-psiphon
_psiphon_tun_tool=/usr/local/libexec/vps-psiphon/tun
_psiphon_watchdog_dropin=/etc/systemd/system/vps-psiphon-watchdog.service.d/55-gemini-failover.conf
_psiphon_watchdog_timer_dropin=/etc/systemd/system/vps-psiphon-watchdog.timer.d/55-gemini-failover.conf
_psiphon_watchdog_lock=/run/lock/vps-psiphon-watchdog.lock
_psiphon_watchdog_state=/var/lib/vps-psiphon-watchdog.state
_psiphon_config_dir=/opt/vps-psiphon/config
_psiphon_default_region_pool='US,CA,NL,DE,FR,SE,GB'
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
    "$_psiphon_advance_region"
    /usr/local/sbin/vps-psiphon-youtube-check
    /opt/vps-psiphon
    "$_psiphon_watchdog_dir/watchdog"
    "$_psiphon_tun_tool"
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
        (.port | type == "number" and . >= 0 and . <= 65535 and . == floor)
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
                [[ ,$out, != *,"$part",* ]] || { fail 'Страна в списке повторяется.'; return 1; }
                out+=${out:+,}$part ;;
            *) fail 'Укажите auto или коды стран из списка Psiphon (например NL или NL,DE,SE).'; return 1 ;;
        esac
    done
    printf '%s\n' "$out"
}

_psiphon_default_port() {
    local port listeners
    if command -v ss >/dev/null; then
        for ((port = 1080; port <= 1090; port++)); do
            listeners=$(ss -H -ltn "sport = :$port") || return 1
            if [[ -z $listeners ]]; then printf '%s\n' "$port"; return 0; fi
        done
    fi
    # Ask the kernel if the usual range is busy or iproute2 is not installed yet.
    python3 - <<'PY'
import socket
with socket.socket() as sock:
    sock.bind(("127.0.0.1", 0))
    print(sock.getsockname()[1])
PY
}

_psiphon_docker_ready() {
    local context mode
    context=$(env -u DOCKER_CONTEXT -u DOCKER_HOST docker context show 2>/dev/null) ||
        { fail 'Для Psiphon нужен работающий локальный Docker Engine.'; return 1; }
    [[ $context == default ]] || { fail 'Для Psiphon нужен локальный контекст Docker default.'; return 1; }
    mode=$(_node_docker container inspect --format '{{.HostConfig.NetworkMode}}' remnanode 2>/dev/null) || mode=
    if [[ -n $mode && $mode != host ]]; then
        fail 'Remnanode должен работать в сети хоста для доступа к TUN.'
        return 1
    fi
}

_psiphon_packet_only() {
    [[ -f $_psiphon_environment && ! -L $_psiphon_environment ]] &&
        grep -Fxq 'MODE=packet' "$_psiphon_environment"
}

_psiphon_transport() {
    if [[ -f $_psiphon_environment ]] && grep -Eq '^(MODE=packet|REMNA_TUN=1|TUN_DEV=)' "$_psiphon_environment"; then
        echo tun
    else
        echo socks
    fi
}

_psiphon_tun_check() {
    if [[ $_psiphon_tun_tool != /usr/local/libexec/vps-psiphon/tun && -x $_psiphon_tun_tool ]]; then
        "$_psiphon_tun_tool" check
    elif [[ -f ${PROJECT_DIR:-}/lib/psiphon-tun.bash ]]; then
        bash "$PROJECT_DIR/lib/psiphon-tun.bash" check
    elif [[ -x $_psiphon_tun_tool ]]; then
        "$_psiphon_tun_tool" check
    else
        return 1
    fi
}

_psiphon_tun_listener() {
    local port=$1 listeners pids state_pid line addr pid
    [[ $(_node_docker container inspect --format '{{.HostConfig.NetworkMode}}' vps-psiphon 2>/dev/null) == host ]] || return 1
    listeners=$(ss -H -ltnp "sport = :$port") || return 1
    [[ -n $listeners ]] || return 1
    pids=$(_node_docker top vps-psiphon -eo pid 2>/dev/null | awk 'NR > 1 && $1 ~ /^[0-9]+$/ {print $1}') || pids=''
    state_pid=$(_node_docker container inspect --format '{{.State.Pid}}' vps-psiphon 2>/dev/null) || state_pid=''
    if [[ $state_pid =~ ^[1-9][0-9]*$ ]]; then pids+=${pids:+$'\n'}$state_pid; fi
    [[ -n $pids ]] || return 1
    while IFS= read -r line; do
        [[ -n $line ]] || continue
        addr=$(awk '{print $4}' <<< "$line")
        case "$addr" in
            "127.0.0.1:$port"|"127.0.0.1%lo:$port"|"[::ffff:127.0.0.1]:$port"|"[::1]:$port"|"[::1]%lo:$port") ;;
            *) return 1 ;;
        esac
        [[ $line =~ pid=([0-9]+) ]] || return 1
        pid=${BASH_REMATCH[1]}
        grep -Fxq -- "$pid" <<< "$pids" || return 1
    done <<< "$listeners"
}

_psiphon_no_listeners() {
    local pids state_pid listeners line pid
    [[ $(_node_docker container inspect --format '{{.HostConfig.NetworkMode}}' vps-psiphon 2>/dev/null) == host ]] || return 1
    pids=$(_node_docker top vps-psiphon -eo pid 2>/dev/null | awk 'NR > 1 && $1 ~ /^[0-9]+$/ {print $1}') || pids=''
    state_pid=$(_node_docker container inspect --format '{{.State.Pid}}' vps-psiphon 2>/dev/null) || state_pid=''
    if [[ $state_pid =~ ^[1-9][0-9]*$ ]]; then pids+=${pids:+$'\n'}$state_pid; fi
    [[ -n $pids ]] || return 1
    listeners=$(ss -H -ltnp) || return 1
    while IFS= read -r line; do
        [[ -n $line ]] || continue
        while [[ $line =~ pid=([0-9]+) ]]; do
            pid=${BASH_REMATCH[1]}
            if grep -Fxq -- "$pid" <<< "$pids"; then return 1; fi
            line=${line#*"${BASH_REMATCH[0]}"}
        done
    done <<< "$listeners"
}

_psiphon_port_owner_ok() {
    local port=$1 bindings
    if [[ $(_psiphon_transport) == tun ]]; then
        _psiphon_tun_listener "$port"
        return
    fi
    bindings=$(_node_docker container inspect --format '{{json .HostConfig.PortBindings}}' vps-psiphon 2>/dev/null) ||
        return 1
    jq -e --arg port "$port" '
        . == {($port + "/tcp"): [{HostIp: "127.0.0.1", HostPort: $port}]}
    ' <<< "$bindings" >/dev/null
}

_psiphon_port_bindings_ok() {
    local port=${1:-0}
    if _psiphon_packet_only; then
        _psiphon_no_listeners && _psiphon_tun_check
        return
    fi
    if [[ $(_psiphon_transport) == tun ]]; then
        _psiphon_tun_listener "$port" && _psiphon_tun_check
        return
    fi
    _psiphon_port_owner_ok "$port"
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
    local port=${1:-0} deadline=$((SECONDS + _psiphon_exit_wait))
    while true; do
        ui_install_checkpoint || return
        if { _psiphon_packet_only || _psiphon_socks_ready "$port"; } && _psiphon_tunnel_connected; then return 0; fi
        if (( SECONDS >= deadline )); then break; fi
        sleep 1
    done
    warn "Туннель Psiphon не подключился за ${_psiphon_exit_wait} с."
    return 1
}

_psiphon_env_region() {
    local region
    [[ -f $_psiphon_environment && ! -L $_psiphon_environment ]] || return 1
    region=$(awk -F= '/^EGRESS_REGION=/{print $2; found=1; exit} END {exit !found}' "$_psiphon_environment") || return 1
    [[ $region =~ ^(|[A-Z]{2})$ ]] || return 1
    printf '%s\n' "$region"
}

_psiphon_env_pool() {
    local line
    line=$(grep '^REGION_POOL=' "$_psiphon_environment") || return 1
    [[ $line =~ ^REGION_POOL=\'([A-Z\ ]*)\'$ ]] || return 1
    printf '%s\n' "${BASH_REMATCH[1]// /,}"
}

_psiphon_settings_region() {
    local saved current
    current=$(_psiphon_env_region) || return 1
    if [[ $(_psiphon_transport) == tun ]]; then
        saved=$(_psiphon_env_pool) || return 1
        if [[ -z $saved ]]; then printf '%s\n' "$current"; return; fi
    elif [[ -f $STATE_DIR/psiphon-regions ]]; then
        # Older managed installations recorded the operator's list separately.
        read -r saved < "$STATE_DIR/psiphon-regions" || return 1
    else
        saved=$_psiphon_default_region_pool
    fi
    [[ $saved =~ ^[A-Z]{2}(,[A-Z]{2})+$ ]] || return 1
    # --region starts with the first entry. Keep the active country on reinstall.
    if [[ ,$saved, == *,"$current",* && ${saved%%,*} != "$current" ]]; then
        saved="$current${saved#*,"$current"},${saved%%,"$current"*}"
    fi
    printf '%s\n' "$saved"
}

_psiphon_external_endpoint() {
    local port=${1:-0}
    if _psiphon_packet_only; then
        systemctl is-active --quiet "$_psiphon_service" && _psiphon_port_bindings_ok 0
        return
    fi
    [[ -f $_psiphon_environment && ! -L $_psiphon_environment ]] &&
        [[ $(_psiphon_env_port) == "$port" ]] &&
        systemctl is-active --quiet "$_psiphon_service" &&
        _psiphon_port_bindings_ok "$port" && _psiphon_socks_ready "$port"
}

_psiphon_verify_timer() {
    systemctl is-enabled --quiet "$_psiphon_timer" || return 1
    systemctl is-active --quiet "$_psiphon_timer"
}

_psiphon_verify_config() {
    local region=${1%%,*} port=${2:-0} image=$3 config actual
    systemctl is-active --quiet "$_psiphon_service" || return 1
    _psiphon_port_bindings_ok "$port" || return 1
    [[ -f $_psiphon_environment && ! -L $_psiphon_environment ]] &&
        [[ $(stat -c '%u %a' -- "$_psiphon_environment") == '0 600' ]] || return 1
    actual=$(_node_docker container inspect --format '{{.State.Status}} {{.Config.Image}}' vps-psiphon) || return 1
    [[ $actual == "running $image" ]] || return 1
    if _psiphon_packet_only; then
        config=$(awk '/^(IMAGE|MODE|TUN_DEV|TUN_ADDR|TUN_TABLE|EGRESS_REGION)=/' "$_psiphon_environment" | LC_ALL=C sort) ||
            return 1
        [[ $config == "$(printf '%s\n' "EGRESS_REGION=$region" "IMAGE=$image" 'MODE=packet' 'TUN_ADDR=10.9.1.2' 'TUN_DEV=vps-psiphon' 'TUN_TABLE=5101')" ]] ||
            return 1
        jq -e --arg region "$region" '
            .DisableLocalHTTPProxy == true and .DisableLocalSocksProxy == true and
            (.ListenInterface // "") == "" and .EgressRegion == $region
        ' "$_psiphon_config_dir/psiphon.config" >/dev/null
        return
    fi
    config=$(awk '/^(IMAGE|BIND|SOCKS_PORT|PUBLISH_HTTP|EGRESS_REGION)=/' "$_psiphon_environment" | LC_ALL=C sort) ||
        return 1
    [[ $config == "$(printf '%s\n' 'BIND=127.0.0.1' "EGRESS_REGION=$region" "IMAGE=$image" 'PUBLISH_HTTP=0' "SOCKS_PORT=$port")" ]] ||
        return 1
    jq -e --argjson port "$port" --arg region "$region" '
        .DisableLocalHTTPProxy == true and .LocalSocksProxyPort == $port and .EgressRegion == $region
    ' "$_psiphon_config_dir/psiphon.config" >/dev/null
}

_psiphon_verify() {
    _psiphon_verify_timer && _psiphon_verify_config "$1" "$2" "$3" &&
        { _psiphon_packet_only || _psiphon_socks_ready "$2"; }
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
    local port
    if _psiphon_packet_only; then return 1; fi
    if psiphon_is_managed; then
        port=$(jq -er '.port' "$(_psiphon_marker)") || return 1
        valid_port "$port" || return 1
        printf '%s\n' "$port"
        return 0
    fi
    if _psiphon_existing_install; then
        _psiphon_env_port
        return 0
    fi
    return 1
}

# The command and its exit code belong to vps-psiphon. No retries or IP changes here.
psiphon_check_gemini() (
    if ! psiphon_is_managed || [[ $(_psiphon_transport) != tun ]] || ! _psiphon_native_files; then
        fail "Для штатной проверки требуется управляемый Psiphon $PSIPHON_UPSTREAM_VERSION с TUN."
        return 1
    fi
    local guard_fd
    exec {guard_fd}>"$_psiphon_watchdog_lock" || return 1
    flock -n "$guard_fd" || { warn 'Psiphon занят. Дождитесь завершения текущей проверки.'; return 1; }
    _psiphon_tun_check || { fail 'Маршрут TUN недоступен.'; return 1; }
    exec "$_psiphon_gemini_check"
)

_psiphon_started() {
    local started stamp
    started=$(_node_docker container inspect --format '{{.State.StartedAt}}' vps-psiphon 2>/dev/null) || return 1
    stamp=$(_node_docker logs --tail 200 vps-psiphon 2>&1 | jq -Rnr '[inputs | fromjson? |
        select(.noticeType=="ConnectedServerRegion" or .noticeType=="ConnectedServer") |
        .timestamp | strings | select(test("^[0-9T:Z.+-]+$"))] | last // ""' 2>/dev/null) || stamp=''
    [[ -n $started ]] && printf '%s%s\n' "$started" "${stamp:+_$stamp}"
}

psiphon_outbound() {
    local port=${1:-}
    if [[ $(_psiphon_transport) == tun ]]; then
        _psiphon_tun_check || { fail 'Маршрут TUN не подтверждён.'; return 1; }
        jq -n '{tag:"psiphon-out",protocol:"freedom",sendThrough:"10.9.1.2",
                streamSettings:{sockopt:{domainStrategy:"ForceIPv4"}}}'
        return
    fi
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

# Only the upstream installer writes the three scripts. Verify them byte for byte.
_psiphon_native_files() {
    [[ -x $_psiphon_upstream_watchdog && -x $_psiphon_gemini_check &&
       -x $_psiphon_advance_region &&
       $(_psiphon_digest "$_psiphon_upstream_watchdog") == 23f79ad9a3ba28ebbd8b14c4a81748913ffbe40cae2f38c99e880a5e00232138 &&
       $(_psiphon_digest "$_psiphon_gemini_check") == b54923cc9189b1834af3cc9bcebcea3a422efd05b4aaa5636055ff6afe1af6ee &&
       $(_psiphon_digest "$_psiphon_advance_region") == f8641048cdf4297ce7308da8c56739088458e49e3ca394b955921b2769500bf4 ]]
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

_psiphon_launch_matches() {
    local launch=$1 expected=$2
    [[ $launch == *"path=$expected ;"* && ${launch#*path=} != *'path='* &&
       ( $launch != *argv\[\]=* || $launch == *"argv[]=$expected ;"* ) ]]
}

_psiphon_unit_layout() {
    local service timer launch
    service=$(systemctl show -p DropInPaths --value "$_psiphon_watchdog") || return 1
    timer=$(systemctl show -p DropInPaths --value "$_psiphon_timer") || return 1
    launch=$(systemctl show -p ExecStart --value "$_psiphon_service") || return 1
    local override
    for override in $service; do
        case $override in
            "$_psiphon_watchdog_dropin") ;;
            */systemd/system/service.d/*.conf)
                [[ -r $override ]] || return 1
                if grep -Eq '^[[:space:]]*(Exec|Environment|WorkingDirectory|RootDirectory|User)' "$override"; then return 1; fi ;;
            *) return 1 ;;
        esac
    done
    [[ ( -z $timer || $timer == "$_psiphon_watchdog_timer_dropin" ) &&
       $(systemctl show -p Unit --value "$_psiphon_timer") == "$_psiphon_watchdog" ]] &&
        _psiphon_launch_matches "$launch" /usr/local/sbin/vps-psiphon-run
}

_psiphon_digest() {
    local sum
    [[ -f $1 && ! -L $1 ]] || return 1
    sum=$(sha256sum < "$1") && printf '%s\n' "${sum%% *}"
}

_psiphon_known_checks() {
    local w=$_psiphon_watchdog_dir/watchdog g=$_psiphon_watchdog_dir/gemini-check watchdog_hash probe_hash
    if [[ ! -e $w && ! -e $g ]]; then return 0; fi
    if cmp -s "$PROJECT_DIR/lib/psiphon-native.bash" "$w" && [[ ! -e $g ]]; then return 0; fi
    watchdog_hash=$(_psiphon_digest "$w") || return 1
    probe_hash=$(_psiphon_digest "$g") || return 1
    # Reviewed pre-release builds of 1.4.2.
    case "$watchdog_hash:$probe_hash" in
        138b6df9bc4798a848106d472b3023f521b9b9dc0aac8331f844b086f253aec4:d3eb08bef38f2ad220b443c73dcbac222589b79128dfb16a2d701814e76558f7|\
        56b5679f8feffd7f01abe14c244f1864c0572ba8341faf3b1321d234b4cf07ff:14f4ccaeb74abb3ef2beda9e13f0de4cb9f52fee3fead90a3128fbe0ac954431|\
        e9211ddf07675fd2593d9a003101ebb7b99d44e6b8f33fddf3e265191b1d8089:8713281d717696332093c1446fbdaabbee7e92fe0f4e0b0435dc29d6c9b61038|\
        9dbfe7bec81b66be26f3c44f7c535c49008b9f30da92ccc0ed88b4395b641633:46f5b7b507dda8546f0a19fc3f156fee95f3e66b04e01ccf5d4c5aec75bb81dd|\
        539638ea491273e4a618ce7fa5994e9d24d62b6cbac96b670763ea30ed0bdb7d:46f5b7b507dda8546f0a19fc3f156fee95f3e66b04e01ccf5d4c5aec75bb81dd) return 0 ;;
    esac
    # Remna Node Setup 1.3.22, 1.3.23 and 1.4.0–1.4.1 generated the same
    # Gemini probe but three different watchdogs from pinned vps-psiphon 1.3.
    [[ $probe_hash == 8f40e220375e3ea4084422db55be22f639a8e19575e89f372112b1df96f2ae96 ]] || return 1
    case $watchdog_hash in
        ad0cd3e857c0283645300ef38fd10c3ef81465c85b4ab8a66a741c89b9e69691|\
        94ab5c3f4b126794d83ffc6eb39373541d0d6d3480b463c84d52ebf5c94a09b7|\
        cda44bf42a14262206b99ef6575b2df8f9b614057d1af30cb020fcf80439869f) return 0 ;;
        *) return 1 ;;
    esac
}

_psiphon_known_tun_tool() {
    local tun_hash
    if [[ ! -e $_psiphon_tun_tool ]]; then return 0; fi
    [[ -x $_psiphon_tun_tool && ! -L $_psiphon_tun_tool ]] || return 1
    if cmp -s "$PROJECT_DIR/lib/psiphon-tun.bash" "$_psiphon_tun_tool"; then return 0; fi
    tun_hash=$(_psiphon_digest "$_psiphon_tun_tool") || return 1
    # Reviewed Remna Node Setup 1.4.3–1.4.8 builds.
    case "$tun_hash" in
        7d529a46197573455f061e365825be7cd7971f485566558ae12b8850b61489a1|\
        37cc5e7120fbd4f09709652d308b735768891a5adcdee5797fb32c971f686850|\
        8276a476684b37ac6d38a6d35bb36c29a59880976c71f3ab2cba59a36fd8debc) return 0 ;;
        *) return 1 ;;
    esac
}

# Supply the list to --region. The upstream installer writes REGION_POOL and
# advance-region owns EGRESS_REGION after installation.
_psiphon_verify_pool() {
    local regions=$1 pool='' deny country
    if [[ $regions == *,* ]]; then pool=${regions//,/ }; fi
    grep -Fxq "REGION_POOL='$pool'" "$_psiphon_environment" || return 1
    deny=$(grep '^DENY_REGIONS=' "$_psiphon_environment") || return 1
    [[ $deny =~ ^DENY_REGIONS=\'([A-Z\ ]*)\'$ ]] || return 1
    deny=${BASH_REMATCH[1]}
    for country in ${regions//,/ }; do
        [[ " $deny " != *" $country "* ]] || { fail "Страна $country запрещена в DENY_REGIONS."; return 1; }
    done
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
    _psiphon_native_files || { fail "Штатные файлы Psiphon $PSIPHON_UPSTREAM_VERSION не прошли проверку."; return 1; }
    cp "$PROJECT_DIR/lib/psiphon-native.bash" "$stage/watchdog" || return 1
    printf '[Service]\nExecStart=\nExecStart=%s/watchdog\n' "$_psiphon_watchdog_dir" > "$stage/dropin" || return 1
    printf '%s\n' '[Timer]' 'OnBootSec=' 'OnUnitActiveSec=' 'OnActiveSec=60s' \
        'OnUnitInactiveSec=60s' 'AccuracySec=5s' > "$stage/legacy-timer" || return 1
    for path in "$_psiphon_watchdog_dir" "${_psiphon_watchdog_dropin%/*}" "${_psiphon_watchdog_timer_dropin%/*}" "${paths[@]}"; do
        [[ ! -L $path ]] || { fail "Обнаружена сторонняя ссылка $path."; return 1; }
    done
    if [[ -e $_psiphon_watchdog_dropin ]] && ! cmp -s "$stage/dropin" "$_psiphon_watchdog_dropin"; then
        fail "Обнаружены внешние настройки systemd в $_psiphon_watchdog_dropin."
        return 1
    fi
    if [[ -e $_psiphon_watchdog_timer_dropin ]] && ! cmp -s "$stage/legacy-timer" "$_psiphon_watchdog_timer_dropin"; then
        fail "Обнаружены внешние настройки systemd в $_psiphon_watchdog_timer_dropin."
        return 1
    fi
    launch=$(systemctl show -p ExecStart --value "$_psiphon_watchdog") || return 1
    if ! _psiphon_unit_layout || ! _psiphon_known_checks ||
       { ! _psiphon_launch_matches "$launch" "${paths[0]}" && ! _psiphon_launch_matches "$launch" "$_psiphon_upstream_watchdog"; }; then
        fail 'Обнаружены сторонние проверки или настройки служб Psiphon.'
        return 1
    fi
    if [[ $(_psiphon_transport) != tun || -L $_psiphon_tun_tool ]]; then
        fail 'Для штатной проверки требуется режим TUN.'
        return 1
    fi
    if ! _psiphon_known_tun_tool; then
        fail 'Локальная настройка TUN изменена.'
        return 1
    fi
    if _psiphon_launch_matches "$launch" "${paths[0]}" &&
        cmp -s "$stage/watchdog" "${paths[0]}" && [[ ! -e ${paths[1]} ]] &&
        [[ -x $_psiphon_tun_tool ]] && cmp -s "$PROJECT_DIR/lib/psiphon-tun.bash" "$_psiphon_tun_tool" &&
        cmp -s "$stage/dropin" "${paths[2]}" && [[ ! -e ${paths[3]} ]] &&
        [[ -x ${paths[0]} ]]; then
        return 0
    fi
    if systemctl is-active --quiet "$_psiphon_timer"; then restart_timer=yes; fi
    paths+=("$_psiphon_tun_tool")
    path_snapshot "$stage" "${paths[@]}" || return 1
    if mkdir -p -- "$_psiphon_watchdog_dir" "${_psiphon_watchdog_dropin%/*}" &&
        _psiphon_publish_watchdog_file "$PROJECT_DIR/lib/psiphon-tun.bash" "$_psiphon_tun_tool" 0755 &&
        _psiphon_publish_watchdog_file "$stage/watchdog" "${paths[0]}" 0755 &&
        rm -f -- "${paths[1]}" "${paths[3]}" &&
        { rmdir -- "${_psiphon_watchdog_timer_dropin%/*}" 2>/dev/null || :; } &&
        _psiphon_publish_watchdog_file "$stage/dropin" "${paths[2]}" 0644 && systemctl daemon-reload &&
        launch=$(systemctl show -p ExecStart --value "$_psiphon_watchdog") &&
        _psiphon_unit_layout && _psiphon_launch_matches "$launch" "${paths[0]}" &&
        cmp -s "$stage/watchdog" "${paths[0]}" && [[ ! -e ${paths[1]} ]] &&
        cmp -s "$stage/dropin" "${paths[2]}" && [[ ! -e ${paths[3]} ]] &&
        { [[ $restart_timer == no ]] || systemctl restart "$_psiphon_timer"; }; then
        return 0
    fi
    if ! path_restore "$stage" "${paths[@]}" || ! systemctl daemon-reload ||
        { [[ $restart_timer == yes ]] && ! systemctl restart "$_psiphon_timer"; }; then
        trap - EXIT
        warn "Резервная копия watchdog Psiphon сохранена в $stage."
    fi
    fail 'Не удалось включить штатную проверку Psiphon.'
)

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
    if [[ ${adding_tun:-no} == yes ]]; then
        bash "$PROJECT_DIR/lib/psiphon-tun.bash" cleanup || errors=1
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
    set -o pipefail
    local region=$1 port=0 mode=${3:-configure} managed=no stage path touched=no extras
    local old_active=no old_enabled=no old_timer_active=no old_timer_enabled=no
    local installed old_version old_commit old_image guard_fd deny country previous_transport adding_tun=no
    local -a deny_args=()
    previous_transport=$(_psiphon_transport) || return 1
    region=$(_psiphon_region "$region") || return 1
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
    stage=$(mktemp -d "$STATE_DIR/.psiphon.XXXXXX") || return 1
    trap '_psiphon_finish_install "$?" "$stage" "$touched" "$old_active" "$old_enabled" "$old_timer_active" "$old_timer_enabled" || exit 1' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP

    if [[ $managed == yes ]]; then
        installed=$(jq -er '[.version, .commit, .image] | @tsv' "$(_psiphon_marker)") || return 1
        IFS=$'\t' read -r old_version old_commit old_image <<< "$installed"
        if dpkg --compare-versions "$PSIPHON_UPSTREAM_VERSION" lt "$old_version"; then
            if [[ $mode == update ]]; then
                warn "Совместимого обновления для Psiphon $old_version пока нет."
                return 0
            fi
            fail "Для перенастройки Psiphon $old_version нужен совместимый выпуск не старше установленного."
            return 1
        fi
        if _psiphon_packet_only && [[ $PSIPHON_UPSTREAM_VERSION == "$old_version" &&
              $PSIPHON_UPSTREAM_COMMIT == "$old_commit" && $PSIPHON_IMAGE == "$old_image" &&
              $(_psiphon_settings_region) == "$region" && $(jq -er .port "$(_psiphon_marker)") == "$port" ]] &&
            grep -Fxq 'IMPERSONATE_GEMINI=1' "$_psiphon_environment" &&
            grep -Fxq 'FAIL_THRESHOLD=2' "$_psiphon_environment" &&
            grep -Fxq 'BULK_TEST_MB=4' "$_psiphon_environment" &&
            _psiphon_verify "$region" "$port" "$old_image"; then
            _psiphon_install_watchdog || return 1
            info "Psiphon $old_version (TUN) уже работает. Настройки проверены."
            return 0
        fi
    fi
    _psiphon_download_installer "$stage/upstream.sh" || return 1
    bash -n "$stage/upstream.sh" || return 1
    storage_guard image || return 1
    exec {guard_fd}> "$_psiphon_watchdog_lock" || return 1
    flock -w 180 "$guard_fd" || return 1
    if [[ -e ${_psiphon_config_dir%/*}/.remna-rotation ]]; then
        fail 'Незавершённое восстановление Psiphon. Настройки не изменены.'
        return 1
    fi
    if [[ $managed == yes ]]; then
        _psiphon_known_checks || { fail "Не удалось распознать проверки Psiphon в $_psiphon_watchdog_dir. Файлы сохранены без изменений."; return 1; }
        if [[ $mode == update && $(_psiphon_settings_region) != "$region" ]]; then
            fail 'Во время подготовки обновления сменился регион. Повторите обновление.'
            return 1
        fi
        deny=$(grep '^DENY_REGIONS=' "$_psiphon_environment") || return 1
        [[ $deny =~ ^DENY_REGIONS=\'([A-Z\ ]*)\'$ ]] || { fail 'Проверьте DENY_REGIONS.'; return 1; }
        deny=${BASH_REMATCH[1]}
        for country in ${region//,/ }; do
            [[ " $deny " != *" $country "* ]] || { fail "Страна $country запрещена в DENY_REGIONS."; return 1; }
        done
        deny_args=(--deny-regions "$deny")
    fi
    old_active=$(active "$_psiphon_service") || return 1
    old_enabled=$(enabled "$_psiphon_service") || return 1
    old_timer_active=$(active "$_psiphon_timer") || return 1
    old_timer_enabled=$(enabled "$_psiphon_timer") || return 1
    if [[ $previous_transport == tun ]]; then
        if [[ $managed != yes ]] ||
           { ! _psiphon_tun_check && ! bash "$PROJECT_DIR/lib/psiphon-tun.bash" ensure && ! _psiphon_prepare_tun; }; then
            fail 'Проверьте существующий интерфейс TUN и таблицу 5101.'
            return 1
        fi
    else
        _psiphon_prepare_tun || return 1
        adding_tun=yes
    fi
    _psiphon_install_paths+=("$_psiphon_watchdog_state" "${_psiphon_watchdog_state%.state}.seen")
    path_snapshot "$stage" "${_psiphon_install_paths[@]}" || return 1
    touched=yes
    if [[ $old_timer_active == yes ]]; then systemctl stop "$_psiphon_timer" || return 1; fi
    if [[ $(active "$_psiphon_watchdog") == yes ]]; then systemctl stop "$_psiphon_watchdog" || return 1; fi
    if [[ -e $_psiphon_watchdog_timer_dropin ]]; then
        printf '%s\n' '[Timer]' 'OnBootSec=' 'OnUnitActiveSec=' 'OnActiveSec=60s' \
            'OnUnitInactiveSec=60s' 'AccuracySec=5s' > "$stage/legacy-timer" || return 1
        if ! cmp -s "$stage/legacy-timer" "$_psiphon_watchdog_timer_dropin"; then
            fail "Обнаружены внешние настройки systemd в $_psiphon_watchdog_timer_dropin."
            return 1
        fi
        rm -f -- "$_psiphon_watchdog_timer_dropin" &&
            { rmdir -- "${_psiphon_watchdog_timer_dropin%/*}" 2>/dev/null || :; } &&
            systemctl daemon-reload || return 1
    fi
    # The old generated watchdog used a different format. The upstream script
    # sources this file as shell code. Start with empty counters on migration.
    if [[ $managed == yes && $previous_transport != tun ]]; then
        rm -f -- "$_psiphon_watchdog_state" || return 1
    fi
    [[ ! -L $_psiphon_watchdog_dir && ! -L $_psiphon_tun_tool ]] || return 1
    mkdir -p -- "$_psiphon_watchdog_dir" || return 1
    _psiphon_publish_watchdog_file "$PROJECT_DIR/lib/psiphon-tun.bash" "$_psiphon_tun_tool" 0755 || return 1

    info "Настраивается Psiphon $PSIPHON_UPSTREAM_VERSION (TUN)."
    if ! env -u DOCKER_HOST -u DOCKER_CONTEXT -u BASH_ENV -u ENV -u NAME -u HTTP_PORT -u SOCKS_PORT -u DEVICE_REGION \
        bash "$stage/upstream.sh" --packet --region "$region" \
        --impersonate-gemini --image "$PSIPHON_IMAGE" \
        "${deny_args[@]}" 9<&- {guard_fd}>&- 2>&1 | tee "$stage/install.log"; then
        tail -n 10 -- "$stage/install.log" >&2
        return 1
    fi
    [[ -f $_psiphon_environment && ! -L $_psiphon_environment ]] || return 1
    chmod 0600 -- "$_psiphon_environment" || return 1
    if [[ $managed == yes ]]; then grep -Fxq "DENY_REGIONS='$deny'" "$_psiphon_environment" || return 1; fi
    if ! _psiphon_packet_only || ! grep -Fxq 'IMPERSONATE_GEMINI=1' "$_psiphon_environment" ||
        ! grep -Fxq 'FAIL_THRESHOLD=2' "$_psiphon_environment" ||
        ! grep -Fxq 'BULK_TEST_MB=4' "$_psiphon_environment" ||
        ! _psiphon_verify_pool "$region" || ! _psiphon_verify_config "$region" "$port" "$PSIPHON_IMAGE"; then
        fail "Не удалось подтвердить настройки Psiphon $PSIPHON_UPSTREAM_VERSION и TUN."
        return 1
    fi
    _psiphon_wait_exit "$port" || return 1
    curl -q --noproxy '*' -4 --interface 10.9.1.2 -fsS --max-time 15 --retry 1 \
        -o /dev/null https://www.gstatic.com/generate_204 ||
        { fail 'Нет связи через TUN. Возвращаю прежний режим.'; return 1; }
    _psiphon_install_watchdog "$guard_fd" || return 1
    jq -n --arg version "$PSIPHON_UPSTREAM_VERSION" --arg commit "$PSIPHON_UPSTREAM_COMMIT" \
        --arg image "$PSIPHON_IMAGE" --arg region "$region" --argjson port "$port" '{
        schema: 1, upstream: "Chara-Freedom/vps-psiphon", version: $version, commit: $commit,
        image: $image, region: $region, port: $port
    }' > "$stage/marker.json" || return 1
    if ! systemctl enable --now "$_psiphon_timer" || ! _psiphon_verify_timer; then
        fail 'Не удалось запустить таймер watchdog Psiphon.'
        return 1
    fi
    chmod 0600 "$stage/marker.json" && mv -f -- "$stage/marker.json" "$(_psiphon_marker)" || return 1
    info "Psiphon $PSIPHON_UPSTREAM_VERSION (TUN) включён. Штатная проверка работает раз в 5 минут."
    if [[ $previous_transport != tun ]]; then
        info 'Для клиентов замените psiphon-out в копии профиля этой ноды. Шаблон доступен по команде psiphon outbound.'
    fi
)

_psiphon_prepare_tun() {
    bash "$PROJECT_DIR/lib/psiphon-tun.bash" prepare
}

psiphon_select_settings() {
    local region=$_psiphon_default_region_pool
    if psiphon_is_managed; then
        region=$(_psiphon_settings_region) || return 1
        PSIPHON_PORT=0
    elif _psiphon_existing_install; then
        if _psiphon_packet_only; then
            PSIPHON_PORT=0
            if ! _psiphon_external_endpoint 0; then
                fail 'Для существующего Psiphon в режиме TUN нужен работающий сервис и маршрут 10.9.1.2.'
                return 1
            fi
            PSIPHON_REGION=$(_psiphon_env_region) || return 1
            info 'Будет использован действующий внешний Psiphon · TUN 10.9.1.2.'
            return 0
        fi
        PSIPHON_PORT=$(_psiphon_env_port) || return 1
        if ! _psiphon_external_endpoint "$PSIPHON_PORT"; then
            fail 'Для существующего Psiphon нужен действующий SOCKS5, опубликованный только на 127.0.0.1 без HTTP-порта.'
            return 1
        fi
        PSIPHON_REGION=$(_psiphon_env_region) || return 1
        info "Будет использован действующий внешний Psiphon на 127.0.0.1:$PSIPHON_PORT."
        return 0
    else
        PSIPHON_PORT=0
    fi
    if [[ $(_psiphon_transport) != tun ]]; then _psiphon_prepare_tun || return 1; fi
    # shellcheck disable=SC2034 # Read by the calling installation wizard.
    PSIPHON_REGION=$(wizard_input 'Регион Psiphon (auto, одна страна US или автосмена по списку US,CA,NL)' "${region:-auto}" _psiphon_region)
} 9<&- # Read-only probes must not pass the operation lock to their helpers.

psiphon_apply_settings() {
    local region=$1 port=${2:-0}
    if ! psiphon_is_managed && _psiphon_existing_install; then
        if _psiphon_packet_only; then
            _psiphon_external_endpoint 0 || { fail 'Внешний TUN Psiphon недоступен.'; return 1; }
            return 0
        fi
        _psiphon_external_endpoint "$port" || { fail 'Внешний SOCKS5 Psiphon недоступен.'; return 1; }
        return 0
    fi
    _psiphon_install "$region" "$port"
}

psiphon_setup_phase() {
    "$@" psiphon_apply_settings "$PSIPHON_REGION" "$PSIPHON_PORT"
}

psiphon_configure() {
    local PSIPHON_REGION PSIPHON_PORT consent ru=no
    psiphon_select_settings || return
    if [[ $UI_INTERACTIVE == yes ]]; then ru=$(psiphon_choose_ru) || return; fi
    if psiphon_is_managed || ! _psiphon_existing_install || _psiphon_packet_only; then
        info 'Профиль Xray будет использовать TUN 10.9.1.2.'
    else
        info "Профиль будет использовать SOCKS5 Psiphon по TCP 127.0.0.1:$PSIPHON_PORT."
    fi
    consent=$(yes_no 'Установить или перенастроить Psiphon?' n) || return 1
    [[ $consent == yes ]] || return 0
    ui_run 'Подготовка Psiphon' apt_install_missing curl python3 iproute2 || return
    if ! command -v docker >/dev/null; then ui_run 'Docker для Psiphon' node_prepare_docker || return 1; fi
    psiphon_setup_phase ui_run "Psiphon $PSIPHON_UPSTREAM_VERSION · настройка TUN" || return
    psiphon_status || return 1
    psiphon_show_profile "$PSIPHON_PORT" "$ru"
}

psiphon_update() {
    local region
    if ! psiphon_is_managed; then return 0; fi
    if [[ $(active "$_psiphon_service") != yes || $(enabled "$_psiphon_service") != yes ]]; then
        info 'Psiphon остановлен или выключен из автозагрузки. Обновление пропущено.'
        return 0
    fi
    region=$(_psiphon_settings_region) || return 1
    _psiphon_install "$region" 0 update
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
    local managed=false marker region port image local_state=failed timer=failed launch started=''
    if psiphon_is_managed; then
        managed=true
        marker=$(_psiphon_marker) || return 1
        region=$(_psiphon_env_region 2>/dev/null) || region=$(jq -er '.region' "$marker") || return 1
        port=$(jq -er '.port' "$marker") || return 1
        image=$(jq -er '.image' "$marker") || return 1
        if _psiphon_verify_config "$region" "$port" "$image" &&
            { _psiphon_packet_only || _psiphon_socks_ready "$port"; }; then
            local_state=healthy
        fi
        if _psiphon_verify_timer; then timer=healthy; fi
    elif _psiphon_existing_install; then
        region=$(_psiphon_env_region 2>/dev/null || :)
        if _psiphon_packet_only; then
            port=0
            if systemctl is-active --quiet "$_psiphon_service" 2>/dev/null && _psiphon_tun_check; then
                local_state=healthy
            fi
        else
            port=$(_psiphon_env_port)
            if systemctl is-active --quiet "$_psiphon_service" 2>/dev/null && _psiphon_socks_ready "$port"; then
                local_state=healthy
            fi
        fi
        if systemctl is-active --quiet "$_psiphon_timer" 2>/dev/null; then timer=healthy; fi
    else
        printf 'null\n'
        return 0
    fi
    local region_mode=fixed pool='' log='' transport
    transport=$(_psiphon_transport)
    if [[ -z $region ]]; then region_mode=auto; fi
    if [[ $transport == tun ]]; then
        pool=$(_psiphon_env_pool) || pool=''
        if [[ -n $pool ]]; then region_mode=list; fi
        launch=$(systemctl show -p ExecStart --value "$_psiphon_watchdog" 2>/dev/null) || launch=''
        if { { _psiphon_launch_matches "$launch" "$_psiphon_watchdog_dir/watchdog" &&
               cmp -s "$PROJECT_DIR/lib/psiphon-native.bash" "$_psiphon_watchdog_dir/watchdog"; } ||
             _psiphon_launch_matches "$launch" "$_psiphon_upstream_watchdog"; } && _psiphon_native_files; then
            log=/var/log/vps-psiphon-watchdog.log
            started=$(_psiphon_started) || started=''
        fi
    fi
    python3 "$PROJECT_DIR/lib/psiphon-status.py" "$log" "$started" |
        jq -ec --argjson managed "$managed" --arg region "${region%%,*}" --argjson port "$port" \
            --arg mode "$region_mode" --arg pool "$pool" --arg transport "$transport" \
            --arg local "$local_state" --arg timer "$timer" --arg log "$log" '
            {verdict:null, last_attempt:null, stale:null} + . + {
                transport:$transport, managed:$managed, region:$region, port:$port, mode:$mode,
                regions:($pool|split(",")), local:$local, timer:$timer,
                watchdog:(if $log != "" then "vps-psiphon" else null end),
                status:(if $local != "healthy" then "failed" elif $timer != "healthy" then "degraded"
                        elif $managed and $log == "" then "unknown" else "healthy" end)
            }'
}

_psiphon_summary() {
    jq -r '
        def title: {healthy:"работает", failed:"ошибка", unknown:"не проверен"}[.] // "—";
        def verdict: if .stale then "данные устарели" else
            {native_reply:"OK", refused:"отказ 1060", captcha:"CAPTCHA на странице",
             "denied-country":"запрещённая страна", inconclusive:"нет однозначного результата",
             error:"ошибка проверки"}[.verdict // ""] // "нет данных" end;
        "Служба Psiphon " + (.local|title) + " · таймер " + (.timer|title) +
        (if .mode == "list" then " · страны " + (.regions|join(",")) else "" end),
        "Последняя проверка Gemini · " + verdict +
        (if .last_attempt then " · " + (.last_attempt|todateiso8601) else "" end)'
}

psiphon_status() {
    local report row region port label=Psiphon bind=127.0.0.1 ext_ver bulk via managed local_state timer
    report=$(psiphon_status_json) || return 1
    if [[ $report == null ]]; then
        info 'Psiphon не установлен.'
        return 0
    fi
    row=$(jq -er '[.managed, (if .region == "" then "auto" else .region end), .port, .local, .timer] | @tsv' <<< "$report") || return 1
    IFS=$'\t' read -r managed region port local_state timer <<< "$row"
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
    if _psiphon_packet_only; then
        via='TUN 10.9.1.2'
    else
        via="SOCKS5 ${bind:-127.0.0.1}:$port"
        if [[ $(_psiphon_transport) == tun ]]; then via="TUN 10.9.1.2 · локальный $via"; fi
    fi
    if [[ $local_state != healthy ]]; then
        warn "$label · проверьте службу и конфигурацию · $via."
    elif _psiphon_tunnel_connected; then
        info "$label работает · $via · регион $region."
    else
        info "$label запущен · $via · регион $region · туннель ещё не подтверждён."
    fi
    _psiphon_summary <<< "$report" || return 1
    [[ $local_state == healthy && $timer == healthy ]]
}
