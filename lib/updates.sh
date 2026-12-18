#!/usr/bin/env bash

update_effects_touch_network() {
    grep -Eq '^(ufw|iptables|ipset|nftables|openssh-server|openssh-sftp-server)$' <<< "$1"
}

update_ufw_rules_fingerprint() {
    # TrafficGuard may insert an empty line when it rewrites its UFW block.
    awk 'NF' "$1" | sha256sum
}

update_firewall_fingerprint() (
    local rules tool
    LC_ALL=C ufw status verbose || return
    sha256sum -- /etc/default/ufw || return
    for rules in /etc/ufw/before.rules /etc/ufw/before6.rules; do
        update_ufw_rules_fingerprint "$rules" || return
    done
    find /etc/ufw -type f ! -path /etc/ufw/before.rules ! -path /etc/ufw/before6.rules \
        -exec sha256sum -- {} + | LC_ALL=C sort || return
    awk '
        $1 ~ /^(create|add)$/ && $2 ~ /^SCANNERS-BLOCK-V[46]$/ { next }
        !/^#/ && NF { print }
    ' /etc/ipset.conf || return
    for tool in iptables-save ip6tables-save; do
        "$tool" | awk '
            /^#/ { next }
            /^:/ { sub(/\[[0-9]+:[0-9]+\]$/, "[0:0]") }
            { print }
        ' || return
    done
)

update_guard_verified() {
    local stage=$1 before=$2 after
    traffic_guard_apply "$stage" || return
    after=$(update_firewall_fingerprint) || return
    if [[ $before != "$after" ]]; then
        fail 'TrafficGuard изменил общие правила firewall. Восстанавливаю снимок.'
        return 1
    fi
}

update_guard_automatic() {
    local stage=$1 before
    if [[ -z ${ADMIN_IPS:-} ]] || ! traffic_guard_firewall_active; then
        warn 'TrafficGuard ждёт ручного обновления. Нужна проверенная защита и доверенный IP SSH.'
        return 0
    fi
    before=$(update_firewall_fingerprint) || return
    run_change network --verified-network update_guard_verified "$stage" "$before"
}

traffic_guard_daily() (
    local stage
    [[ -s $STATE_DIR/traffic-guard/version ]] || return 0
    if [[ -e $CONFIG_DIR/node.json ]]; then load_config || return
    else load_host_settings || return; fi
    [[ $ENABLE_TRAFFIC_GUARD == yes ]] || return 0
    if [[ -z $ADMIN_IPS || ( -n $NODE_PORT && -z $PANEL_IPS ) ]] || ! traffic_guard_firewall_active; then
        fail 'Для обновления базы проверьте защиту и доверенные адреса SSH и панели.'
        return 1
    fi
    stage=$(mktemp -d "$STATE_DIR/.daily-guard.XXXXXX") || return
    trap 'rm -rf -- "$stage"' EXIT
    traffic_guard_prepare "$stage" lists || return
    if update_guard_needs_apply "$stage"; then
        update_guard_automatic "$stage"
    else
        info 'Все три списка TrafficGuard актуальны.'
    fi
)

update_guard_needs_apply() {
    [[ -f $1/traffic-guard ]] || ! traffic_guard_verify "$1" 2>/dev/null
}

update_combined_network() {
    local packages=$1 guard=$2
    if [[ -n $packages ]]; then apply_system_package_updates "$packages" || return; fi
    if [[ -n $guard ]]; then traffic_guard_apply "$guard" || return; fi
}

apply_combined_updates() (
    local mode=$1 result=$2 plan='' effects='' pending_packages='' guard_stage='' pending_guard=''
    local configured=no ufw_state=inactive apt_plan_ok=yes NODE_VERSION=''
    if [[ -e $CONFIG_DIR/node.json ]]; then
        load_config || { fail 'Не удалось прочитать настройки ноды.'; return 1; }
        configured=yes
    elif [[ -e $CONFIG_DIR/host.json ]]; then
        load_host_settings || return
        configured=yes
    fi
    if ! plan=$(system_package_update_plan); then
        warn 'Не удалось проверить обновления пакетов APT.'
        result=1
        apt_plan_ok=no
        plan=
    fi
    if [[ $mode == auto && -n $plan ]]; then
        local filtered
        filtered=$(awk -F '\t' '$1 !~ /^(ufw|iptables|ipset|nftables|openssh-server|openssh-sftp-server)$/' <<< "$plan") || return
        if [[ $filtered != "$plan" ]]; then
            warn 'Пакеты firewall ждут запуска «Обновить всё» из SSH.'
            plan=$filtered
        fi
    fi
    if [[ -n $plan ]]; then
        if ! effects=$(apt_upgrade_installed_effects "$plan"); then
            result=1
        elif [[ $mode == auto ]] && update_effects_touch_network "$effects"; then
            warn 'Изменение зависимостей firewall ждёт ручного обновления.'
        elif [[ -n $effects ]]; then
            if update_effects_touch_network "$effects" && command -v ufw >/dev/null; then
                if ! ufw_state=$(security_ufw_state); then
                    warn 'Не удалось проверить UFW. Пакеты firewall пропущены.'
                    ufw_state=unknown
                    result=1
                fi
            fi
            printf 'Пакеты APT · %s\n' "$(paste -sd ' ' <<< "$effects")"
            case "$ufw_state" in
                active) pending_packages=$plan ;;
                inactive)
                    ui_run 'Системные пакеты' apply_system_package_updates "$plan" || result=1
                    ;;
            esac
        fi
    elif [[ $apt_plan_ok == yes ]]; then
        info 'Для выбранных пакетов APT обновлений нет.'
    fi

    if [[ -f $CONFIG_DIR/node.json && -n $NODE_PORT ]] && _node_owned_config; then
        if [[ $mode == auto && -z ${NODE_VERSION:-} ]] && ! node_verify; then
            warn 'Нода недоступна. Автообновление ноды пропущено.'
        else
            update_node if-needed || result=1
        fi
    elif [[ $mode == manual ]] && { [[ -f $CONFIG_DIR/node.json ]] || _node_external_inspect; }; then
        update_node if-needed || result=1
    fi
    if psiphon_is_managed; then
        psiphon_update || result=1
    elif [[ $mode == manual ]] && declare -F _psiphon_existing_install >/dev/null && _psiphon_existing_install; then
        info 'Внешний vps-psiphon сохранён без перезаписи.'
    fi

    if [[ $configured == yes && $ENABLE_TRAFFIC_GUARD == yes && -s $STATE_DIR/traffic-guard/version ]]; then
        get_admin_ip || return
        guard_stage=$(mktemp -d "$STATE_DIR/.update-guard.XXXXXX") || return
        trap 'rm -rf -- "$guard_stage"' EXIT
        if ! ui_run 'Проверка версии и базы TrafficGuard' traffic_guard_prepare "$guard_stage"; then
            result=1
        elif update_guard_needs_apply "$guard_stage"; then
            if [[ $mode == auto ]]; then
                update_guard_automatic "$guard_stage" || result=1
            else
                pending_guard=$guard_stage
            fi
        else
            info 'TrafficGuard и список сканеров актуальны.'
        fi
    elif [[ $mode == manual ]] && [[ ! -s $STATE_DIR/traffic-guard/version ]] &&
         declare -F _traffic_guard_external_present >/dev/null && _traffic_guard_external_present; then
        info 'Внешний TrafficGuard (/etc/ipset.conf) сохранён без перезаписи.'
    fi

    if [[ -n $pending_packages || -n $pending_guard ]]; then
        run_change network update_combined_network "$pending_packages" "$pending_guard" || result=1
    fi
    if (( result == 0 )); then info 'Обновление завершено.'; else warn 'Есть ошибки обновления. Смотрите вывод выше.'; fi
    return "$result"
)

update_all() {
    local mode=$1 previous current consent result=0
    if [[ $mode == manual && $UI_INTERACTIVE == yes ]]; then
        ui_attention 'Службы могут перезапуститься. Для firewall нужен новый SSH-сеанс.'
        consent=$(yes_no '  Обновить установленные компоненты?' n) || return
        [[ $consent == yes ]] || return 0
    fi
    if [[ -s $CONFIG_DIR/release-repository ]]; then
        previous=$(release_get_optional_link "$RELEASE_ROOT/current") || return
        release_update || result=1
        current=$(release_get_optional_link "$RELEASE_ROOT/current") || return
        if [[ $current != "$previous" ]]; then
            local -a handoff=(__apply-updates "$mode" "$result")
            if [[ -n ${SSH_MENU_TICKET:-} ]]; then handoff+=("$SSH_MENU_TICKET"); fi
            exec "$RELEASE_COMMAND" "${handoff[@]}"
        fi
    else
        info 'Репозиторий скрипта не задан. Обновляю установленные компоненты.'
    fi
    apply_combined_updates "$mode" "$result"
}

_updates_github_tag() {
    local repo=$1 metadata
    metadata=$(curl -fsSL --proto '=https' --connect-timeout 6 --max-time 12 \
        "https://api.github.com/repos/$repo/releases/latest" 2>/dev/null) || return 1
    jq -er '.tag_name | strings' <<< "$metadata" 2>/dev/null
}

_updates_pad_col() {
    local width=$1 text=$2 pad
    pad=$(( width - ${#text} ))
    (( pad > 0 )) || pad=0
    printf '%s%*s' "$text" "$pad" ''
}

_updates_print_row() {
    local component=$1 current=${2:--} latest=${3:--} status=${4-}
    if [[ -z $status ]]; then
        if [[ $current == '-' || $current == 'не установлен' ]]; then
            status='—'
        elif [[ $current == 'внешний' || $current == 'latest' || $current == 'установлен' ]]; then
            status='внешний'
        elif [[ $latest == '-' || $latest == 'недоступно' ]]; then
            status='онлайн недоступно'
        elif [[ ${current#v} == "${latest#v}" ]]; then
            status='✓ актуален'
        elif [[ ${current#v} =~ ^[0-9]+([.][0-9]+)*$ && ${latest#v} =~ ^[0-9]+([.][0-9]+)*$ ]]; then
            if dpkg --compare-versions "${current#v}" gt "${latest#v}"; then
                status='установлена новее'
            else
                status='↑ есть обновление'
            fi
        else
            status='версия не сопоставлена'
        fi
    fi
    printf '  %s %s %s %s\n' \
        "$(_updates_pad_col 24 "$component")" \
        "$(_updates_pad_col 18 "$current")" \
        "$(_updates_pad_col 18 "$latest")" \
        "$status"
}

show_versions() {
    local tool_cur tool_lat repo='AiGenik/remna-node-setup'
    local node_cur='не установлен' node_lat='недоступно' node_img node_status=''
    local tg_cur='не установлен' tg_lat='недоступно'
    local psi_cur='не установлен' psi_lat='недоступно' psi_marker
    local pkg pkg_cur pkg_lat pkg_status

    if [[ -n ${CONFIG_DIR:-} && -s $CONFIG_DIR/release-repository ]]; then
        repo=$(< "$CONFIG_DIR/release-repository")
    fi
    tool_cur=$(version_get version 2>/dev/null || printf 'неизвестно')
    tool_lat=$(_updates_github_tag "$repo" 2>/dev/null || printf 'недоступно')

    if [[ -n ${NODE_DIR:-} ]] && _node_owned_config; then
        node_img=$(jq -er '.services.remnanode.image // empty' "$NODE_DIR/compose.yaml" 2>/dev/null || :)
        node_cur=$(_node_pinned_image_version "$node_img" 2>/dev/null || :)
        if [[ -z $node_cur ]]; then
            node_cur=${node_img##*:}
            node_cur=${node_cur%%@*}
            node_cur=${node_cur#v}
        fi
        [[ -n $node_cur ]] || node_cur='установлен'
        if (
            NODE_VERSION=''
            load_config 2>/dev/null && [[ -n $NODE_VERSION ]]
        ); then
            node_status='Закреплена'
        fi
    elif declare -F _node_external_inspect >/dev/null && _node_external_inspect; then
        node_cur=${_NODE_EXT_VERSION:-внешний}
    fi
    if declare -F _node_latest_tag >/dev/null; then
        node_lat=$(_node_latest_tag 2>/dev/null || printf 'недоступно')
        node_lat=${node_lat#v}
    fi

    if [[ -s $STATE_DIR/traffic-guard/version ]]; then
        tg_cur=$(< "$STATE_DIR/traffic-guard/version")
    elif declare -F _traffic_guard_external_version >/dev/null &&
         tg_cur=$(_traffic_guard_external_version 2>/dev/null); then
        :
    else
        tg_cur='не установлен'
    fi
    tg_lat=$(_updates_github_tag 'dotX12/traffic-guard' 2>/dev/null || printf 'недоступно')
    tg_lat=${tg_lat#v}

    if psi_marker=$(_psiphon_marker 2>/dev/null) && [[ -s $psi_marker ]]; then
        psi_cur=$(jq -r '.version // "установлен"' "$psi_marker" 2>/dev/null || printf 'установлен')
    elif declare -F _psiphon_existing_install >/dev/null && _psiphon_existing_install; then
        psi_cur=$(_psiphon_env_version 2>/dev/null || printf 'внешний')
    fi
    if declare -F psiphon_latest_version >/dev/null; then
        psi_lat=$(psiphon_latest_version 2>/dev/null || printf 'недоступно')
    fi

    ui_section 'Версии компонентов (установлено / онлайн)'
    printf '  %s %s %s %s\n' \
        "$(_updates_pad_col 24 'Компонент')" \
        "$(_updates_pad_col 18 'Установлено')" \
        "$(_updates_pad_col 18 'Актуально')" \
        'Статус'
    printf '  %s %s %s %s\n' \
        '────────────────────────' '──────────────────' '──────────────────' '─────────────────'
    _updates_print_row 'remna-node-setup' "${tool_cur#v}" "${tool_lat#v}"
    _updates_print_row 'Remnawave Node / Xray' "$node_cur" "$node_lat" "$node_status"
    _updates_print_row 'TrafficGuard' "$tg_cur" "$tg_lat"
    _updates_print_row 'Psiphon (vps-psiphon)' "$psi_cur" "$psi_lat"
    for pkg in nginx certbot ufw fail2ban docker-ce; do
        pkg_cur=$(apt_installed_version "$pkg" 2>/dev/null || :)
        [[ -n $pkg_cur ]] || continue
        pkg_lat=$(LC_ALL=C apt-cache policy "$pkg" 2>/dev/null | awk '$1 == "Candidate:" && !found {print $2; found=1}') || pkg_lat=''
        if [[ -z $pkg_lat || $pkg_lat == '(none)' ]]; then
            pkg_lat='-'
            pkg_status='нет кеша apt'
        elif dpkg --compare-versions "$pkg_cur" lt "$pkg_lat"; then
            pkg_status='↑ есть обновление'
        elif dpkg --compare-versions "$pkg_cur" gt "$pkg_lat"; then
            pkg_status='установлена новее'
        else
            pkg_status='✓ актуален'
        fi
        _updates_print_row "$pkg" "$pkg_cur" "$pkg_lat" "$pkg_status"
    done
    if command -v timedatectl >/dev/null 2>&1; then
        printf '\n'
        if [[ $(timedatectl show -p NTPSynchronized --value 2>/dev/null || :) == yes ]]; then
            info 'Синхронизация времени NTP · активна.'
        else
            warn 'Синхронизация времени NTP · не подтверждена.'
        fi
    fi
}
