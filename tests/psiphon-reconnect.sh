#!/usr/bin/env bash
# shellcheck disable=SC2031 # The fixture values are deliberately inherited by subshells.
set -euo pipefail

PROJECT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=lib/common.sh
source "$PROJECT_DIR/lib/common.sh"
# shellcheck source=lib/psiphon.sh
source "$PROJECT_DIR/lib/psiphon.sh"
# shellcheck source=lib/psiphon-reconnect.sh
source "$PROJECT_DIR/lib/psiphon-reconnect.sh"

fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"' EXIT
STATE_DIR=$fixture
_psiphon_config_dir=$fixture/config
_psiphon_environment=$fixture/environment
_psiphon_watchdog_lock=$fixture/watchdog.lock
port=1081

psiphon_is_managed() { [[ $managed == yes ]]; }
psiphon_active_port() { printf '%s\n' "$port"; }
_psiphon_verify() {
    [[ $1 == "$test_region" && $2 == "$port" && $3 == fixture-image && $running != no ]] || return 1
    [[ "$(<"$fixture/service")" == active ]] || return 1
    if [[ ${4:-} == paused-timer ]]; then
        [[ "$(<"$fixture/timer")" == inactive ]]
    fi
}
_node_docker() {
    case "$1 $2" in
        'container inspect')
            jq -cn --arg path "$_psiphon_config_dir" --arg foreign "$mount_foreign" '
                [{Type:"bind", Source: (if $foreign == "yes" then "/other" else $path end),
                    Destination:"/config", RW:true}]
            '
            ;;
        'logs --tail')
            if [[ $tunnel_starting == yes && ! -e $fixture/no_tunnels ]]; then
                touch "$fixture/no_tunnels"
                echo '{"noticeType":"Tunnels","data":{"count":0}}' >&2
                return 0
            fi
            touch "$fixture/tunnel_ready"
            echo '{"noticeType":"Tunnels","data":{"count":1}}' >&2
            printf '{"noticeType":"ConnectedServer","data":{"serverRegion":"%s"}}\n' "$reported" >&2
            ;;
        *) return 1 ;;
    esac
}
systemctl() {
    [[ $* == "show -p ActiveState --value $_psiphon_watchdog" ]] || return 1
    printf '%s\n' "$watchdog_state"
}
_psiphon_reconnect_systemctl() {
    printf '%s\n' "$*" >> "$fixture/units"
    case "$*" in
        "stop $_psiphon_timer") echo inactive > "$fixture/timer" ;;
        "start $_psiphon_timer") echo active > "$fixture/timer" ;;
        "stop $_psiphon_service") echo inactive > "$fixture/service" ;;
        "start $_psiphon_service")
            if [[ ! -e $_psiphon_config_dir/cached-server && $start_fails == yes ]]; then return 1; fi
            echo active > "$fixture/service"
            if [[ ! -e $_psiphon_config_dir/cached-server && -n ${UI_INSTALL_CANCEL_FILE:-} &&
                  -e $fixture/cancel-on-start ]]; then
                echo cancel > "$UI_INSTALL_CANCEL_FILE"
            fi
            ;;
        *) return 1 ;;
    esac
}
curl() {
    [[ " $* " == *" --socks5-hostname 127.0.0.1:$port "* ]] || return 1
    if [[ -e $_psiphon_config_dir/cached-server ]]; then
        [[ -n $before_ip ]] || return 1
        echo "$before_ip"
    else
        [[ $tunnel_starting == no || -e $fixture/tunnel_ready ]] || return 1
        [[ -n $after_ip ]] || return 1
        echo "$after_ip"
    fi
}
psiphon_check_gemini() {
    [[ $1 == "$port" && $2 == check && $3 == setup-result && $5 == "$expected_ip" &&
        $STATE_DIR/gemini-check.lock -ef /proc/self/fd/$4 ]] || return 91
    if flock -n "$STATE_DIR/gemini-check.lock" true; then return 92; fi
    if flock -n "$_psiphon_watchdog_lock" true; then return 94; fi
    [[ "$(<"$fixture/timer")" == inactive ]] || return 93
    printf '%s\n' invoked > "$fixture/probe"
    return "$gemini_rc"
}

setup() {
    test_region=${1-NL}
    rm -rf -- "$_psiphon_config_dir" "$fixture/probe" "$fixture/no_tunnels" "$fixture/tunnel_ready" "$fixture/candidate"
    mkdir -- "$_psiphon_config_dir"
    printf '{"EgressRegion":"%s","OtherSetting":42}\n' "$test_region" > "$_psiphon_config_dir/psiphon.config"
    printf 'previous\n' > "$_psiphon_config_dir/cached-server"
    printf 'CONF_DIR=%s\nEGRESS_REGION=%s\nREGION_POOL=%s\n' \
        "$_psiphon_config_dir" "$test_region" "'NL DE CA'" > "$_psiphon_environment"
    printf '{"image":"fixture-image"}\n' > "$STATE_DIR/psiphon.json"
    cp -- "$_psiphon_environment" "$fixture/original-env"
    echo active > "$fixture/timer"
    echo active > "$fixture/service"
    : > "$fixture/units"
    managed=yes running=yes mount_foreign=no reported=$test_region watchdog_state=inactive start_fails=no gemini_rc=0
    tunnel_starting=no
    before_ip=198.51.100.1 after_ip=198.51.100.2 expected_ip=198.51.100.2
}

check_result() {
    local expected=$1 status=0
    psiphon_reconnect_same_region "$test_region" "$port" "$fixture/candidate" "${2:-}" > "$fixture/result" 2>&1 || status=$?
    if [[ $status != "$expected" ]]; then cat "$fixture/result" >&2; return 1; fi
    cmp -s -- "$_psiphon_environment" "$fixture/original-env"
    [[ "$(<"$fixture/service")" == active && "$(<"$fixture/timer")" == active ]]
    [[ -z $(find "$fixture" -maxdepth 1 -name '.reconnect.*' -print -quit) ]]
    jq -e --arg region "$test_region" '.EgressRegion == $region and .OtherSetting == 42' \
        "$_psiphon_config_dir/psiphon.config" >/dev/null
}

setup
tunnel_starting=yes
check_result 0
grep -Fq '198.51.100.1 → 198.51.100.2' "$fixture/result"
[[ ! -e $_psiphon_config_dir/cached-server && -s $fixture/probe && $(< "$fixture/candidate") == "$after_ip" ]]
flock -n "$STATE_DIR/gemini-check.lock" true
flock -n "$_psiphon_watchdog_lock" true

setup
after_ip=$before_ip
check_result 5
grep -Fq 'Смену выходного IP Psiphon не удалось подтвердить.' "$fixture/result"
[[ -e $_psiphon_config_dir/cached-server && ! -e $fixture/probe && $(< "$fixture/candidate") == "$before_ip" ]]

setup
after_ip=''
check_result 5
[[ -e $_psiphon_config_dir/cached-server && ! -e $fixture/probe && $(< "$fixture/candidate") == "$before_ip" ]]

setup
check_result 5 "$after_ip"
[[ -e $_psiphon_config_dir/cached-server && ! -e $fixture/probe && $(< "$fixture/candidate") == "$after_ip" ]]

setup
before_ip=''
check_result 0
grep -Fq "Текущий выходной IP Psiphon · $after_ip" "$fixture/result"
[[ ! -e $_psiphon_config_dir/cached-server && -s $fixture/probe ]]

setup ''
reported=DE
check_result 0
grep -Fq 'Переподключаю Psiphon (auto).' "$fixture/result"
[[ ! -e $_psiphon_config_dir/cached-server && -s $fixture/probe ]]

for result in 3 4 21 22 23; do
    setup
    gemini_rc=$result
    check_result "$result"
    [[ -e $_psiphon_config_dir/cached-server && -s $fixture/probe && $(< "$fixture/candidate") == "$after_ip" ]]
    grep -Fq 'Восстановлены прежние настройки Psiphon.' "$fixture/result"
done

setup
start_fails=yes
check_result 1
[[ -e $_psiphon_config_dir/cached-server && ! -e $fixture/probe ]]

setup
reported=DE
check_result 1
grep -Fq 'выходе в DE вместо NL' "$fixture/result"
[[ -e $_psiphon_config_dir/cached-server && ! -e $fixture/probe ]]

setup
watchdog_state=activating
check_result 5
if grep -Fq "stop $_psiphon_service" "$fixture/units"; then exit 1; fi

setup
managed=no
check_result 1
[[ ! -s $fixture/units ]]
managed=yes mount_foreign=yes
check_result 1
[[ ! -s $fixture/units ]]

setup
(
    exec 8>>"$STATE_DIR/gemini-check.lock"
    flock -n 8
    check_result 5
    [[ ! -s $fixture/units ]]
)

(
    setup
    _psiphon_wait_tunnel() { [[ ${4:-} == restore ]]; }
    check_result 22
    [[ -e $_psiphon_config_dir/cached-server && ! -e $fixture/probe ]]
    grep -Fq 'Восстановлены прежние настройки Psiphon.' "$fixture/result"
)

(
    setup
    UI_INSTALL_CANCEL_FILE=$fixture/cancel
    : > "$UI_INSTALL_CANCEL_FILE"
    touch "$fixture/cancel-on-start"
    check_result 130
    [[ -e $_psiphon_config_dir/cached-server && ! -e $fixture/probe ]]
    grep -Fq 'Восстановлены прежние настройки Psiphon.' "$fixture/result"
)
printf '%s\n' 'Проверены смена IP в выбранном регионе и в auto, повтор IP, блокировки, отмена и откат.'
