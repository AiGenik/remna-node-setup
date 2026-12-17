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

# Menu positions and expected terminal handlers are independent of MENU_ACTIONS.
cases=(
    '1.1|install_wizard' '1.2|install_wizard node-only' '1.5|guide'
    '1.3.1|add_selfsteal' '1.3.2|configure_security' '1.3.3|vpn_port_wizard' '1.3.4|configure_bbr'
    '1.3.5|configure_ipv6' '1.3.6|configure_traffic_guard' '1.3.7|repair_security_boot' '1.3.8|shared_tls'
    '1.4.1|standalone_port_preflight' '1.4.2|status_all' '1.4.3|doctor'
    '1.4.4|audit_live' '1.4.5|check_dns' '1.4.6|node_logs'
    '2.1|psiphon_check_gemini' '2.2|psiphon_status' '2.3|psiphon_configure'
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
