#!/usr/bin/env bash
# shellcheck disable=SC2317,SC2329 # The installer calls these fixture functions.
set -euo pipefail

PROJECT_DIR=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"' EXIT
STATE_DIR=$fixture
CONFIG_DIR=$fixture
NODE_DIR=$fixture
NODE_SECRET="$fixture/node.secret"
# shellcheck source=lib/common.sh
source "$PROJECT_DIR/lib/common.sh"
# shellcheck source=lib/transaction.sh
source "$PROJECT_DIR/lib/transaction.sh"
# shellcheck source=lib/psiphon.sh
source "$PROJECT_DIR/lib/psiphon.sh"

_psiphon_environment="$fixture/environment"
_psiphon_watchdog_dir="$fixture/libexec"
_psiphon_watchdog_dropin="$fixture/systemd/55-gemini-failover.conf"
_psiphon_watchdog_timer_dropin="$fixture/systemd-timer/55-gemini-failover.conf"
_psiphon_watchdog_lock="$fixture/watchdog.lock"
_psiphon_watchdog_state="$fixture/watchdog.state"
_psiphon_tun_tool="$fixture/libexec/tun"
_psiphon_config_dir="$fixture/config"
_psiphon_upstream_watchdog="$fixture/upstream/watchdog"
_psiphon_gemini_check="$fixture/upstream/gemini-check"
_psiphon_advance_region="$fixture/upstream/advance-region"
_psiphon_install_paths=("$_psiphon_environment" "$_psiphon_watchdog_dir/watchdog" "$_psiphon_tun_tool"
    "$_psiphon_watchdog_dir/gemini-check" "$_psiphon_watchdog_dropin" "$_psiphon_watchdog_timer_dropin")

# Optionally verify the actual offline release, without executing its installer.
if [[ -n ${1:-} ]]; then
    [[ $(_psiphon_digest "$1") == "$PSIPHON_INSTALLER_SHA256" ]]
    bash -n "$1"
    python3 - "$1" "$fixture/upstream" <<'PY'
from pathlib import Path
import re
import sys
source, out = map(Path, sys.argv[1:])
out.mkdir()
for name in ("watchdog", "gemini-check", "advance-region"):
    pattern = rf'^put "/usr/local/sbin/\$P-{name}" <<\x27([A-Za-z0-9]+)\x27\n(.*?)^\1\n'
    found = re.findall(pattern, source.read_text(), re.M | re.S)
    assert len(found) == 1
    target = out / name
    target.write_text(found[0][1].replace("@P@", "vps-psiphon"))
    target.chmod(0o700)
PY
    _psiphon_native_files
    echo 'Original vps-psiphon 2.1 watchdog, gemini-check and advance-region verified'
else
    _psiphon_native_files() { :; }
fi

# Isolate every write and network operation. Never use a host tunnel during rollback.
mkdir -p "$fixture/project/lib"
cp "$PROJECT_DIR/lib/psiphon-native.bash" "$PROJECT_DIR/lib/psiphon-status.py" "$fixture/project/lib/"
PROJECT_DIR=$fixture/project
printf '#!/bin/sh\nexit 0\n' > "$PROJECT_DIR/lib/psiphon-tun.bash"
export TEST_ENV=$_psiphon_environment TEST_TRACE=$fixture/trace
touch "$TEST_TRACE"
systemctl() {
    case "$*" in
        'show -p DropInPaths --value '*) return 0 ;;
        'show -p Unit --value vps-psiphon-watchdog.timer') echo vps-psiphon-watchdog.service ;;
        'show -p ExecStart --value vps-psiphon.service') echo '{ path=/usr/local/sbin/vps-psiphon-run ; }' ;;
        'show -p ExecStart --value vps-psiphon-watchdog.service')
            if [[ -s $_psiphon_watchdog_dropin ]]; then
                printf '{ path=%s ; }\n' "$_psiphon_watchdog_dir/watchdog"
            else
                printf '{ path=%s ; }\n' "$_psiphon_upstream_watchdog"
            fi ;;
        'show -p LoadState --value '*) echo loaded ;;
        daemon-reload) echo reload >> "$TEST_TRACE" ;;
        'enable --now vps-psiphon-watchdog.timer')
            [[ -x $_psiphon_watchdog_dir/watchdog && ! -e $_psiphon_watchdog_dir/gemini-check &&
                -x $_psiphon_tun_tool && -s $_psiphon_watchdog_dropin && ! -e $_psiphon_watchdog_timer_dropin ]] || return 1
            touch "$fixture/timer-active"
            echo enabled >> "$TEST_TRACE" ;;
        'restart vps-psiphon-watchdog.timer')
            [[ -x $_psiphon_watchdog_dir/watchdog && ! -e $_psiphon_watchdog_dir/gemini-check &&
                -x $_psiphon_tun_tool && -s $_psiphon_watchdog_dropin && ! -e $_psiphon_watchdog_timer_dropin ]] || return 1
            touch "$fixture/timer-active"
            echo restarted >> "$TEST_TRACE" ;;
        'is-active --quiet vps-psiphon-watchdog.timer'|'is-enabled --quiet vps-psiphon-watchdog.timer')
            [[ -e $fixture/timer-active ]] ;;
        'stop vps-psiphon-watchdog.timer') rm -f "$fixture/timer-active" ;;
        'stop '*|'disable '*) : ;;
        *) printf 'Unexpected systemctl arguments %s\n' "$*" >&2; return 1 ;;
    esac
}
active() {
    if [[ $1 == "$_psiphon_timer" && ! -e $fixture/timer-active ]]; then echo no; else echo yes; fi
}
enabled() { active "$1"; }
restore_service() {
    if [[ $1 == "$_psiphon_timer" && $2 == yes ]]; then touch "$fixture/timer-active"; fi
}
_psiphon_docker_ready() { :; }
storage_guard() { [[ $1 == backup || $1 == image && ${disk_full:-no} == no ]]; }
_psiphon_verify_config() { [[ $(_psiphon_env_region) == "${1%%,*}" && $2 == 0 && $3 == "$PSIPHON_IMAGE" ]]; }
_psiphon_socks_ready() { return 1; }
_psiphon_tunnel_connected() { :; }
_psiphon_existing_install() { return 1; }
ss() { echo 'LISTEN 0 4096 127.0.0.1:1080 0.0.0.0:* users:(("other",pid=1,fd=3))'; }
ui_install_checkpoint() { :; }
_node_docker() { return 1; }
curl() { [[ $* == *'--interface 10.9.1.2 '* && ${tun_down:-no} == no ]]; }
psiphon_is_managed() { [[ -s $fixture/psiphon.json ]]; }
_psiphon_download_installer() {
    cat > "$1" <<'INSTALL'
set -eu
[[ $1 == --packet && $2 == --region &&
   $* == *' --impersonate-gemini '* && $* != *--bulk-test-mb* && $* != *--turbo* &&
   $* != *--socks-port* && $* != *--bind-loopback* && $* != *--no-http* && $* != *--tunnel-pool* && $* != *--no-watchdog* ]]
echo install >> "$TEST_TRACE"
pool=''
if [[ $3 == *,* ]]; then pool=${3//,/ }; fi
deny=RU
if [[ ${!#} == 'RU BY' ]]; then deny='RU BY'; fi
printf "MODE=packet\nTUN_DEV=vps-psiphon\nTUN_ADDR=10.9.1.2\nTUN_TABLE=5101\nEGRESS_REGION=%s\nREGION_POOL='%s'\nDENY_REGIONS='%s'\nIMPERSONATE_GEMINI=1\nFAIL_THRESHOLD=2\nBULK_TEST_MB=4\n" \
    "${3%%,*}" "$pool" "$deny" > "$TEST_ENV"
INSTALL
}

if disk_full=yes _psiphon_install NL 0; then exit 1; fi
[[ ! -s $TEST_TRACE && ! -e $fixture/psiphon.json ]]
if tun_down=yes _psiphon_install NL 0 >/dev/null 2>&1; then exit 1; fi
[[ ! -e $_psiphon_environment && ! -e $fixture/psiphon.json && ! -e $fixture/timer-active ]]
: > "$TEST_TRACE"
_psiphon_install "$_psiphon_default_region_pool" 0
diff -u <(printf 'install\nreload\nenabled\n') "$TEST_TRACE"
grep -Fxq 'MODE=packet' "$_psiphon_environment"
grep -Fxq "REGION_POOL='US CA NL DE FR SE GB'" "$_psiphon_environment"
grep -Fxq 'FAIL_THRESHOLD=2' "$_psiphon_environment"
grep -Fxq 'BULK_TEST_MB=4' "$_psiphon_environment"
[[ ! -e $_psiphon_watchdog_timer_dropin ]]
cmp "$PROJECT_DIR/lib/psiphon-native.bash" "$_psiphon_watchdog_dir/watchdog"
cmp "$PROJECT_DIR/lib/psiphon-tun.bash" "$_psiphon_tun_tool"
jq -e '.version=="2.1" and .port==0' "$fixture/psiphon.json" >/dev/null

# An upstream rotation must not cause another installation.
sed -i 's/^EGRESS_REGION=US/EGRESS_REGION=DE/' "$_psiphon_environment"
: > "$TEST_TRACE"
psiphon_update
[[ ! -s $TEST_TRACE ]]
psiphon_status_json | jq -e '.region == "DE" and .mode == "list" and .transport == "tun" and .port == 0 and .local == "healthy" and .timer == "healthy"' >/dev/null
status_out=$(psiphon_status)
[[ $status_out == *'TUN 10.9.1.2'* && $status_out != *'SOCKS5'* ]]
if psiphon_active_port >/dev/null 2>&1; then exit 1; fi
# Foreign changes are protected.
mkdir -p "$_psiphon_watchdog_dir"
echo foreign > "$_psiphon_watchdog_dir/watchdog"
if psiphon_update 2>/dev/null; then exit 1; fi
[[ ! -s $TEST_TRACE ]]
# Present a recognized legacy pair, without storing old implementations.
printf 'legacy probe' > "$_psiphon_watchdog_dir/gemini-check"
_psiphon_digest() {
    local sum
    case $(cat "$1") in
        '1.3.22 watcher') echo ad0cd3e857c0283645300ef38fd10c3ef81465c85b4ab8a66a741c89b9e69691 ;;
        '1.3.23 watcher') echo 94ab5c3f4b126794d83ffc6eb39373541d0d6d3480b463c84d52ebf5c94a09b7 ;;
        'legacy watcher') echo cda44bf42a14262206b99ef6575b2df8f9b614057d1af30cb020fcf80439869f ;;
        'legacy probe') echo 8f40e220375e3ea4084422db55be22f639a8e19575e89f372112b1df96f2ae96 ;;
        'previous TUN launcher') echo 138b6df9bc4798a848106d472b3023f521b9b9dc0aac8331f844b086f253aec4 ;;
        'previous TUN copy') echo d3eb08bef38f2ad220b443c73dcbac222589b79128dfb16a2d701814e76558f7 ;;
        *'1.4.4 tun tool'*) echo 7d529a46197573455f061e365825be7cd7971f485566558ae12b8850b61489a1 ;;
        *'1.4.8 tun tool'*) echo 8276a476684b37ac6d38a6d35bb36c29a59880976c71f3ab2cba59a36fd8debc ;;
        *) sum=$(sha256sum < "$1") && echo "${sum%% *}" ;;
    esac
}
for watcher in 'legacy watcher' '1.3.22 watcher' '1.3.23 watcher'; do
    printf '%s' "$watcher" > "$_psiphon_watchdog_dir/watchdog"
    _psiphon_known_checks
done
printf '{"version":"1.3","port":1081,"region":"DE","commit":"old","image":"old"}\n' > "$fixture/psiphon.json"
printf "EGRESS_REGION=DE\nREGION_POOL='NL DE SE'\nDENY_REGIONS='RU BY'\n" > "$_psiphon_environment"
printf 'custom probe' > "$_psiphon_watchdog_dir/gemini-check"
if psiphon_update 2>/dev/null; then exit 1; fi
[[ ! -s $TEST_TRACE && $(< "$_psiphon_watchdog_dir/gemini-check") == 'custom probe' ]]
printf 'legacy probe' > "$_psiphon_watchdog_dir/gemini-check"
echo previous > "$_psiphon_watchdog_state"
cp "$_psiphon_environment" "$fixture/old-env"
if tun_down=yes psiphon_update >/dev/null 2>&1; then exit 1; fi
cmp "$fixture/old-env" "$_psiphon_environment"
[[ $(< "$_psiphon_watchdog_state") == previous ]]
[[ -e $fixture/timer-active && -s $_psiphon_watchdog_dir/gemini-check ]]
jq -e '.version == "1.3"' "$fixture/psiphon.json" >/dev/null
psiphon_update
grep -Fxq "REGION_POOL='DE FR SE GB US CA NL'" "$_psiphon_environment"
grep -Fxq "DENY_REGIONS='RU BY'" "$_psiphon_environment"
[[ ! -e $_psiphon_watchdog_dir/gemini-check && -e $fixture/timer-active ]]
jq -e '.version=="2.1" and .port==0' "$fixture/psiphon.json" >/dev/null
[[ ! -e $_psiphon_watchdog_state ]]
# Upgrade an earlier 1.9 dual TUN+SOCKS build (with legacy 60s timer drop-in) into standard 2.1 packet mode.
: > "$TEST_TRACE"
printf '{"version":"1.9","port":1080,"region":"DE","commit":"135945ce4cbd45a4e5769082f9cc11fb9d9a25ff","image":"%s"}\n' "$PSIPHON_IMAGE" > "$fixture/psiphon.json"
printf "EGRESS_REGION=DE\nREGION_POOL='NL DE CA'\nDENY_REGIONS='RU BY'\nTUN_DEV=vps-psiphon\nSOCKS_PORT=1080\nIMPERSONATE_GEMINI=1\nFAIL_THRESHOLD=1\nBULK_TEST_MB=0\n" > "$_psiphon_environment"
mkdir -p "${_psiphon_watchdog_timer_dropin%/*}"
printf '%s\n' '[Timer]' 'OnBootSec=' 'OnUnitActiveSec=' 'OnActiveSec=60s' \
    'OnUnitInactiveSec=60s' 'AccuracySec=5s' > "$_psiphon_watchdog_timer_dropin"
printf '#!/bin/sh\n# 1.4.8 tun tool\nexit 0\n' > "$_psiphon_tun_tool"
chmod 755 "$_psiphon_tun_tool"
psiphon_update
diff -u <(printf 'reload\ninstall\nenabled\n') "$TEST_TRACE"
grep -Fxq 'MODE=packet' "$_psiphon_environment"
grep -Fxq 'FAIL_THRESHOLD=2' "$_psiphon_environment"
grep -Fxq 'BULK_TEST_MB=4' "$_psiphon_environment"
[[ ! -e $_psiphon_watchdog_timer_dropin ]]
jq -e '.version=="2.1" and .port==0' "$fixture/psiphon.json" >/dev/null
# Upgrade a 1.5.x/1.6.0 turbo/60s 2.1 packet build into standard 5min / 4MB / FAIL_THRESHOLD=2 mode.
: > "$TEST_TRACE"
printf "MODE=packet\nTUN_DEV=vps-psiphon\nTUN_ADDR=10.9.1.2\nTUN_TABLE=5101\nEGRESS_REGION=DE\nREGION_POOL='DE CA NL'\nDENY_REGIONS='RU BY'\nIMPERSONATE_GEMINI=1\nFAIL_THRESHOLD=1\nBULK_TEST_MB=0\n" > "$_psiphon_environment"
mkdir -p "${_psiphon_watchdog_timer_dropin%/*}"
printf '%s\n' '[Timer]' 'OnBootSec=' 'OnUnitActiveSec=' 'OnActiveSec=60s' \
    'OnUnitInactiveSec=60s' 'AccuracySec=5s' > "$_psiphon_watchdog_timer_dropin"
psiphon_update
diff -u <(printf 'reload\ninstall\nenabled\n') "$TEST_TRACE"
grep -Fxq 'FAIL_THRESHOLD=2' "$_psiphon_environment"
grep -Fxq 'BULK_TEST_MB=4' "$_psiphon_environment"
[[ ! -e $_psiphon_watchdog_timer_dropin ]]
# Protect a foreign custom timer drop-in from overwrite/removal.
mkdir -p "${_psiphon_watchdog_timer_dropin%/*}"
printf '[Timer]\nOnUnitInactiveSec=15m\n' > "$_psiphon_watchdog_timer_dropin"
if psiphon_update 2>/dev/null; then exit 1; fi
rm -f "$_psiphon_watchdog_timer_dropin"
# Refresh a 2.1 packet build (including older tun tool / missing dropin) in place.
: > "$TEST_TRACE"
rm -f "$_psiphon_watchdog_dropin"
mkdir -p "$_psiphon_watchdog_dir"
printf '#!/bin/sh\n# 1.4.4 tun tool\nexit 0\n' > "$_psiphon_tun_tool"
chmod 755 "$_psiphon_tun_tool"
printf 'previous TUN launcher' > "$_psiphon_watchdog_dir/watchdog"
printf 'previous TUN copy' > "$_psiphon_watchdog_dir/gemini-check"
psiphon_update
diff -u <(printf 'reload\nrestarted\n') "$TEST_TRACE"
[[ ! -e $_psiphon_watchdog_dir/gemini-check ]]
cmp "$PROJECT_DIR/lib/psiphon-native.bash" "$_psiphon_watchdog_dir/watchdog"
cmp "$PROJECT_DIR/lib/psiphon-tun.bash" "$_psiphon_tun_tool"
printf '#!/bin/sh\necho custom\n' > "$_psiphon_tun_tool"
chmod 755 "$_psiphon_tun_tool"
if psiphon_update >/dev/null 2>&1; then exit 1; fi
echo 'Packet TUN 2.1 installation, 1.3/1.5/1.9 migration, standard 5min timer, idempotency and rollback OK'
