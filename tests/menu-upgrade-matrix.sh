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
    'start.1|install_wizard' 'start.2|update_all manual' 'start.3|audit_live' 'start.4|guide'
    'modules.1|install_wizard node-only' 'modules.2|add_selfsteal' 'modules.3|shared_tls'
    'modules.4|configure_security' 'modules.5|vpn_port_wizard' 'modules.6|configure_traffic_guard'
    'modules.7|psiphon_configure' 'modules.8|configure_bbr' 'modules.9|configure_ipv6'
    'psiphon.1|psiphon_configure' 'psiphon.2|psiphon_check_gemini' 'psiphon.3|psiphon_status'
    'psiphon.4|profile' 'psiphon.5|profile-ru'
    'checks.1|doctor' 'checks.2|audit_live' 'checks.3|standalone_port_preflight'
    'checks.4|status_all' 'checks.5|check_dns' 'checks.6|node_logs'
    'updates.1|update_all manual' 'updates.2|show_versions' 'updates.3|update_node force'
    'updates.4|psiphon_update_action' 'updates.5|configure_traffic_guard'
    'updates.6|update_system_packages' 'updates.7|release_update' 'updates.8|auto_update_configure'
    'recovery.1|create_backup' 'recovery.2|do_restore snapshot' 'recovery.3|confirm_network'
    'recovery.4|rollback_pending' 'recovery.5|repair_security_boot' 'recovery.6|release_rollback'
)
# Every action in MENU_ACTIONS must be covered by the upgrade matrix.
(( ${#MENU_ACTIONS[@]} == ${#cases[@]} )) || {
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
    local route=$1 expected=$2 output input tab key
    tab=${route%%.*}
    key=${route#*.}
    if [[ $tab == start ]]; then
        input=$key
    else
        input="${tab}"$'\n'"${key}"
    fi
    case "$route" in
        recovery.2) input+=$'\nsnapshot' ;;
        psiphon.4|psiphon.5) input+=$'\nall' ;;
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
