#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=lib/common.sh
source "$PROJECT_DIR/lib/common.sh"
# shellcheck source=lib/security.sh
source "$PROJECT_DIR/lib/security.sh"
# shellcheck source=lib/manager.sh
source "$PROJECT_DIR/lib/manager.sh"
doctor_summary() { :; }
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
    printf '%s\n' "$gemini_port" >> "$fixture/gemini-calls"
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

# Packet-mode TUN (Psiphon 2.1, no SOCKS port) checks IP via --interface 10.9.1.2.
(
    _psiphon_transport() { echo tun; }
    _psiphon_tun_check() { return 0; }
    gemini_result=0
    curl() {
        case "$*" in
            *'--interface 10.9.1.2'*api.ipify.org*) printf '203.0.113.55\n' ;;
            *youtube.com*) printf '200\n' ;;
            *) return 1 ;;
        esac
    }
    audit_out=$(audit_live)
    grep -Fq 'IP выхода Psiphon · 203.0.113.55.' <<< "$audit_out"
    [[ $(wc -l < "$fixture/gemini-calls") -eq 3 ]]
)

printf '%s\n' 'Проверены диагностика DNS, Certbot, TrafficGuard, аудит, версии и состав снимка.'

# JSON must be read-only even when the daemon is stopped. An unhealthy unit must
# override "active" from the UFW CLI. Raw configuration must never be serialized.
(
    # shellcheck source=lib/diagnostics.sh
    source "$PROJECT_DIR/lib/diagnostics.sh"
    CONFIG_DIR=$fixture/config
    mkdir "$CONFIG_DIR"
    touch "$CONFIG_DIR/node.json"
    NODE_PORT=2222
    load_config() { NODE_PORT=2222; ENABLE_SECURITY=yes; }
    security_detect_vpn_ports() { :; }
    psiphon_status_json() { echo null; }
    security_firewall_report() {
        [[ $1 == --json ]] || exit 2
        echo '{"status":"failed","service":{"ActiveState":"failed","Result":"exit-code"}}'
        return 1
    }
    _selfsteal_external_detect() { return 1; }
    systemctl() {
        [[ $* == 'show docker.service -p ActiveState --value' ]] || return 1
        echo inactive
    }
    mkdir "$fixture/bin"
    cat > "$fixture/bin/forbidden" <<'STUB'
#!/usr/bin/env bash
echo "$0" >> "$FORBIDDEN"
exit 1
STUB
    chmod +x "$fixture/bin/forbidden"
    for tool in curl wget docker certbot systemctl; do ln -s forbidden "$fixture/bin/$tool"; done
    export PATH="$fixture/bin:$PATH" FORBIDDEN="$fixture/external"
    if doctor_json > "$fixture/health.json"; then exit 1; fi
    jq -e '.status == "failed" and .checks.firewall.service.Result == "exit-code"
        and .checks.docker.status == "failed" and .checks.xray.status == "unknown"' "$fixture/health.json" >/dev/null
    [[ ! -e $FORBIDDEN ]]
)

PYTHONPATH="$PROJECT_DIR/lib" python3 -B - <<'PY'
import json
from types import SimpleNamespace
from unittest.mock import patch
import diagnostics as d
import storage

def fs(free, inodes=100):
    return SimpleNamespace(f_blocks=10000, f_frsize=storage.MIB,
                           f_bfree=free, f_bavail=free, f_files=100, f_favail=inodes)

for free, inodes, status in ((5000,100,"healthy"),(2047,100,"degraded"),(1023,100,"failed"),
                             (5000,20,"degraded"),(5000,10,"failed")):
    with patch.object(storage.os, "statvfs", return_value=fs(free,inodes)):
        assert storage.inspect("/", storage.DEFAULTS)["status"] == status
with patch.object(storage.os, "statvfs", return_value=fs(1300)):
    assert storage.inspect("/", storage.DEFAULTS, 512 * storage.MIB)["status"] == "failed"
assert d.overall({"local_route":d.check("healthy"), "psiphon":d.check("failed")}) == "degraded"
assert d.logging_status({"Type":"json-file", "Config":{}})["status"] == "degraded"

profile = {"inbounds":[{"settings":{"secret":"not-for-output"},
                        "streamSettings":{"sockopt":{"tcpKeepAliveCount":2}}}]}
def fake(*cmd):
    if "inspect" in cmd:
        return json.dumps({"state":"running","log":{"Type":"local"}})
    if "top" in cmd:
        return "PID COMMAND\n10 rw-node\n11 rw-core"
    if cmd[-1] == "--dump-config-raw":
        return json.dumps(profile)
    if cmd[-1] == "version":
        return "Xray 26.11.9"
    if cmd[0] == "ss":
        if cmd[2] == "-lntup":
            return 'tcp LISTEN 0 128 *:443 *:* users:(("rw-core",pid=99,fd=5))'
        return 'LISTEN 0 128 *:2222 *:* users:(("rw-node",pid=10,fd=4))'
    raise AssertionError(cmd)
checks = {}
with patch.object(d, "run", fake):
    d.node_checks(checks, "active", "2222", ["443/tcp"], "443/tcp", False, False)
assert checks["management"]["status"] == "healthy"
assert checks["inbounds"]["missing"] == ["443/tcp"]
assert checks["xray"]["unsupported_sockopt"] == ["tcpKeepAliveCount"]
assert "not-for-output" not in json.dumps(checks)
print("Проверены локальный JSON, принадлежность сокетов, фильтрация профиля, место и inode.")
PY

# A panel flag, an unchanged boot ID or a single unavailable bridge must stop the rollout.
python3 -B - "$PROJECT_DIR/scripts/check-node.py" "$fixture" <<'PY'
import importlib.util
import json
from pathlib import Path
import sys
from unittest.mock import patch
from uuid import uuid4

spec = importlib.util.spec_from_file_location("controller", sys.argv[1])
controller = importlib.util.module_from_spec(spec)
spec.loader.exec_module(controller)
uid, boot = uuid4(), uuid4()
token = Path(sys.argv[2]) / "read-token"
token.write_text("test-controller-only")
token.chmod(0o600)
args = ["check-node.py", "node1", "--panel", "panel.example.org", "--uuid", str(uid),
        "--token-file", str(token), "--bridge", "main", "--bridge", "reserve",
        "--address", "node1.example.org", "--previous-boot", str(uuid4())]
row = dict(uuid=str(uid), isConnecting=False, isDisabled=False, isConnected=True)
with patch.object(controller.http.client, "HTTPSConnection") as https, patch.object(controller, "ssh") as ssh, \
        patch("sys.argv",args), patch("builtins.print") as output:
    response = https.return_value.getresponse.return_value
    response.status = 200
    response.read.side_effect = lambda _: json.dumps({"response":row}).encode()
    ssh.return_value.stdout = json.dumps(dict(schema=1, status="healthy", boot_id=str(boot),
                                              reboot=dict(required=False)))
    ssh.return_value.returncode = 0
    assert controller.main() == 0
    assert token.read_text() not in str(ssh.call_args_list) + str(output.call_args_list)
    row["isConnecting"] = True
    assert controller.main() == 1
    row["isConnecting"] = False
    args[-1] = str(boot)
    assert controller.main() == 1
    args[-1] = str(uuid4())
    ssh.side_effect = [ssh.return_value, type("Failure", (), {"returncode":10}), ssh.return_value]
    assert controller.main() == 1
    assert json.loads(output.call_args.args[0])["bridge_tcp"] == {"main":"failed","reserve":"healthy"}
PY
