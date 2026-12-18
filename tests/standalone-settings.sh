#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=lib/common.sh
source "$PROJECT_DIR/lib/common.sh"
# shellcheck source=lib/ui.sh
source "$PROJECT_DIR/lib/ui.sh"
# shellcheck source=lib/security.sh
source "$PROJECT_DIR/lib/security.sh"
# shellcheck source=lib/manager.sh
source "$PROJECT_DIR/lib/manager.sh"
# shellcheck source=lib/standalone.sh
source "$PROJECT_DIR/lib/standalone.sh"

CONFIG_DIR=$(mktemp -d)
STATE_DIR=$CONFIG_DIR
# shellcheck disable=SC2034 # Used by security_ensure_ntp in lib/security.sh.
TIMESYNCD_CONF_DIR=$CONFIG_DIR/timesyncd.conf.d
trap 'rm -rf -- "$CONFIG_DIR"' EXIT
UI_INTERACTIVE=no
UFW_MODE=inactive
SKIP_APPLY=no

apt_install_missing() { :; }
apt_install_current() { :; }
release_wait_for_apt() { :; }
prepare_security() { :; }
get_admin_ip() { ADMIN_IP=192.0.2.7; }
detect_ssh_port() { printf '2202\n'; }
wizard_input() { printf 'node.example.com\n'; }
select_selfsteal_server() { printf '%s\n' "${2:-$1}"; }
selfsteal_preflight() { :; }
selfsteal_apply() { :; }
bbr_apply() { :; }
ipv6_apply() { [[ $1 == yes || $1 == no ]]; }
traffic_guard_prepare() { [[ -d $1 ]]; }
traffic_guard_apply() { [[ -d $1 ]]; }
traffic_guard_status() { :; }
security_install_sshd_jail() { :; }
security_panel_policy() { printf 'protected\n'; }
security_ufw_set_boot() { [[ $1 == enabled ]]; }

sysctl() {
    case "$2" in
        net.ipv4.tcp_congestion_control) printf 'bbr\n' ;;
        net.core.default_qdisc) printf 'fq\n' ;;
    esac
}

ufw() {
    printf '%s\n' "$*" >> "$CONFIG_DIR/ufw.log"
    case "$1" in
        status)
            if [[ $UFW_MODE == inactive ]]; then
                printf 'Status: inactive\n'
            else
                printf 'Status: active\n'
                if [[ ${2-} == numbered && $UFW_MODE == managed ]]; then
                    printf '[ 1] 2202/tcp ALLOW IN Anywhere # remna-node-setup:ssh\n'
                fi
            fi
            ;;
        --force)
            if [[ ${2-} == enable ]]; then UFW_MODE=managed; fi
            ;;
    esac
}

run_change() {
    local scope=$1
    shift
    printf '%s\n' "$scope" > "$CONFIG_DIR/scope"
    [[ $SKIP_APPLY == no ]] || return 1
    "$@"
}

if load_host_settings; then exit 1; fi
standalone_bbr
load_host_settings
[[ $ENABLE_BBR == yes && $DISABLE_IPV6 == no && -z $SSH_PORT && -z $NODE_PORT && -z $PANEL_IPS ]]
[[ $(< "$CONFIG_DIR/scope") == 'config bbr' ]]

if SSH_CONNECTION='2001:db8::1 36363 2001:db8::2 22' standalone_ipv6 disable 2>/dev/null; then exit 1; fi
[[ $(< "$CONFIG_DIR/scope") == 'config bbr' ]]
SSH_CONNECTION='192.0.2.1 36363 192.0.2.2 22' standalone_ipv6 disable
load_host_settings
[[ $DISABLE_IPV6 == yes ]]
[[ $(< "$CONFIG_DIR/scope") == 'config ipv6' ]]
standalone_ipv6 enable
load_host_settings
[[ $DISABLE_IPV6 == no ]]

standalone_security
load_host_settings
[[ $SSH_PORT == 2202 && $ADMIN_IPS == 192.0.2.7 && $ENABLE_BBR == yes ]]
[[ $(< "$CONFIG_DIR/scope") == 'config network' ]]
grep -Fqx 'allow in proto tcp to any port 2202 comment remna-node-setup:ssh' "$CONFIG_DIR/ufw.log"
if grep -Eq '(port (80|443) |remna-node-setup:(panel|node|vpn))' "$CONFIG_DIR/ufw.log"; then exit 1; fi

: > "$CONFIG_DIR/ufw.log"
standalone_selfsteal nginx
load_host_settings
[[ $NODE_DOMAIN == node.example.com && $SELFSTEAL_SERVER == nginx && $ENABLE_SELFSTEAL == yes ]]
[[ $(< "$CONFIG_DIR/scope") == 'config selfsteal network' ]]
grep -Fqx 'prepend allow in proto tcp to any port 80 comment remna-node-setup:acme' "$CONFIG_DIR/ufw.log"
if grep -Eq '(default |port (443|2202) |remna-node-setup:(panel|node|vpn|ssh))' "$CONFIG_DIR/ufw.log"; then exit 1; fi

UFW_MODE=foreign
: > "$CONFIG_DIR/ufw.log"
standalone_selfsteal caddy
load_host_settings
[[ $SELFSTEAL_SERVER == caddy && $(< "$CONFIG_DIR/scope") == 'config selfsteal' ]]
if grep -q '^prepend ' "$CONFIG_DIR/ufw.log"; then exit 1; fi

UFW_MODE=inactive
if standalone_traffic_guard; then exit 1; fi
UFW_MODE=managed
standalone_traffic_guard <<< y
load_host_settings
[[ $ENABLE_TRAFFIC_GUARD == yes && $ENABLE_SELFSTEAL == yes && $ENABLE_BBR == yes ]]
[[ $(< "$CONFIG_DIR/scope") == 'config network' ]]

(
    # Older standalone state did not store the node's control port or panel IPs.
    test_external=yes
    _node_external_inspect() { [[ $test_external == yes ]] || return 1; _NODE_EXT_PORT=3003; }
    security_ufw_panel_ips_for_port() { [[ $1 == 3003 ]] && printf '192.0.2.21\n'; }
    unset NODE_PORT PANEL_IPS
    standalone_security
    load_host_settings
    [[ $NODE_PORT == 3003 && $PANEL_IPS == 192.0.2.21 ]]
    grep -Fqx 'prepend allow in proto tcp from 192.0.2.21 to any port 3003 comment remna-node-setup:panel' "$CONFIG_DIR/ufw.log"
    test_external=no
    standalone_bbr
    load_host_settings
    [[ $NODE_PORT == 3003 && $PANEL_IPS == 192.0.2.21 ]]
)
cp -- "$CONFIG_DIR/host.json" "$CONFIG_DIR/before.json"
SKIP_APPLY=yes
if standalone_selfsteal nginx; then exit 1; fi
cmp -s "$CONFIG_DIR/before.json" "$CONFIG_DIR/host.json"

printf '%s\n' 'Standalone-компоненты, настройки и области отката проверены.'
(
    # A kernel can decline BBR while the other wizard stages still succeed.
    sysctl() { return 1; }
    save_config() { [[ $ENABLE_BBR == no ]]; }
    ENABLE_BBR=yes
    apply_bbr
)
"$PROJECT_DIR/tests/vpn-ports.sh"
"$PROJECT_DIR/tests/apt-packages.sh"
"$PROJECT_DIR/tests/traffic-guard-updates.sh"
bash "$PROJECT_DIR/tests/node-image-updates.sh"
bash "$PROJECT_DIR/tests/diagnostics.sh"
bash "$PROJECT_DIR/tests/network-rollback.sh"
bash "$PROJECT_DIR/tests/auto-update.sh"
bash "$PROJECT_DIR/tests/combined-updates.sh"
bash "$PROJECT_DIR/tests/psiphon-smoke.sh"
python3 "$PROJECT_DIR/tests/port-probe.py"
bash "$PROJECT_DIR/tests/ssh-launcher.sh"
python3 "$PROJECT_DIR/tests/panel-launcher.py"
