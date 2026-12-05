#!/usr/bin/env bash
# shellcheck disable=SC2154 # Loaded after lib/psiphon.sh.

_psiphon_config_dir=/opt/vps-psiphon/config

_psiphon_exit_ip() {
    local port=$1 address
    valid_port "$port" || return 1
    address=$(curl -q --proto '=https' --noproxy '' --socks5-hostname "127.0.0.1:$port" \
        -fsS --connect-timeout 4 --max-time 7 --max-filesize 128 https://api.ipify.org) || return 1
    [[ -n $address && $address != *[[:space:],]* ]] || return 1
    normalize_ips "$address" 2>/dev/null
}

_psiphon_wait_tunnel() {
    local region=$1 port=$2 image=$3 deadline=$((SECONDS + 45)) logs
    while (( SECONDS < deadline )); do
        if [[ ${4:-} != restore ]]; then ui_install_checkpoint || return; fi
        # SOCKS5 accepts local clients before Psiphon has connected to an exit.
        if _psiphon_verify "$region" "$port" "$image" paused-timer &&
           logs=$(_node_docker logs --tail 160 vps-psiphon 2>&1) &&
           jq -Ren '[inputs | fromjson? | select(.noticeType == "Tunnels") | .data.count]
               | (last // 0) > 0' <<< "$logs" >/dev/null; then
            return 0
        fi
        sleep 1
    done
    return 1
}

_psiphon_reconnect_systemctl() {
    timeout --foreground 35s systemctl "$@"
}

_psiphon_reconnect_finish() {
    local result=$1 stage=$2 config=$3 restart=$4 timer=$5
    local region=$6 port=$7 image=$8
    local failed=0
    trap - EXIT
    trap '' INT TERM HUP
    if [[ $restart == yes ]]; then
        if [[ -d $stage/previous ]]; then
            if ! _psiphon_reconnect_systemctl stop "$_psiphon_service"; then
                failed=1
            elif [[ -e $config || -L $config ]] && ! mv -T -- "$config" "$stage/discard"; then
                failed=1
            elif ! mv -T -- "$stage/previous" "$config"; then
                failed=1
            fi
        fi
        if (( failed == 0 )); then
            if _psiphon_reconnect_systemctl start "$_psiphon_service" &&
               _psiphon_wait_tunnel "$region" "$port" "$image" restore; then
                info 'Восстановлены прежние настройки Psiphon.'
            else
                failed=1
            fi
        fi
    fi
    if [[ $timer == paused ]] && ! _psiphon_reconnect_systemctl start "$_psiphon_timer"; then
        warn 'Не удалось снова запустить таймер проверки Psiphon.'
        failed=1
    fi
    if (( failed )); then
        fail "Не удалось восстановить Psiphon. Сохранены файлы в $stage."
        exit 1
    fi
    rm -rf -- "$stage"
    exit "$result"
}

# The caller holds the release lock while the managed tunnel is replaced.
psiphon_reconnect_same_region() (
    local region=$1 port=$2 image config=$_psiphon_config_dir stage
    local restart=no timer=active watchdog gate=$STATE_DIR/gemini-check.lock fd
    local before after mounted logs reported_region result=0
    if [[ ! $region =~ ^[A-Z]{2}$ ]] || ! valid_port "$port" || ! psiphon_is_managed; then
        fail 'Выберите конкретную страну управляемого Psiphon.'
        return 1
    fi
    image=$(jq -er '.image' "$(_psiphon_marker)") || return 1
    if [[ $(psiphon_active_port) != "$port" ]] || ! _psiphon_verify "$region" "$port" "$image"; then
        fail 'Настройки Psiphon изменились или туннель недоступен.'
        return 1
    fi
    # Match the managed bind mount and use a staging directory on the same filesystem.
    mounted=$(_node_docker container inspect --format '{{json .Mounts}}' vps-psiphon) || return 1
    if [[ $(realpath -e -- "$config") != "$config" || ! -d $config || ! -O ${config%/*} ||
          ! -f $config/psiphon.config || -L $config/psiphon.config ||
          $(sed -n 's/^CONF_DIR=//p' "$_psiphon_environment") != "$config" ]] ||
       ! jq -e --arg config "$config" '
           map(select(.Destination == "/config")) |
           length == 1 and (.[0] | .Type == "bind" and .Source == $config and .RW)
       ' <<< "$mounted" >/dev/null; then
        fail 'Хранилище конфигурации Psiphon не соответствует управляемой установке.'
        return 1
    fi
    if ! { exec {fd}>>"$gate" && flock -n "$fd"; }; then
        fail 'Проверка Gemini уже выполняется или её блокировка недоступна.'
        return 1
    fi
    stage=$(mktemp -d -- "${config%/*}/.reconnect.XXXXXXXX") || return 1
    trap '_psiphon_reconnect_finish "$?" "$stage" "$config" "$restart" "$timer" "$region" "$port" "$image"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    timer=paused
    if ! _psiphon_reconnect_systemctl stop "$_psiphon_timer"; then
        fail 'Не удалось приостановить фоновую проверку Psiphon.'
        return 1
    fi
    watchdog=$(systemctl show -p ActiveState --value "$_psiphon_watchdog") || return 1
    case "$watchdog" in
        inactive|failed) ;;
        *) fail 'Идёт фоновая проверка Psiphon. Повторите после её окончания.'; return 1 ;;
    esac
    if ! _psiphon_verify "$region" "$port" "$image" paused-timer; then
        fail 'Настройки Psiphon изменились. Откройте пункт ещё раз.'
        return 1
    fi
    if ! before=$(_psiphon_exit_ip "$port" 2>/dev/null); then
        warn 'Текущий выходной IP Psiphon не удалось определить.'
        return 5
    fi
    ui_install_checkpoint || return
    info "Переподключаю Psiphon в $region."
    restart=yes
    if ! _psiphon_reconnect_systemctl stop "$_psiphon_service" ||
       ! mkdir "$stage/next" ||
       ! chown --reference="$config" "$stage/next" ||
       ! chmod --reference="$config" "$stage/next" ||
       ! cp -a -- "$config/psiphon.config" "$stage/next/" ||
       ! mv -T -- "$config" "$stage/previous" ||
       ! mv -T -- "$stage/next" "$config" ||
       ! _psiphon_reconnect_systemctl start "$_psiphon_service"; then
        fail 'Не удалось заново запустить Psiphon.'
        return 1
    fi
    _psiphon_wait_tunnel "$region" "$port" "$image" || result=$?
    if (( result != 0 )); then
        if (( result == 1 )); then fail "Туннель Psiphon в регионе $region не поднялся за 45 с."; fi
        return "$result"
    fi
    if ! jq -e --arg region "$region" '.EgressRegion == $region' "$config/psiphon.config" >/dev/null; then
        fail 'Конфигурация нового туннеля не соответствует выбранной стране.'
        return 1
    fi
    logs=$(_node_docker logs --tail 160 vps-psiphon 2>&1) || return 1
    reported_region=$(jq -Rnr '
        [inputs | fromjson? | .data.serverRegion? | strings | select(test("^[A-Z]{2}$"))] | last // ""
    ' <<< "$logs") || return 1
    if [[ -n $reported_region && $reported_region != "$region" ]]; then
        fail "Psiphon сообщил о выходе в $reported_region вместо $region."
        return 1
    fi
    if ! after=$(_psiphon_exit_ip "$port" 2>/dev/null); then
        warn "Новый выходной IP Psiphon не определён. Прежний IP $before."
    elif [[ $after == "$before" ]]; then
        warn "Выходной IP Psiphon остался прежним ($before)."
    else
        info "Выходной IP Psiphon изменился ($before → $after)."
    fi
    ui_install_checkpoint || return
    psiphon_check_gemini "$port" check setup-result "$fd" "$after" || return
    ui_install_checkpoint || return
    restart=no
    [[ -n $after && $after != "$before" ]] || return 5
)
