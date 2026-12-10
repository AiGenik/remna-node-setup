#!/usr/bin/env bash
# shellcheck disable=SC2034 # The sourced modules consume the fixture paths and UI flags.
set -euo pipefail

# Optionally point at the payload installed by an upgrade test.
PROJECT_DIR=${1:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)}
fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"' EXIT
CONFIG_DIR=$fixture/config
STATE_DIR=$fixture/state
NODE_DIR=$fixture/node
BACKUP_DIR=$fixture/backups
NODE_SECRET=$CONFIG_DIR/node.secret
mkdir -p "$CONFIG_DIR" "$STATE_DIR" "$BACKUP_DIR/snapshot"
for module in "$PROJECT_DIR"/lib/*.sh; do
    # shellcheck disable=SC1090
    source "$module"
done
RELEASE_LOCK=$fixture/lock
RELEASE_COMMAND=$fixture/inactive-command
_psiphon_environment=$fixture/vps-psiphon
_psiphon_install_paths=("$_psiphon_environment")
printf 'SOCKS_PORT=1081\n' > "$_psiphon_environment"
ui_init
UI_INTERACTIVE=yes
UI_CLEAR=no

# shellcheck disable=SC2317,SC2329 # The menu calls these fixture functions from sourced modules.
(
    rc=22 managed=yes pending=no busy=no saved='CA,DE,NL' pool_changed=no reconnect_result=5
    _psiphon_environment="$fixture/check-env"
    printf 'EGRESS_REGION=CA\n' > "$_psiphon_environment"
    psiphon_check_gemini() {
        if [[ ${3:-} != setup-result && $rc == 22 ]]; then return 2; fi
        return "$rc"
    }
    psiphon_is_managed() { [[ $managed == yes ]]; }
    _psiphon_settings_region() { printf '%s\n' "$saved"; }
    psiphon_active_port() { echo 1081; }
    release_acquire_lock() {
        [[ $busy == no ]] || return 1
        if [[ $pool_changed == yes ]]; then sed -i '/^REGION_POOL=/d' "$_psiphon_environment"; fi
        echo locked > "$fixture/menu-lock"
    }
    require_no_pending() { [[ $pending == no ]]; }
    psiphon_reconnect_same_region() {
        require_no_pending || return 1
        [[ -s "$fixture/menu-lock" && $1 == CA && $2 == 1081 ]] || return 1
        printf '%s\n' "$1 $2" >> "$fixture/reconnected"
        return "$reconnect_result"
    }
    run_connection() {
        local expected=$1 input=$2 status=0
        rm -f -- "$fixture/changed-region" "$fixture/reconnected"
        psiphon_connection_menu <<< "$input" >"$fixture/screen" 2>"$fixture/prompt" || status=$?
        [[ $status == "$expected" ]]
    }
    psiphon_apply_settings() {
        [[ -s "$fixture/menu-lock" && $3 == setup-result ]] && printf '%s %s\n' "$1" "$2" > "$fixture/changed-region"
    }
    check_rejected() {
        local expected=$1 input=$2 status=0
        psiphon_check_menu <<< "$input" >"$fixture/screen" 2>"$fixture/prompt" || status=$?
        [[ $status == "$expected" && ! -e $fixture/changed-region ]]
    }
    for rc in 0 1 2 3 4; do
        check_rejected "$rc" $'y\nNL'
        [[ ! -s $fixture/prompt ]]
    done
    (
        psiphon_check_gemini() { warn 'Google запросил проверку необычного трафика.'; return 3; }
        show_menu <<< $'2\n1\n\nq' > "$fixture/screen" 2> "$fixture/prompt"
        grep -Fq 'Google запросил проверку необычного трафика.' "$fixture/prompt"
        if grep -Fq 'Команда завершилась с ошибкой.' "$fixture/prompt"; then exit 1; fi
        psiphon_configure() { warn 'Изменения установки Psiphon отменены.'; return 3; }
        show_menu <<< $'2\n3\n\nq' > "$fixture/screen" 2> "$fixture/prompt"
        grep -Fq 'Изменения установки Psiphon отменены.' "$fixture/prompt"
        if grep -Fq 'Команда завершилась с ошибкой.' "$fixture/prompt"; then exit 1; fi
    )
    rc=22 managed=no
    check_rejected 22 $'y\nNL'
    [[ ! -s $fixture/prompt ]]
    managed=yes
    check_rejected 22 ''
    grep -Fq 'Переподключить Psiphon в CA и проверить IP и Gemini?' "$fixture/prompt"
    [[ ! -e $fixture/reconnected ]]
    busy=yes
    check_rejected 1 $'y\ny\n'
    busy=no pending=yes
    check_rejected 1 $'y\ny\n'
    pending=no rc=21
    psiphon_check_menu <<< $'y\ny\n' >"$fixture/screen" 2>"$fixture/prompt"
    [[ $(<"$fixture/reconnected") == 'CA 1081' && $(<"$fixture/changed-region") == 'DE,NL,CA 1081' ]]

    reconnect_result=0
    run_connection 0 '1'
    [[ $(<"$fixture/reconnected") == 'CA 1081' && ! -e $fixture/changed-region ]]
    if grep -Fq 'Выбрать другой регион' "$fixture/prompt"; then exit 1; fi
    for reconnect_result in 3 5 21 22; do
        run_connection "$reconnect_result" $'1\nn'
        [[ -s $fixture/reconnected && ! -e $fixture/changed-region ]]
        grep -Fq 'Выбрать другой регион' "$fixture/prompt"
    done
    reconnect_result=4
    run_connection 4 $'1\ny'
    [[ -s $fixture/reconnected && ! -e $fixture/changed-region ]]
    if grep -Fq 'Выбрать другой регион' "$fixture/prompt"; then exit 1; fi
    run_connection 0 $'2\nNL'
    [[ ! -e $fixture/reconnected && $(<"$fixture/changed-region") == 'NL,CA,DE 1081' ]]
    run_connection 0 0
    [[ ! -e $fixture/changed-region && ! -e $fixture/reconnected ]]
    managed=no
    run_connection 1 '1'
    [[ ! -e $fixture/changed-region && ! -e $fixture/reconnected ]]
    managed=yes

    saved=CA
    printf "REGION_POOL='ZZ CA fi NL FI'\n" >> "$_psiphon_environment"
    run_connection 0 $'2\n'
    grep -Fq '[FI]' "$fixture/prompt"
    [[ $(<"$fixture/changed-region") == 'FI,NL,CA 1081' ]]
    pool_changed=yes
    run_connection 1 $'2\n'
    grep -Fq 'Настройки Psiphon изменились' "$fixture/prompt"
    pool_changed=no
    export SAMPLE_REGION=FI
    printf 'REGION_POOL="%s"\n' "\$SAMPLE_REGION" >> "$_psiphon_environment"
    run_connection 0 $'2\nauto\nCA\nNL,DE\nnl'
    [[ $(<"$fixture/changed-region") == 'NL 1081' ]]
    saved=''
    printf 'EGRESS_REGION=\n' > "$_psiphon_environment"
    run_connection 5 $'1\nn'
    [[ ! -e $fixture/reconnected && ! -e $fixture/changed-region ]]
    grep -Fq 'В режиме auto текущая страна не задана.' "$fixture/prompt"
    # Even on a terminal the CLI command performs only the probe.
    rm -f "$fixture/changed-region"
    rc=22 command_rc=0
    dispatch psiphon check <<< $'y\nNL' >"$fixture/screen" 2>"$fixture/prompt" || command_rc=$?
    [[ $command_rc == 2 && ! -s $fixture/prompt && ! -e $fixture/changed-region ]]
)

# Use the actual component menu and progress renderer. The fixture replaces
# package installation and tunnel apply, recording every requested country.
# shellcheck disable=SC2317,SC2329 # The wizard invokes the callbacks in ui_run.
(
    psiphon_select_settings() { PSIPHON_REGION=DE; PSIPHON_PORT=1081; }
    psiphon_choose_ru() { echo no; }
    apt_install_missing() { :; }
    node_prepare_docker() { :; }
    psiphon_is_managed() { return 1; }
    _psiphon_existing_install() { [[ ${external:-no} == yes ]]; }
    psiphon_apply_settings() {
        [[ $2 == 1081 && $3 == setup-result ]] || return 1
        printf '%s\n' "$1" >> "$fixture/attempts"
        [[ ${1%%,*} == CA ]] || return "$verdict"
    }
    psiphon_status() { :; }
    psiphon_show_profile() { echo 'Профиль готов'; }

    verdict=21
    show_menu <<< $'2\n3\ny\ny\nCA\n\nq' > "$fixture/screen" 2> "$fixture/prompt"
    [[ $(< "$fixture/attempts") == $'DE\nCA' ]]
    grep -Fq 'Профиль готов' "$fixture/screen"
    for verdict in 21 22 23; do
        : > "$fixture/attempts"
        show_menu <<< $'2\n3\ny\nn\n\nq' > "$fixture/screen" 2> "$fixture/prompt"
        [[ $(< "$fixture/attempts") == DE ]]
        grep -Fq 'Выбрать другой регион' "$fixture/prompt"
        if grep -Fq 'Команда завершилась с ошибкой.' "$fixture/prompt"; then exit 1; fi
    done
    for verdict in 1 2 3 4; do
        : > "$fixture/attempts"
        show_menu <<< $'2\n3\ny\n\nq' > "$fixture/screen" 2> "$fixture/prompt"
        [[ $(< "$fixture/attempts") == DE ]]
        if grep -Fq 'Выбрать другой регион' "$fixture/prompt"; then exit 1; fi
    done
    external=yes verdict=21
    show_menu <<< $'2\n3\ny\n\nq' > "$fixture/screen" 2> "$fixture/prompt"
    if grep -Fq 'Выбрать другой регион' "$fixture/prompt"; then exit 1; fi

    # Confirming a retry suggests an untried region. The next failure still offers a choice.
    : > "$fixture/attempts"
    external=no verdict=23 PSIPHON_REGION='' PSIPHON_PORT=1081
    psiphon_setup_phase ui_run 'Psiphon' <<< $'y\n\ny\nCA' > "$fixture/screen" 2> "$fixture/prompt"
    [[ $(< "$fixture/attempts") == $'\nNL\nCA' ]]
    grep -Fq 'код одной страны) → [NL]' "$fixture/prompt"
    grep -Fq 'код одной страны) → [DE]' "$fixture/prompt"

    # A retry in the full wizard advances exactly one phase and retains the configured pool.
    UI_INSTALL_CANCEL_FILE=$fixture/cancel
    : > "$UI_INSTALL_CANCEL_FILE"
    : > "$fixture/attempts"
    external=no verdict=22 PSIPHON_REGION=DE,CA,NL PSIPHON_PORT=1081
    UI_INSTALL_PHASES=('Gemini через Psiphon')
    UI_PROGRESS_DONE=0
    psiphon_setup_phase ui_install_phase <<< $'y\nCA' > "$fixture/screen" 2> "$fixture/prompt"
    [[ $(< "$fixture/attempts") == $'DE,CA,NL\nCA,NL,DE' && $UI_PROGRESS_DONE == 1 ]]

    for keys in q $'y\nq'; do
        : > "$UI_INSTALL_CANCEL_FILE"
        : > "$fixture/attempts"
        PSIPHON_REGION='' UI_PROGRESS_DONE=0 result=0
        psiphon_setup_phase ui_install_phase <<< "$keys" > "$fixture/screen" 2> "$fixture/prompt" || result=$?
        [[ $result == 130 && $(wc -l < "$fixture/attempts") == 1 && $UI_PROGRESS_DONE == 0 ]]
    done
)

# Menu positions and expected terminal handlers are independent of MENU_ACTIONS.
cases=(
    '1.1|install_wizard' '1.2|install_wizard node-only' '1.5|guide'
    '1.3.1|add_selfsteal' '1.3.2|configure_security' '1.3.3|vpn_port_wizard' '1.3.4|configure_bbr'
    '1.3.5|configure_ipv6' '1.3.6|configure_traffic_guard' '1.3.7|repair_security_boot'
    '1.4.1|standalone_port_preflight' '1.4.2|status_all' '1.4.3|doctor'
    '1.4.4|audit_live' '1.4.5|check_dns' '1.4.6|node_logs'
    '2.1|psiphon_check_menu' '2.2|psiphon_connection_menu' '2.3|psiphon_configure'
    '2.4|profile' '2.5|profile-ru'
    '3.1|show_versions' '3.2|update_all manual' '3.3|update_node force'
    '3.4|psiphon_update_action' '3.5|configure_traffic_guard' '3.6|update_system_packages'
    '3.7|release_update' '3.8|release_rollback' '3.9|auto_update_configure'
    '4.1|create_backup' '4.2|do_restore snapshot' '4.3|confirm_network' '4.4|rollback_pending'
)
# The cases travel through all six submenu links.
[[ ${#MENU_ACTIONS[@]} == $((${#cases[@]} + 6)) ]] || {
    echo 'Menu changed: extend the upgrade matrix.' >&2; exit 1;
}
record() { local call="$*"; printf '%s\n' "${call% }" >> "$fixture/called"; }
ui_restart_menu() { record restart; }
for entry in "${cases[@]}"; do
    handler=${entry#*|}
    handler=${handler%% *}
    case "$handler" in guide|profile|profile-ru) continue ;; esac
    declare -F "$handler" >/dev/null || { echo "Missing handler: $handler" >&2; exit 1; }
    # Only these hardcoded function names are replaced. Menu navigation, dispatch,
    # setup locking, legacy config parsing and both Psiphon profiles run normally.
    eval "$handler() { record $handler \"\$@\"; }"
done

test_path() {
    local route=$1 expected=$2 output input
    input=${route//./$'\n'}
    case "$route" in
        4.2) input+=$'\nsnapshot' ;;
        2.4|2.5) input+=$'\nall' ;;
    esac
    : > "$fixture/called"
    show_menu > "$fixture/screen" 2> "$fixture/errors" <<< "$input"$'\n\nq' || return 1
    if grep -Fq 'Команда завершилась с ошибкой.' "$fixture/errors"; then return 1; fi
    case "$expected" in
        guide) grep -Fq 'Скопируйте Node Port и Secret Key.' "$fixture/screen"; return ;;
        profile|profile-ru)
            sed -n '/^{$/,/^}$/p' "$fixture/screen" > "$fixture/profile"
            [[ -s $fixture/profile ]] || return 1
            jq -e --arg mode "$expected" '
                any(.outbounds[]; .tag == "psiphon-out" and .settings.port == 1081)
                and any(.routing.rules[]; .ruleTag == "gemini-psiphon-tcp")
                and ([.routing.rules[] | select(.outboundTag == "psiphon-out" and .network == "tcp")
                      | .domain[]?, .ip[]?] as $r
                     | (($r | index("geosite:category-ru") != null) == ($mode == "profile-ru"))
                       and (($r | index("geoip:ru") != null) == ($mode == "profile-ru")))
            ' "$fixture/profile" >/dev/null
            return
            ;;
        release_update|release_rollback) expected+=$'\nrestart' ;;
    esac
    output=$(<"$fixture/called")
    [[ $output == "$expected" ]]
}

# These three sets of fields match save_config in v0.1.0, v1.0.0 and v1.3.11.
base='{"schema":1,"node_domain":"node.example.com","node_port":3003,"panel_ips":"192.0.2.1",
       "ssh_port":22,"admin_ips":"198.51.100.2","selfsteal":"yes","bbr":"yes","traffic_guard":"no"}'
for version in 0.1.0 1.0.0 1.3.11; do
    jq --arg version "$version" '
        if $version == "0.1.0" then . else . + {selfsteal_server:"nginx", security:"yes", vpn_ports:"8443/tcp"} end
        | if $version == "1.3.11" then . + {disable_ipv6:"yes"} else . end
    ' <<< "$base" > "$CONFIG_DIR/node.json"
    load_config
    [[ $NODE_PORT == 3003 && $SSH_PORT == 22 ]]
    case "$version" in
        0.1.0) [[ $SELFSTEAL_SERVER == caddy && $VPN_PORTS == 443/tcp && $DISABLE_IPV6 == no ]] ;;
        1.0.0) [[ $SELFSTEAL_SERVER == nginx && $VPN_PORTS == 8443/tcp && $DISABLE_IPV6 == no ]] ;;
        1.3.11) [[ $SELFSTEAL_SERVER == nginx && $VPN_PORTS == 8443/tcp && $DISABLE_IPV6 == yes ]] ;;
    esac
    for entry in "${cases[@]}"; do
        if ! test_path "${entry%|*}" "${entry#*|}"; then
            echo "Legacy $version, menu ${entry%|*}: expected ${entry#*|}" >&2
            tail -8 "$fixture/errors" >&2
            exit 1
        fi
    done
    printf 'Legacy %s: %s menu entries verified.\n' "$version" "${#MENU_ACTIONS[@]}"
done
