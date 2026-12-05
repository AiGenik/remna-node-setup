#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=lib/common.sh
source "$PROJECT_DIR/lib/common.sh"
# shellcheck source=lib/security.sh
source "$PROJECT_DIR/lib/security.sh"
# shellcheck source=lib/manager.sh
source "$PROJECT_DIR/lib/manager.sh"
# shellcheck source=lib/selfsteal.sh
source "$PROJECT_DIR/lib/selfsteal.sh"
# shellcheck source=lib/selfsteal-nginx.sh
source "$PROJECT_DIR/lib/selfsteal-nginx.sh"
# shellcheck source=lib/traffic-guard.sh
source "$PROJECT_DIR/lib/traffic-guard.sh"

fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"' EXIT
STATE_DIR="$fixture/state"
BACKUP_DIR="$fixture/backups"
export UFW_CONF_FILE="$fixture/ufw.conf"
mkdir -p -- "$STATE_DIR/traffic-guard" "$BACKUP_DIR"
printf '0.0.5\n' > "$STATE_DIR/traffic-guard/version"

SELFSTEAL_SERVER=nginx
NODE_DOMAIN=node.example.com
NODE_PORT=
VPN_PORTS=
ENABLE_SECURITY=no
ENABLE_BBR=no
ENABLE_TRAFFIC_GUARD=no
ENABLE_SELFSTEAL=yes
owned=no timer=no guard=no dns=yes

_selfsteal_caddy_owned_config() { return 1; }
_selfsteal_nginx_owned_config() { [[ $owned == yes ]]; }
selfsteal_verify() { return 0; }
systemctl() { [[ $timer == yes ]]; }
traffic_guard_firewall_active() { [[ $guard == yes ]]; }
load_config() { return 0; }
_selfsteal_validate_domain() { [[ $1 == report && $dns == yes ]]; }
bbr_status() { :; }
ipv6_status() { :; }
security_os_updates_status() { :; }
psiphon_is_managed() { return 1; }

if selfsteal_status >/dev/null 2>&1; then exit 1; fi
owned=yes
if selfsteal_status >/dev/null 2>&1; then exit 1; fi
timer=yes
if traffic_guard_status required >/dev/null 2>&1; then exit 1; fi
guard=yes
traffic_guard_status required >/dev/null

doctor >/dev/null
dns=no
if doctor >/dev/null; then exit 1; fi
[[ $(backup_scope) == 'config selfsteal' ]]
ENABLE_TRAFFIC_GUARD=yes
[[ $(backup_scope) == 'config network selfsteal' ]]

# shellcheck source=lib/updates.sh
source "$PROJECT_DIR/lib/updates.sh"
ui_section() { printf '%s\n' "$1"; }
NODE_DIR="$fixture/node"
mkdir -p -- "$NODE_DIR" "$STATE_DIR/nginx-certbot/config/renewal"
_updates_github_tag() { printf 'v9.9.9\n'; }
_node_latest_tag() { printf 'v3.9.0\n'; }
apt_installed_version() { return 1; }
timedatectl() { printf 'yes\n'; }
_node_owned_config() { return 1; }
[[ $(_updates_print_row мастер 1.3.12 v1.3.11) == *'установлена новее' ]]
[[ $(_updates_print_row мастер 1.3.9 v1.3.11) == *'↑ есть обновление' ]]
versions_out=$(show_versions)
grep -Fq 'remna-node-setup' <<< "$versions_out"
grep -Fq 'Remnawave Node / Xray' <<< "$versions_out"

dns=yes
fail2ban-client() {
    case "$*" in
        'status sshd') return 0 ;;
        -d)
            printf "['set', 'sshd', 'addaction', 'iptables-multiport']\n"
            printf "['set', 'sshd', 'action', 'iptables-multiport', 'blocktype', 'DROP']\n"
            ;;
        'get sshd banaction')
            printf 'Invalid command (no get action or not yet implemented)\n'
            ;;
        *) return 1 ;;
    esac
}
certbot() { return 0; }
gemini_port=1081
gemini_result=0
psiphon_active_port() { [[ -n $gemini_port ]] && printf '%s\n' "$gemini_port"; }
psiphon_check_gemini() {
    [[ $1 == "$gemini_port" ]] || return 1
    printf '%s\n' "$1" >> "$fixture/gemini-calls"
    return "$gemini_result"
}
curl() {
    case "$*" in
        *api.ipify.org*) printf '198.51.100.77\n' ;;
        *) printf '200\n' ;;
    esac
}
audit_out=$(audit_live)
grep -Fq 'iptables-multiport[blocktype=DROP]' <<< "$audit_out"
if grep -Fq 'Invalid command' <<< "$audit_out"; then exit 1; fi
grep -Fq 'Certbot dry-run' <<< "$audit_out"
grep -Fq '198.51.100.77' <<< "$audit_out"
[[ $(< "$fixture/gemini-calls") == 1081 ]]
grep -Fq 'YouTube прямой выход' <<< "$audit_out"

# An HTTP 200 from curl cannot turn a failed message probe into a successful audit.
gemini_result=2
if audit_live >/dev/null 2>&1; then exit 1; fi
[[ $(wc -l < "$fixture/gemini-calls") -eq 2 ]]

gemini_port=''
audit_out=$(audit_live)
grep -Fq 'Проверка Gemini пропущена' <<< "$audit_out"
[[ $(wc -l < "$fixture/gemini-calls") -eq 2 ]]

printf '%s\n' 'Проверены диагностика DNS, Certbot, TrafficGuard, аудит, версии и состав снимка.'
