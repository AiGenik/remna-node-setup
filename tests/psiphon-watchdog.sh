#!/usr/bin/env bash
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
_psiphon_install_paths=("$_psiphon_environment" "$_psiphon_watchdog_dir/watchdog"
    "$_psiphon_watchdog_dir/gemini-check" "$_psiphon_watchdog_dropin" "$_psiphon_watchdog_timer_dropin")
export WATCHDOG_TEST_TRACE="$fixture/trace"
current_path=/usr/local/sbin/vps-psiphon-watchdog
foreign=no
generation=1
touch "$WATCHDOG_TEST_TRACE"

systemctl() {
    case "$*" in
        'show -p ExecStart --value vps-psiphon-watchdog.service')
            if [[ $foreign == no && -s $_psiphon_watchdog_dropin ]]; then
                current_path="$_psiphon_watchdog_dir/watchdog"
            fi
            printf '{ path=%s ; }\n' "$current_path" ;;
        'is-active --quiet vps-psiphon.service') return 0 ;;
        daemon-reload) printf 'reload\n' >> "$WATCHDOG_TEST_TRACE" ;;
        'enable --now vps-psiphon-watchdog.timer')
            [[ -x $_psiphon_watchdog_dir/watchdog && -s $_psiphon_watchdog_dropin &&
                -s $_psiphon_watchdog_timer_dropin ]] || return 1
            touch "$fixture/timer-active"
            printf 'enable timer\n' >> "$WATCHDOG_TEST_TRACE" ;;
        'restart vps-psiphon-watchdog.timer') printf 'restart timer\n' >> "$WATCHDOG_TEST_TRACE" ;;
        'is-active --quiet vps-psiphon-watchdog.timer'|'is-enabled --quiet vps-psiphon-watchdog.timer')
            [[ -e $fixture/timer-active ]] ;;
        *) printf 'Unexpected systemctl arguments %s\n' "$*" >&2; return 1 ;;
    esac
}
_psiphon_docker_ready() { :; }
storage_guard() { [[ $1 == backup || $1 == image && ${disk_full:-no} == no ]]; }
_psiphon_verify_config() { :; }
_psiphon_socks_ready() { :; }
_psiphon_tunnel_connected() { :; }
_psiphon_existing_install() { return 1; }
active() { if [[ $1 == "$_psiphon_timer" && -e $fixture/timer-active ]]; then printf 'yes\n'; else printf 'no\n'; fi; }
enabled() { printf 'no\n'; }
ss() { :; }
psiphon_is_managed() { [[ -s $fixture/psiphon.json ]]; }
psiphon_check_gemini() { :; }
_psiphon_build_watchdog() {
    printf '#!/usr/bin/env bash\n# generation %s\n' "$generation" > "$1/watchdog"
    printf '#!/usr/bin/env bash\n' > "$1/gemini-check"
}
_psiphon_prepare_source() {
    cat > "$1/install.sh" <<'INSTALL'
set -eu
case " $* " in *' --no-watchdog '*) ;; *) exit 1 ;; esac
printf 'install upstream\n' >> "$WATCHDOG_TEST_TRACE"
INSTALL
    printf '1.3.1\t0123456789012345678901234567890123456789\t%s\n' "$PSIPHON_IMAGE"
}

if disk_full=yes _psiphon_install US 1080 configure; then exit 1; fi
[[ ! -s $WATCHDOG_TEST_TRACE && ! -e $fixture/psiphon.json ]]
_psiphon_install US 1080 configure
diff -u <(printf 'install upstream\nreload\nenable timer\n') "$WATCHDOG_TEST_TRACE"
[[ -x $_psiphon_watchdog_dir/watchdog && -x $_psiphon_watchdog_dir/gemini-check ]]
grep -Fxq 'OnActiveSec=60s' "$_psiphon_watchdog_timer_dropin"
grep -Fxq 'OnUnitInactiveSec=60s' "$_psiphon_watchdog_timer_dropin"

# A binary no-op upgrade still provisions the new policy on an existing node.
rm -- "$_psiphon_watchdog_timer_dropin"
: > "$WATCHDOG_TEST_TRACE"
generation=2
_psiphon_install US 1080 update
[[ $(< "$WATCHDOG_TEST_TRACE") == $'reload\nrestart timer' ]]
grep -Fq 'generation 2' "$_psiphon_watchdog_dir/watchdog"
: > "$WATCHDOG_TEST_TRACE"
_psiphon_install US 1080 update
[[ ! -s $WATCHDOG_TEST_TRACE ]]

# A foreign unit override causes restoration of the previous policy.
foreign=yes
generation=3
if _psiphon_install_watchdog 2>/dev/null; then exit 1; fi
grep -Fq 'generation 2' "$_psiphon_watchdog_dir/watchdog"
grep -Fxq "ExecStart=$_psiphon_watchdog_dir/watchdog" "$_psiphon_watchdog_dropin"
grep -Fxq 'OnUnitInactiveSec=60s' "$_psiphon_watchdog_timer_dropin"
printf '%s\n' 'Проверены установка, обновление без переустановки Psiphon и откат watchdog.'

(
    _psiphon_watchdog_state="$fixture/watchdog.state"
    _node_docker() {
        [[ $* == 'container inspect --format {{.State.StartedAt}} vps-psiphon' ]] || return 1
        printf 'start-1\n'
    }
    now=$(date +%s)
    cat > "$_psiphon_watchdog_state" <<STATE
report_version=1
tunnel=start-1
last_attempt=$now
last_success=$((now - 700))
outcome=exhausted
failure_class=gemini-refused
retry_count=2
STATE
    foreign=yes
    psiphon_status_json | jq -e '.application == "unknown" and .retries == null' >/dev/null
    foreign=no
    psiphon_status_json | jq -e '
        .local == "healthy" and .application == "failed" and .timer == "healthy" and
        .status == "failed" and .reason == "retries_exhausted" and .retries == 2
    ' >/dev/null
    if psiphon_status > "$fixture/status" 2>&1; then exit 1; fi
    grep -Fq 'Попытки исчерпаны' "$fixture/status"
    sed -i -e 's/outcome=exhausted/outcome=healthy/' -e 's/retry_count=2/retry_count=0/' \
        -e 's/failure_class=.*/failure_class=none/' -e "s/last_success=.*/last_success=$now/" "$_psiphon_watchdog_state"
    psiphon_status_json | jq -e '.status == "healthy" and .application == "healthy"' >/dev/null
    (
        psiphon_is_managed() { return 1; }
        _psiphon_existing_install() { return 0; }
        _psiphon_env_port() { echo 1080; }
        psiphon_status_json | jq -e '.managed == false and .application == "healthy" and .status == "healthy"' >/dev/null
        foreign=yes
        psiphon_status_json | jq -e '.application == "unknown" and .last_attempt == null' >/dev/null
    )
    rm "$fixture/timer-active"
    psiphon_status_json | jq -e '.timer == "failed" and .status == "degraded" and .local == "healthy"' >/dev/null
)

# shellcheck source=lib/psiphon-profile.sh
source "$PROJECT_DIR/lib/psiphon-profile.sh"
psiphon_outbound() {
    printf '%s\n' '{"tag":"psiphon-out","protocol":"socks","settings":{"address":"127.0.0.1","port":1080}}'
}
profile=$(psiphon_profile all --ru --google-sorry)
jq -e '
    .routing.rules[0].ruleTag == "youtube-direct" and
    any(.routing.rules[]; .ruleTag == "ru-psiphon-tcp-domain") and
    any(.routing.rules[]; .ruleTag == "google-sorry-psiphon-tcp" and .outboundTag == "psiphon-out" and
        .domain == ["full:www.google.com", "full:google.com"]) and
    any(.routing.rules[]; .ruleTag == "google-sorry-block-quic" and .network == "udp" and .port == "443")
' <<< "$profile" >/dev/null
[[ $(psiphon_profile_merge all --ru <<< "$profile") == "$profile" ]]
profile=$(jq '
    .outbounds += [{protocol:"blackhole",tag:"BLOCK"}] |
    (.routing.rules[] | select(.ruleTag == "google-sorry-block-quic") | .outboundTag) = "BLOCK"
' <<< "$profile")
[[ $(psiphon_profile_merge all --ru --google-sorry <<< "$profile") == "$profile" ]]
