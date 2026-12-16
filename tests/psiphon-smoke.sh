#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=lib/common.sh
source "$PROJECT_DIR/lib/common.sh"
# shellcheck source=lib/psiphon.sh
source "$PROJECT_DIR/lib/psiphon.sh"

fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"' EXIT
STATE_DIR=$fixture
_psiphon_environment="$fixture/vps-psiphon"
storage_guard() { [[ $1 == image || $1 == backup ]]; }

[[ $(_psiphon_region auto) == "" && $(_psiphon_region de) == DE && $(_psiphon_region 'ca, nl, de') == 'CA,NL,DE' ]]
if _psiphon_region 'DE; echo x' 2>/dev/null; then exit 1; fi
psiphon_outbound 1080 | jq -e '
    .tag == "psiphon-out" and .protocol == "socks" and
    .settings == {address:"127.0.0.1",port:1080}' >/dev/null

(
    _psiphon_gemini_check="$fixture/gemini-check"
    printf 'SOCKS_PORT=1081\nEGRESS_REGION=NL\n' > "$_psiphon_environment"
    psiphon_active_port() { echo 1081; }
    _psiphon_socks_ready() { [[ $1 == 1081 ]]; }
    systemctl() { return 1; }
    cat > "$_psiphon_gemini_check" <<'PROBE'
#!/bin/sh
[ -z "$NO_PROXY$no_proxy" ] || exit 7
if [ -n "${TEST_CHANGED_ENV:-}" ]; then printf '%s\n' "$TEST_CHANGED_ENV" > "$TEST_PROBE_ENV"; fi
printf '%s\n' "$TEST_GEMINI_OUTPUT"
exit "$TEST_GEMINI_STATUS"
PROBE
    chmod +x "$_psiphon_gemini_check"
    export NO_PROXY='*' no_proxy='*' TEST_GEMINI_OUTPUT TEST_GEMINI_STATUS
    check_result() {
        local expected=$1 result=0
        TEST_GEMINI_STATUS=$2 TEST_GEMINI_OUTPUT=$3
        rm -f "$STATE_DIR/gemini-check.lock"
        psiphon_check_gemini '' check "${4-}" >/dev/null 2>&1 || result=$?
        [[ $result == "$expected" ]]
    }
    history=$STATE_DIR/gemini-history.json
    [[ $(_psiphon_gemini_history NL 1081) == *'Сохранённых проверок Gemini пока нет'* ]]
    check_result 0 0 'ok — Gemini replies, and places this exit in Amsterdam'
    jq -e '.last_success == .last_check and
        (.last_check | .region == "NL" and .port == 1081 and .verdict == "reply" and
            (.at | fromdateiso8601 > 0) and (keys == ["at", "port", "region", "verdict"]))' "$history" >/dev/null
    [[ $(stat -c '%a' "$history") == 600 ]]
    first_check=$(<"$history")
    if psiphon_check_gemini >"$fixture/repeat" 2>&1; then exit 1; fi
    grep -Fq 'Новый запрос не отправлен' "$fixture/repeat"
    (
        exec 8>>"$STATE_DIR/gemini-check.lock"
        flock -n 8
        if psiphon_check_gemini 1081 configure >"$fixture/repeat" 2>&1; then exit 1; fi
        grep -Fq 'Проверка Gemini уже выполняется' "$fixture/repeat"
    )
    [[ $(<"$history") == "$first_check" ]]
    check_result 4 0 'HTTP 200'
    check_result 4 0 ''
    check_result 3 3 'CAPTCHA'
    jq -e '.last_check.verdict == "captcha"' "$history" >/dev/null
    check_result 3 2 'inconclusive (StreamGenerate sent to /sorry)'
    jq -e '.last_check.verdict == "request_challenge"' "$history" >/dev/null
    check_result 3 2 'inconclusive (page sent to /sorry without browser fingerprint)'
    jq -e '.last_check.verdict == "page_challenge"' "$history" >/dev/null
    check_result 4 2 'helper mentions /sorry or CAPTCHA in unrelated output'
    check_result 4 2 'helper mentions /sorry or CAPTCHA in unrelated output' setup-result
    check_result 21 2 'inconclusive (StreamGenerate answered 403)' setup-result
    check_result 21 2 'inconclusive (page answered 403, without the session fields)' setup-result
    check_result 22 2 'inconclusive (page answered 502, without the session fields)' setup-result
    check_result 22 2 'inconclusive (an answer without a place, error 123)' setup-result
    check_result 23 3 'CAPTCHA' setup-result
    check_result 23 2 'inconclusive (StreamGenerate sent to /sorry)' setup-result
    check_result 23 2 'inconclusive (page sent to /sorry without browser fingerprint)' setup-result
    check_result 3 2 'inconclusive (StreamGenerate answered 429)'
    jq -e '.last_check.verdict == "rate_limited"' "$history" >/dev/null
    check_result 23 2 'inconclusive (page answered 429, without the session fields)' setup-result
    if psiphon_check_gemini 1081 configure >"$fixture/repeat" 2>&1; then exit 1; fi
    grep -Fq 'Пауза между проверками' "$fixture/repeat"
    # 1.3.14 left this deadline even when the operator explicitly selected a new region.
    before=$(cat "$STATE_DIR/gemini-check.lock")
    TEST_GEMINI_STATUS=0 TEST_GEMINI_OUTPUT='ok — Gemini replies, and places this exit in Amsterdam'
    UI_INTERACTIVE=yes psiphon_check_gemini >"$fixture/repeat" 2>&1
    grep -Fq 'Gemini ответил на тестовое сообщение' "$fixture/repeat"
    UI_INTERACTIVE=yes psiphon_check_gemini 1081 configure >/dev/null
    [[ $(cat "$STATE_DIR/gemini-check.lock") == "$before" ]]
    if psiphon_check_gemini >"$fixture/repeat" 2>&1; then exit 1; fi
    grep -Fq 'Пауза между проверками' "$fixture/repeat"
    printf 'SOCKS_PORT=1081\nEGRESS_REGION=DE\n' > "$_psiphon_environment"
    check_result 1 1 'REFUSED — Gemini declines this exit'
    jq '.last_success.private = "discard this"' "$history" > "$fixture/extra-field"
    mv "$fixture/extra-field" "$history"
    check_result 21 1 'REFUSED — Gemini declines this exit' setup-result
    jq -e '.last_success | keys == ["at", "port", "region", "verdict"]' "$history" >/dev/null
    jq -e '.last_check.region == "DE" and .last_check.verdict == "refused" and .last_success.region == "NL"' "$history" >/dev/null
    _psiphon_gemini_history NL 1081 > "$fixture/history-screen"
    grep -F 'DE, 127.0.0.1:1081 (другой регион или порт)' "$fixture/history-screen" | grep -q 'Gemini отклонил сообщение'
    grep -F 'Последний успешный тест Gemini' "$fixture/history-screen" | grep -q 'NL, 127.0.0.1:1081'
    printf '{bad JSON' > "$history"
    check_result 1 1 'REFUSED — Gemini declines this exit'
    jq -e '.last_check.verdict == "refused" and .last_success == null' "$history" >/dev/null
    printf '{bad JSON' > "$history"
    printf 'SOCKS_PORT=1081\nEGRESS_REGION=CA\n' > "$_psiphon_environment"
    check_result 0 0 'ok — Gemini replies, and places this exit in Toronto'
    jq -e '.last_check == .last_success and .last_success.region == "CA"' "$history" >/dev/null
    if grep -qE 'Amsterdam|Toronto|127\.0\.0\.1' "$history"; then exit 1; fi
    export TEST_PROBE_ENV=$_psiphon_environment
    for changed in $'SOCKS_PORT=1081\nEGRESS_REGION=DE' $'SOCKS_PORT=1080\nEGRESS_REGION=CA'; do
        snapshot=$(<"$history")
        TEST_CHANGED_ENV="$changed" check_result 4 3 'CAPTCHA' setup-result
        [[ $(<"$history") == "$snapshot" && $(<"$STATE_DIR/gemini-check.lock") == *' google' ]]
        printf 'SOCKS_PORT=1081\nEGRESS_REGION=CA\n' > "$_psiphon_environment"
    done
    check_result 22 2 'inconclusive (no reply)' setup-result
    check_result 2 2 'inconclusive (no reply)'
    check_result 2 124 ''
    check_result 4 2 'inconclusive (page answered 200, without the session fields)'
    snapshot=$(<"$history")
    systemctl() { return 0; }
    check_result 4 0 'ok — Gemini replies, and places this exit in Amsterdam'
    [[ $(<"$history") == "$snapshot" ]]
    systemctl() { return 1; }
    _psiphon_socks_ready() { return 1; }
    check_result 22 0 'ok — Gemini replies, and places this exit in Amsterdam' setup-result
    [[ $(<"$history") == "$snapshot" ]]
    (
        mkdir -p "$fixture/history-failure/gemini-history.json"
        _psiphon_socks_ready() { return 0; }
        STATE_DIR=$fixture/history-failure psiphon_check_gemini > "$fixture/write-error" 2>&1
        grep -Fq 'Не удалось сохранить историю' "$fixture/write-error"
        grep -Fq 'Gemini ответил на тестовое сообщение' "$fixture/write-error"
    )
    rm "$_psiphon_gemini_check"
    check_result 4 0 ''
)

# Ctrl-C reaches the wizard's process group while GNU timeout owns a separate group.
(
    cat > "$fixture/slow-probe" <<'PROBE'
#!/bin/sh
touch "$STATE_DIR/probe-running"
sleep 15
PROBE
    chmod +x "$fixture/slow-probe"
    export STATE_DIR PROJECT_DIR
    setsid env --default-signal=INT bash -s >"$fixture/interrupt.log" 2>&1 <<'WIZARD' &
source "$PROJECT_DIR/lib/common.sh"
source "$PROJECT_DIR/lib/psiphon.sh"
_psiphon_environment="$STATE_DIR/vps-psiphon"
_psiphon_gemini_check="$STATE_DIR/slow-probe"
_psiphon_socks_ready() { return 0; }
exec 9>"$STATE_DIR/operation.lock"
flock -n 9 || exit 1
UI_INTERACTIVE=yes psiphon_check_gemini 1081 configure
WIZARD
    wizard=$!
    for ((attempt=0; attempt<100; attempt++)); do
        [[ ! -e $fixture/probe-running ]] || break
        sleep .02
    done
    [[ -e $fixture/probe-running ]]
    kill -INT -- "-$wizard"
    flock -w 2 "$fixture/operation.lock" true
    flock -w 2 "$fixture/gemini-check.lock" true
    status=0
    wait "$wizard" || status=$?
    [[ $status == 130 ]]
)
rm -f -- "$_psiphon_environment"

cat > "$fixture/upstream.sh" <<'SCRIPT'
cat <<'RUN'
rm -f "$cfg.new"
  setline DisableTactics true
exec docker run \
  "${PUB[@]}" \
  "$IMAGE"
RUN
/usr/local/sbin/$P status
SCRIPT
curl() {
    while (( $# > 1 )); do
        if [[ $1 == --output ]]; then cp -- "$fixture/upstream.sh" "$2"; return; fi
        shift
    done
    return 1
}
if _psiphon_download_installer "$fixture/downloaded.sh" 2>/dev/null; then exit 1; fi
test_hash=$(sha256sum < "$fixture/upstream.sh")
PSIPHON_INSTALLER_SHA256=${test_hash%% *}
_psiphon_download_installer "$fixture/downloaded.sh"
_psiphon_adapt_installer "$fixture/upstream.sh" "$fixture/adapted.sh"
bash -n "$fixture/adapted.sh"
grep -Fq 'setline DisableLocalHTTPProxy true' "$fixture/adapted.sh"
grep -Fq "setkey LocalSocksProxyPort \"\$SOCKS_PORT\"" "$fixture/adapted.sh"
grep -Fq 'netstat -ltn' "$fixture/adapted.sh"
external_status="/usr/local/sbin/\$P status"
if grep -Fxq "$external_status" "$fixture/adapted.sh"; then exit 1; fi
printf '%s\n' "$external_status" >> "$fixture/upstream.sh"
if _psiphon_adapt_installer "$fixture/upstream.sh" "$fixture/adapted.sh" 2>/dev/null; then exit 1; fi

_node_docker() { printf '%s\n' "$test_bindings"; }
test_bindings='{"1080/tcp":[{"HostIp":"127.0.0.1","HostPort":"1080"}]}'
_psiphon_port_bindings_ok 1080
test_bindings='{"1080/tcp":[{"HostIp":"0.0.0.0","HostPort":"1080"}]}'
if _psiphon_port_bindings_ok 1080; then exit 1; fi
test_bindings='{"1080/tcp":[{"HostIp":"127.0.0.1","HostPort":"1080"}],"8080/tcp":[{"HostIp":"127.0.0.1","HostPort":"8080"}]}'
if _psiphon_port_bindings_ok 1080; then exit 1; fi

psiphon_is_managed() { [[ $test_managed == yes ]]; }
active() { printf '%s\n' "$test_running"; }
enabled() { printf '%s\n' "$test_running"; }
_psiphon_install() { printf '%s %s\n' "$1" "$2" > "$fixture/install"; }
_psiphon_verify() { return 0; }
_psiphon_verify_timer() { return 0; }
_psiphon_verify_config() { return 0; }
_psiphon_wait_exit() { return 0; }
psiphon_check_gemini() { [[ $1 == 1081 ]] && return "${test_gemini_status:-0}"; }
dpkg() { return 1; }

test_managed=no test_running=yes
psiphon_update
[[ ! -e $fixture/install ]]
test_managed=yes test_running=no
psiphon_update
[[ ! -e $fixture/install ]]
test_running=yes
jq -n --arg image "$PSIPHON_IMAGE" '{
    version:"1.2",commit:"outdated",region:"DE",port:1081,image:$image
}' > "$fixture/psiphon.json"
psiphon_update
[[ $(< "$fixture/install") == 'DE 1081' ]]
rm -f -- "$fixture/install"
jq -n --arg image "$PSIPHON_IMAGE" --arg commit "$PSIPHON_UPSTREAM_COMMIT" '{
    version:"1.3",commit:$commit,region:"DE",port:1081,image:$image
}' > "$fixture/psiphon.json"
psiphon_apply_settings DE 1081
[[ ! -e $fixture/install ]]
if test_gemini_status=3 psiphon_apply_settings DE 1081; then exit 1; fi
psiphon_apply_settings NL 1081
[[ $(< "$fixture/install") == 'NL 1081' ]]

cat > "$_psiphon_environment" <<'ENV'
IMAGE=swarupsengupta2007/psiphon@sha256:ed678abc7145e0fb550eb889a5dfed74bd8495bca16b958d6b7ac582d869bfe6
BIND=127.0.0.1
SOCKS_PORT=1081
PUBLISH_HTTP=0
EGRESS_REGION=CA
ENV
[[ $(_psiphon_env_region) == CA ]]
(
    wizard_input() { "$3" "$2"; }
    psiphon_select_settings
    [[ -z $PSIPHON_REGION && $PSIPHON_PORT == 1081 ]]
)
rm -f -- "$fixture/install"
jq -n --arg image "$PSIPHON_IMAGE" '{
    version:"1.2",commit:"outdated",region:"DE",port:1081,image:$image
}' > "$fixture/psiphon.json"
psiphon_update
[[ $(< "$fixture/install") == 'CA 1081' ]]
_node_docker() { printf '{"noticeType":"Tunnels","data":{"count":1}}\n'; }
_psiphon_socks_ready() { [[ $1 == 1081 ]]; }
[[ $(psiphon_status 2>&1) == *'регион CA.'* ]]
printf 'EGRESS_REGION=bad\n' > "$_psiphon_environment"
if _psiphon_env_region 2>/dev/null; then exit 1; fi

(
    printf 'EGRESS_REGION=NL\n' > "$_psiphon_environment"
    printf '{"region":"CA,NL,DE","port":1081}\n' > "$fixture/psiphon.json"
    [[ $(_psiphon_settings_region) == 'NL,DE,CA' ]]
    printf 'BIND=127.0.0.1\n' > "$_psiphon_environment"
    [[ $(_psiphon_settings_region) == 'CA,NL,DE' ]]
    printf 'SOCKS_PORT=1081\nEGRESS_REGION=NL\n' > "$_psiphon_environment"
    test_managed=no
    _psiphon_existing_install() { return 0; }
    test_bind_local=yes
    _psiphon_port_bindings_ok() { [[ $1 == 1081 && $test_bind_local == yes ]]; }
    _psiphon_socks_ready() { [[ $1 == 1081 ]]; }
    systemctl() { [[ $* == 'is-active --quiet vps-psiphon.service' ]]; }
    _psiphon_install() { return 1; }
    psiphon_select_settings
    [[ $PSIPHON_REGION == NL && $PSIPHON_PORT == 1081 ]]
    psiphon_apply_settings "$PSIPHON_REGION" "$PSIPHON_PORT"
    if test_gemini_status=2 psiphon_apply_settings NL 1081; then exit 1; fi
    test_bind_local=no
    if psiphon_apply_settings NL 1081 >/dev/null 2>&1; then exit 1; fi
)

curl() {
    case "$*" in
        *'/releases/latest'*)
            printf '{"tag_name":"%s"}\n' "$mock_tag"
            ;;
        *'/git/ref/tags/'*)
            printf '{"object":{"type":"commit","sha":"%s"}}\n' "$mock_commit"
            ;;
        *"/$mock_commit/psiphon_install.sh"*)
            while (( $# > 1 )); do
                if [[ $1 == --output ]]; then cp -- "$mock_script" "$2"; return 0; fi
                shift
            done
            return 1
            ;;
        *)
            while (( $# > 1 )); do
                if [[ $1 == --output ]]; then cp -- "$fixture/upstream.sh" "$2"; return 0; fi
                shift
            done
            return 1
            ;;
    esac
}
mock_tag=v1.4
mock_commit=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
mock_script="$fixture/v14.sh"
cat > "$mock_script" <<'V14_MOCK'
IMAGE=swarupsengupta2007/psiphon@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
rm -f "$cfg.new"
  setline DisableTactics true
exec docker run \
  "${PUB[@]}" \
  "$IMAGE"
/usr/local/sbin/$P status
V14_MOCK
python3 "$PROJECT_DIR/tests/psiphon-watchdog.py" --installer-fixture >> "$mock_script"
stage_v14=$(mktemp -d "$fixture/s1.XXXXXX")
resolved=$(_psiphon_prepare_source "$stage_v14")
[[ $resolved == $'1.4\taaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\tswarupsengupta2007/psiphon@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb' ]]
[[ -s $stage_v14/watchdog && -s $stage_v14/gemini-check ]]

mock_tag=v1.5
mock_commit=cccccccccccccccccccccccccccccccccccccccc
mock_script="$fixture/v15-broken.sh"
sed 's/^# Gemini is asked at every check:/# Unknown watchdog layout:/' "$fixture/v14.sh" > "$mock_script"
stage_v15=$(mktemp -d "$fixture/s2.XXXXXX")
cp -- "$fixture/v14.sh" "$fixture/upstream.sh"
test_hash=$(sha256sum < "$fixture/upstream.sh")
PSIPHON_INSTALLER_SHA256=${test_hash%% *}
resolved=$(_psiphon_prepare_source "$stage_v15" 2>/dev/null)
[[ $resolved == "$PSIPHON_UPSTREAM_VERSION"$'\t'"$PSIPHON_UPSTREAM_COMMIT"$'\t'"$PSIPHON_IMAGE" ]]

(
    # shellcheck source=lib/psiphon.sh
    source "$PROJECT_DIR/lib/psiphon.sh"
    _psiphon_environment="$fixture/test-environment"
    _psiphon_watchdog_lock="$STATE_DIR/watchdog.lock"
    _psiphon_install_paths=("$_psiphon_environment")
    _psiphon_docker_ready() { return 0; }
    _psiphon_install_watchdog() { return 0; }
    _psiphon_verify() { return 0; }
    ss() { return 0; }
    dpkg() { command dpkg "$@"; }
    path_snapshot() { touch "$fixture/changed"; return 1; }
    write_marker() {
        jq -n --arg version "$1" --arg commit "${2:-$PSIPHON_UPSTREAM_COMMIT}" --arg image "$PSIPHON_IMAGE" '{
            schema: 1, upstream: "Chara-Freedom/vps-psiphon", version: $version, commit: $commit,
            image: $image, region: "DE", port: 1081
        }' > "$fixture/psiphon.json"
        chmod 0600 "$fixture/psiphon.json"
    }

    write_marker "$PSIPHON_UPSTREAM_VERSION"
    psiphon_update
    [[ ! -e $fixture/changed ]]
    [[ $(jq -r '.version' "$fixture/psiphon.json") == "$PSIPHON_UPSTREAM_VERSION" ]]

    write_marker 1.4 aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    psiphon_update
    [[ ! -e $fixture/changed ]]
    [[ $(jq -r '.version' "$fixture/psiphon.json") == 1.4 ]]
    if _psiphon_install NL 1081; then exit 1; fi
    [[ ! -e $fixture/changed ]]

    systemctl() {
        case $1 in
            show) printf 'loaded\n' ;;
            *) printf '%s\n' "$*" >> "$fixture/rollback" ;;
        esac
    }
    _node_docker() { return 1; }
    path_restore() { return 0; }
    restore_service() { printf 'restore %s\n' "$*" >> "$fixture/rollback"; }
    _psiphon_rollback_install "$fixture" yes yes yes no
    grep -Fxq "stop $_psiphon_timer" "$fixture/rollback"
    grep -Fxq "disable $_psiphon_timer" "$fixture/rollback"
    grep -Fxq "restore $_psiphon_service yes yes" "$fixture/rollback"
    grep -Fxq "restore $_psiphon_timer yes no" "$fixture/rollback"
)

# Exercise the install transaction with a fixture tunnel and the real message
# verdict. A failed initial install or region change must not publish its marker.
# shellcheck disable=SC2317,SC2329 # The installer's EXIT trap calls the rollback fixtures.
(
    # shellcheck source=lib/psiphon.sh
    source "$PROJECT_DIR/lib/psiphon.sh"
    # shellcheck source=lib/ui.sh
    source "$PROJECT_DIR/lib/ui.sh"
    # shellcheck source=lib/manager.sh
    source "$PROJECT_DIR/lib/manager.sh"
    STATE_DIR=$fixture/first-install
    mkdir "$STATE_DIR"
    _psiphon_environment=$STATE_DIR/environment
    _psiphon_watchdog_lock=$STATE_DIR/watchdog.lock
    _psiphon_install_paths=("$_psiphon_environment")
    _psiphon_gemini_check=$STATE_DIR/probe
    export TEST_PSIPHON_ENV=$_psiphon_environment TEST_AUTO_REPLY=yes TEST_ATTEMPTS=$STATE_DIR/attempts
    export TEST_PROBES=$STATE_DIR/probes
    cat > "$_psiphon_gemini_check" <<'PROBE'
#!/bin/sh
region=$(sed -n 's/^EGRESS_REGION=//p' "$TEST_PSIPHON_ENV")
printf '[%s]\n' "$region" >> "$TEST_PROBES"
case "$region" in
    '')
        if [ "$TEST_AUTO_REPLY" != yes ]; then echo CAPTCHA; exit 3; fi
        echo 'ok — Gemini replies, and places this exit in the configured region' ;;
    NL|CA|SE) echo 'ok — Gemini replies, and places this exit in the configured region' ;;
    DE) echo 'REFUSED — Gemini declines this exit (error 1060, no reply)'; exit 1 ;;
    *) echo CAPTCHA; exit 3 ;;
esac
PROBE
    chmod +x "$_psiphon_gemini_check"
    _psiphon_prepare_source() {
        cat > "$1/install.sh" <<'INSTALLER'
printf '[%s]\n' "$2" >> "$TEST_ATTEMPTS"
printf "EGRESS_REGION=%s\nSOCKS_PORT=%s\nREGION_POOL=''\n" "$2" "$4" > "$TEST_PSIPHON_ENV"
INSTALLER
        printf '1.4\t%s\t%s\n' "$mock_commit" "$PSIPHON_IMAGE"
    }
    _psiphon_docker_ready() { :; }
    _psiphon_install_watchdog() { [[ ! -e $STATE_DIR/timer-active ]]; }
    _psiphon_verify_config() { [[ ${unsafe_config:-no} == no && $(_psiphon_env_region) == "$1" ]]; }
    _psiphon_socks_ready() { [[ $1 == 1081 && ${socks_unavailable:-no} == no ]]; }
    _psiphon_tunnel_connected() { [[ ${tunnel_unavailable:-no} == no ]]; }
    _psiphon_exit_ip() {
        [[ -s $STATE_DIR/ips ]] || return 1
        sed -n "$(wc -l < "$TEST_ATTEMPTS")p" "$STATE_DIR/ips"
    }
    _psiphon_exit_wait=0
    psiphon_is_managed() { [[ -f $STATE_DIR/psiphon.json ]]; }
    _psiphon_existing_install() { return 1; }
    ss() { :; }
    dpkg() { command dpkg "$@"; }
    path_snapshot() { if [[ -f $2 ]]; then cp "$2" "$1/before"; fi; }
    path_restore() { if [[ -f $1/before ]]; then cp "$1/before" "$2"; else rm -f "$2"; fi; }
    systemctl() {
        case $* in
            show\ *) echo loaded ;;
            "enable --now $_psiphon_timer") touch "$STATE_DIR/timer-active" ;;
            "is-active --quiet $_psiphon_timer"|"is-enabled --quiet $_psiphon_timer")
                [[ -e $STATE_DIR/timer-active ]] ;;
            "is-active --quiet $_psiphon_watchdog") return 1 ;;
            "stop $_psiphon_timer") rm -f -- "$STATE_DIR/timer-active" ;;
        esac
    }
    active() {
        if systemctl is-active --quiet "$1"; then echo yes; else echo no; fi
    }
    _node_docker() { return 1; }
    restore_service() {
        printf 'systemctl fixture line %s\n' {1..8} >&2
        if [[ ${restore_broken:-no} == yes ]]; then echo 'fixture restore failed' >&2; return 1; fi
        if [[ $1 == "$_psiphon_timer" && $2 == yes ]]; then touch "$STATE_DIR/timer-active"; fi
    }
    UI_INTERACTIVE=yes PSIPHON_REGION='' PSIPHON_PORT=1081
    TEST_AUTO_REPLY=no
    rc=0
    psiphon_setup_phase ui_run 'Psiphon' <<< 0 >"$fixture/fresh-auto-declined" 2>&1 || rc=$?
    [[ $rc == 3 && ! -e $_psiphon_environment && ! -e $STATE_DIR/psiphon.json && ! -e $STATE_DIR/timer-active ]]
    grep -Fq '[1] Переподключиться в режиме auto' "$fixture/fresh-auto-declined"
    grep -Fq 'Изменения установки Psiphon отменены.' "$fixture/fresh-auto-declined"
    : > "$TEST_ATTEMPTS"
    psiphon_setup_phase ui_run 'Psiphon' <<< $'2\nSE' >"$fixture/fresh-auto-retry" 2>&1
    [[ $PSIPHON_REGION == SE && $(< "$TEST_ATTEMPTS") == $'[]\n[SE]' ]]
    [[ $(_psiphon_env_region) == SE && $(jq -er .region "$STATE_DIR/psiphon.json") == SE ]]
    _psiphon_verify_timer
    grep -Fq '0 — назад) → [NL]' "$fixture/fresh-auto-retry"
    # Reset only the fixture so the transaction checks below also start clean.
    rm -f -- "$_psiphon_environment" "$STATE_DIR/psiphon.json" "$STATE_DIR/timer-active" "$STATE_DIR/gemini-check.lock"
    : > "$TEST_ATTEMPTS"
    : > "$TEST_PROBES"
    printf '%s\n' 192.0.2.1 192.0.2.1 192.0.2.2 192.0.2.3 > "$STATE_DIR/ips"
    PSIPHON_REGION=DE
    psiphon_setup_phase ui_run 'Psiphon' <<< $'1\n1\n2\nSE' >"$fixture/fresh-ip-retry" 2>&1
    [[ $(< "$TEST_ATTEMPTS") == $'[DE]\n[DE]\n[DE]\n[SE]' ]]
    [[ $(< "$TEST_PROBES") == $'[DE]\n[DE]\n[SE]' ]]
    grep -Fq 'Смену выходного IP Psiphon не удалось подтвердить.' "$fixture/fresh-ip-retry"
    grep -Fq 'Выходной IP Psiphon изменился (192.0.2.1 → 192.0.2.2)' "$fixture/fresh-ip-retry"
    rm -f -- "$_psiphon_environment" "$STATE_DIR/psiphon.json" "$STATE_DIR/timer-active" "$STATE_DIR/gemini-check.lock" "$STATE_DIR/ips"
    TEST_AUTO_REPLY=yes
    UI_INTERACTIVE=no
    rc=0
    _psiphon_install GB 1081 >"$fixture/install-failure" 2>&1 || rc=$?
    [[ $rc == 3 ]]
    tail -n 4 "$fixture/install-failure" >"$fixture/visible"
    grep -Fq 'Google запросил проверку необычного трафика' "$fixture/visible"
    grep -Fq 'Изменения установки Psiphon отменены.' "$fixture/visible"
    if grep -Fq 'восстановлен регион' "$fixture/install-failure"; then exit 1; fi
    [[ ! -e $_psiphon_environment && ! -e $STATE_DIR/psiphon.json ]]
    rc=0
    UI_INTERACTIVE=yes _psiphon_install GB 1081 configure setup-result >"$fixture/challenge" 2>&1 || rc=$?
    [[ $rc == 23 && ! -e $_psiphon_environment && ! -e $STATE_DIR/psiphon.json ]]
    # Retry from the wizard immediately, with the old Google deadline still present.
    UI_INTERACTIVE=yes
    _psiphon_install NL 1081
    [[ $(jq -er .region "$STATE_DIR/psiphon.json") == NL ]]
    # The watchdog can change the active region independently of the marker.
    # Report the region restored from the snapshot, not the rejected country or the marker.
    jq '.region = "FI,NL"' "$STATE_DIR/psiphon.json" >"$fixture/saved-pool"
    cat "$fixture/saved-pool" >"$STATE_DIR/psiphon.json"
    rc=0
    _psiphon_install DE 1081 configure setup-result >"$fixture/region-refused" 2>&1 || rc=$?
    [[ $rc == 21 ]]
    tail -n 4 "$fixture/region-refused" >"$fixture/visible"
    grep -Fq 'Gemini отклонил сообщение' "$fixture/visible"
    grep -Fq 'В настройках Psiphon восстановлен регион NL.' "$fixture/visible"
    [[ $(_psiphon_env_region) == NL && $(jq -er .region "$STATE_DIR/psiphon.json") == FI,NL ]]
    rc=0
    restore_broken=yes _psiphon_install DE 1081 configure setup-result >"$fixture/restore-failure" 2>&1 || rc=$?
    [[ $rc == 1 ]]
    tail -n 4 "$fixture/restore-failure" >"$fixture/visible"
    grep -Fq 'Gemini отклонил сообщение' "$fixture/visible"
    grep -Fq 'Не удалось полностью отменить изменения Psiphon.' "$fixture/visible"
    if grep -Fq 'восстановлен регион' "$fixture/restore-failure"; then exit 1; fi
    rollback_log=$(sed -n 's/^Журнал: //p' "$fixture/visible")
    grep -Fq 'fixture restore failed' "$rollback_log"
    [[ $(_psiphon_env_region) == NL && $(jq -er .region "$STATE_DIR/psiphon.json") == FI,NL ]]
    _psiphon_install CA 1081 configure setup-result
    [[ $(_psiphon_env_region) == CA && $(jq -er .region "$STATE_DIR/psiphon.json") == CA ]]
    _psiphon_install '' 1081 configure setup-result
    [[ -z $(_psiphon_env_region) && -z $(jq -er .region "$STATE_DIR/psiphon.json") ]]
    grep -Fxq "REGION_POOL='NL DE SE FI GB US'" "$_psiphon_environment"
    _psiphon_verify_timer

    # A running auto configuration takes the probe-only path. A challenge must still offer a retry.
    TEST_AUTO_REPLY=no PSIPHON_REGION=''
    : > "$TEST_ATTEMPTS"
    psiphon_setup_phase ui_run 'Psiphon' <<< $'2\nSE' >"$fixture/existing-auto-retry" 2>&1
    [[ $(< "$TEST_ATTEMPTS") == '[SE]' && $(_psiphon_env_region) == SE ]]
    grep -Fq '[1] Переподключиться в режиме auto' "$fixture/existing-auto-retry"
    _psiphon_verify_timer

    PSIPHON_REGION=''
    cp -- "$STATE_DIR/psiphon.json" "$fixture/before-auto"
    rc=0
    psiphon_setup_phase ui_run 'Psiphon' <<< 0 >"$fixture/existing-auto-declined" 2>&1 || rc=$?
    [[ $rc == 3 && $(_psiphon_env_region) == SE ]]
    cmp -s -- "$fixture/before-auto" "$STATE_DIR/psiphon.json"
    _psiphon_verify_timer
    grep -Fq 'восстановлен регион SE.' "$fixture/existing-auto-declined"

    rc=0
    tunnel_unavailable=yes psiphon_setup_phase ui_run 'Psiphon' <<< 0 >"$fixture/socks-unavailable" 2>&1 || rc=$?
    [[ $rc == 2 && $(_psiphon_env_region) == SE ]]
    grep -Fq '[2] Сменить регион' "$fixture/socks-unavailable"
    grep -Fq 'Туннель Psiphon не подключился' "$fixture/socks-unavailable"
    rc=0
    unsafe_config=yes psiphon_setup_phase ui_run 'Psiphon' <<< 0 >"$fixture/unsafe-config" 2>&1 || rc=$?
    [[ $rc == 1 && $(_psiphon_env_region) == SE ]]
    if grep -Fq '[2] Сменить регион' "$fixture/unsafe-config"; then exit 1; fi
)

printf '%s\n' 'psiphon-smoke OK'
