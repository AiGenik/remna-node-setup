#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=lib/common.sh
source "$PROJECT_DIR/lib/common.sh"
# shellcheck source=lib/psiphon.sh
source "$PROJECT_DIR/lib/psiphon.sh"
fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"' EXIT
STATE_DIR=$fixture
_psiphon_environment=$fixture/environment
_psiphon_watchdog_lock=$fixture/lock
_psiphon_gemini_check=$fixture/gemini-check

[[ $(_psiphon_region auto) == "" && $(_psiphon_region de) == DE && $(_psiphon_region 'ca, nl, de') == 'CA,NL,DE' ]]
if _psiphon_region 'DE; echo x' 2>/dev/null || _psiphon_region NL,NL 2>/dev/null; then exit 1; fi
[[ $PSIPHON_UPSTREAM_VERSION == 2.1 && $PSIPHON_IMAGE == *@sha256:3cf186a38868eb89d23c6c53357565df935dd91a50dec1117e44fab29262aedc ]]
_node_docker() { printf '%s\n' "$test_bindings"; }
test_bindings='{"1080/tcp":[{"HostIp":"127.0.0.1","HostPort":"1080"}]}'
_psiphon_port_bindings_ok 1080
test_bindings='{"1080/tcp":[{"HostIp":"0.0.0.0","HostPort":"1080"}]}'
if _psiphon_port_bindings_ok 1080; then exit 1; fi
test_bindings='{"1080/tcp":[{"HostIp":"127.0.0.1","HostPort":"1080"}],"8080/tcp":[{"HostIp":"127.0.0.1","HostPort":"8080"}]}'
if _psiphon_port_bindings_ok 1080; then exit 1; fi
(
    printf 'TUN_DEV=vps-psiphon\n' > "$_psiphon_environment"
    _psiphon_tun_tool=/bin/false
    _node_docker() {
        case "$*" in
            *'NetworkMode'*) printf 'host\n' ;;
            *'top vps-psiphon'*) printf 'PID\n4242\n' ;;
            *'State.Pid'*) printf '4242\n' ;;
        esac
    }
    ss() {
        printf 'LISTEN 0 4096 %s 0.0.0.0:* users:(("psiphon",pid=%s,fd=7))\n' "$test_addr" "$test_pid"
    }
    test_addr='127.0.0.1:1080' test_pid=4242
    _psiphon_port_owner_ok 1080
    if _psiphon_port_bindings_ok 1080; then exit 1; fi
    test_addr='[::1]:1080' test_pid=4242
    _psiphon_port_owner_ok 1080
    test_addr='0.0.0.0:1080' test_pid=4242
    if _psiphon_port_owner_ok 1080; then exit 1; fi
    test_addr='127.0.0.1:1080' test_pid=9999
    if _psiphon_port_owner_ok 1080; then exit 1; fi
    # Packet mode (2.1) must have ZERO listening TCP sockets owned by vps-psiphon.
    printf 'MODE=packet\nTUN_DEV=vps-psiphon\nTUN_ADDR=10.9.1.2\nTUN_TABLE=5101\n' > "$_psiphon_environment"
    _psiphon_tun_tool=/bin/true
    test_addr='127.0.0.1:1080' test_pid=9999
    _psiphon_port_bindings_ok 0
    test_addr='127.0.0.1:1080' test_pid=4242
    if _psiphon_port_bindings_ok 0; then exit 1; fi
    _psiphon_tun_tool=/bin/false
    test_addr='127.0.0.1:1080' test_pid=9999
    if _psiphon_port_bindings_ok 0; then exit 1; fi
    rm -f "$_psiphon_environment"
)

psiphon_is_managed() { [[ $managed == yes ]]; }
_psiphon_existing_install() { [[ $external == yes ]]; }
_psiphon_prepare_tun() { [[ $tun == yes ]]; }
ss() {
    if [[ ${busy:-} == all || $3 == "sport = :${busy:-}" ]]; then echo LISTEN; fi
}
wizard_input() { "$3" "$2"; }
managed=no external=no tun=yes
psiphon_select_settings
[[ $PSIPHON_REGION == NL,DE,CA,FR,US,SE,GB && $PSIPHON_PORT == 0 ]]
busy=1080 psiphon_select_settings
[[ $PSIPHON_PORT == 0 ]]
busy=all psiphon_select_settings
[[ $PSIPHON_PORT == 0 ]]
if tun=no psiphon_select_settings; then exit 1; fi
printf "SOCKS_PORT=1081\nEGRESS_REGION=DE\n" > "$_psiphon_environment"
_psiphon_external_endpoint() { [[ $1 == 1081 ]]; }
external=yes
psiphon_select_settings
[[ $PSIPHON_REGION == DE && $PSIPHON_PORT == 1081 ]]
psiphon_apply_settings DE 1081
if psiphon_apply_settings DE 1080 2>/dev/null; then exit 1; fi
printf "MODE=packet\nTUN_DEV=vps-psiphon\nEGRESS_REGION=NL\n" > "$_psiphon_environment"
_psiphon_external_endpoint() { [[ $1 == 0 ]]; }
psiphon_select_settings
[[ $PSIPHON_REGION == NL && $PSIPHON_PORT == 0 ]]
psiphon_apply_settings NL 0
printf "SOCKS_PORT=1081\nEGRESS_REGION=DE\n" > "$_psiphon_environment"

active() { printf '%s\n' "$running"; }
enabled() { printf '%s\n' "$running"; }
_psiphon_install() { printf '%s %s\n' "$1" "$2" > "$fixture/install"; }
running=yes
psiphon_update
[[ ! -e $fixture/install ]]
managed=yes running=no
psiphon_update
[[ ! -e $fixture/install ]]
printf '{"region":"DE","port":1081}\n' > "$fixture/psiphon.json"
psiphon_select_settings
[[ $PSIPHON_PORT == 0 ]]
running=yes
psiphon_update
[[ $(< "$fixture/install") == 'DE,CA,FR,US,SE,GB,NL 0' ]]
echo 'NL,DE,CA' > "$fixture/psiphon-regions"
psiphon_update
[[ $(< "$fixture/install") == 'DE,CA,NL 0' ]]

# A manual check forwards the upstream output and exit code exactly once.
printf "REMNA_TUN=1\nREGION_POOL='NL DE'\n" >> "$_psiphon_environment"
_psiphon_tun_tool=/bin/true
_psiphon_native_files() { :; }
export TRACE=$fixture/trace
cat > "$_psiphon_gemini_check" <<'PROBE'
#!/bin/sh
[ "$#" -eq 0 ] || exit 99
echo called >> "$TRACE"
echo "native $VERDICT"
exit "$VERDICT"
PROBE
chmod +x "$_psiphon_gemini_check"
export VERDICT
for VERDICT in 0 1 2 3 4 5; do
    rc=0
    out=$(psiphon_check_gemini) || rc=$?
    [[ $rc == "$VERDICT" && $out == "native $VERDICT" ]]
done
exec 8>"$_psiphon_watchdog_lock"
flock 8
if psiphon_check_gemini 2>/dev/null; then exit 1; fi
exec 8>&-
if _psiphon_tun_tool=/bin/false psiphon_check_gemini 2>/dev/null; then exit 1; fi
[[ $(wc -l < "$TRACE") == 6 ]]

# The status command reads the native log, never a previous tunnel's answer.
log=$fixture/native.log
now=$(date -Is)
printf '%s gemini: ok\n%s gemini: inconclusive (anonymous message sent to /sorry)\n' "$now" "$now" > "$log"
report() { python3 "$PROJECT_DIR/lib/psiphon-status.py" "$log" "$now"; }
report | jq -e '.verdict == "inconclusive" and .stale == false' >/dev/null
echo "$now rotated: test" >> "$log"
[[ $(report) == '{}' ]]
echo "$now gemini: ok" >> "$log"
report | jq -e '.verdict == "native_reply"' >/dev/null
printf 'EGRESS_REGION=bad\n' > "$_psiphon_environment"
if _psiphon_env_region 2>/dev/null; then exit 1; fi
echo 'Psiphon 2.1 defaults, packet mode, compatibility, manual check and status OK'
