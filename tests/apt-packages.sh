#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=lib/common.sh
source "$PROJECT_DIR/lib/common.sh"
# shellcheck source=install.sh
source "$PROJECT_DIR/install.sh"

test_dir=$(mktemp -d)
trap 'rm -rf -- "$test_dir"' EXIT
log=$test_dir/apt.log
errors=$test_dir/errors
status_db=$test_dir/installed
versions_db=$test_dir/candidates
holds_db=$test_dir/holds
UPDATE_FAILURE=no
SIMULATION=ok

# shellcheck disable=SC2030 # Fake time and cancellation are local to the APT wait fixture.
(
    service_state=$test_dir/apt-service
    printf 'activating\n' > "$service_state"
    systemctl() {
        [[ $* == 'show -p ActiveState --value apt-daily.service apt-daily-upgrade.service' ]] || return 1
        printf 'inactive\n'
        cat -- "$service_state"
    }
    held_lock=
    lslocks() { printf '%s\n' "$held_lock"; }
    sleep() {
        [[ $1 == 2 ]] || return 1
        printf 'inactive\n' > "$service_state"
        held_lock=
    }
    release_wait_for_apt 2>"$errors"
    grep -Fq 'Системное обновление APT' "$errors"
    grep -Fq 'APT свободен' "$errors"
    [[ $(< "$service_state") == inactive ]]

    held_lock=/var/lib/dpkg/lock-frontend
    release_wait_for_apt 2>"$errors"
    [[ -z $held_lock ]]

    held_lock=/var/lib/apt/lists/lock
    sleep() { SECONDS=$((SECONDS + 600)); }
    if release_wait_for_apt 2>"$errors"; then exit 1; fi
    grep -Fq 'APT всё ещё занят' "$errors"

    UI_INSTALL_CANCEL_FILE=$test_dir/cancel
    ui_install_input q || :
    result=0
    release_wait_for_apt 2>"$errors" || result=$?
    [[ $result == 130 ]]
    rm -f -- "$UI_INSTALL_CANCEL_FILE"
    held_lock=

    updates_dir=$test_dir/dpkg-updates
    mkdir -p -- "$updates_dir"
    touch "$updates_dir/tmp.i"
    dpkg_runs=0
    # shellcheck disable=SC2317,SC2329 # Invoked through release_repair_dpkg below.
    dpkg() {
        [[ $* == '--force-confdef --force-confold --configure -a' && ! -e /proc/self/fd/9 ]] || return 1
        dpkg_runs=$((dpkg_runs + 1))
        rm -f -- "$updates_dir/0000"
    }
    exec 9<"$test_dir/errors"
    RELEASE_DPKG_UPDATES=$updates_dir release_repair_dpkg 2>"$errors"
    (( dpkg_runs == 0 ))
    touch "$updates_dir/0000"
    RELEASE_DPKG_UPDATES=$updates_dir release_repair_dpkg 2>"$errors"
    exec 9<&-
    (( dpkg_runs == 1 ))
    grep -Fq 'прерванную настройку пакетов dpkg' "$errors"
)

# shellcheck disable=SC2317,SC2329 # The test callbacks run in the background stage.
(
    # shellcheck source=lib/ui.sh
    source "$PROJECT_DIR/lib/ui.sh"
    # shellcheck source=lib/manager.sh
    source "$PROJECT_DIR/lib/manager.sh"
    RELEASE_LOCK=$test_dir/ui.lock
    UI_INSTALL_CANCEL_FILE=$test_dir/stage-cancel
    UI_CLEAR=no UI_BOLD='' UI_COLUMNS=80
    holder=$test_dir/holder
    worker_child=$test_dir/worker-child
    trap '
        if [[ -s $holder ]]; then kill "$(<"$holder")" 2>/dev/null || :; fi
        if [[ -s $worker_child ]]; then kill "$(<"$worker_child")" 2>/dev/null || :; fi
    ' EXIT
    release_wait_for_apt() { ui_install_input q || :; }
    return_status() { ui_install_input q || :; return "$1"; }
    terminate_stage() {
        ui_install_input q || :
        exec env --default-signal=TERM sh -c 'kill -TERM "$$"; exit 99'
    }
    run_stage() {
        local status=0
        sleep 20 >/dev/null 2>&1 &
        printf '%s\n' "$!" > "$holder"
        ui_run 'Подготовка' "$@" || status=$?
        if [[ ${MASK_STAGE_FAILURE:-no} == yes && $status != 0 ]]; then return 1; fi
        return "$status"
    }
    check_stage() {
        local expected=$1 expected_lock=$2 result=0 locked=0
        shift 2
        : > "$UI_INSTALL_CANCEL_FILE"
        (release_acquire_lock && release_run_locked run_stage "$@") >/dev/null 2>&1 || result=$?
        flock -n "$RELEASE_LOCK" true || locked=$?
        [[ $result == "$expected" && $locked == "$expected_lock" ]] || return 1
        kill "$(<"$holder")"
        flock -w 2 "$RELEASE_LOCK" true
        rm -f -- "$holder"
    }
    check_stage 130 0 prepare_install_host
    check_stage 122 0 return_status 122
    check_stage 125 1 return_status 125
    MASK_STAGE_FAILURE=yes check_stage 1 1 return_status 125
    check_stage 130 1 return_status 130
    check_stage 143 1 terminate_stage

    rm -f -- "$worker_child"
    # shellcheck disable=SC2016 # Variables expand inside the child shell.
    setsid bash -c '
        set -euo pipefail
        source "$1/install.sh"
        source "$1/lib/common.sh"
        source "$1/lib/ui.sh"
        RELEASE_LOCK=$2 UI_CLEAR=yes UI_BOLD="" UI_MUTED="" UI_RESET="" UI_COLUMNS=80
        worker_child=$3
        spawn_tree() { sleep 30 >/dev/null 2>&1 & printf "%s\n" "$!" > "$worker_child"; wait "$!"; }
        release_acquire_lock
        release_run_locked ui_run "Установка" spawn_tree
    ' _ "$PROJECT_DIR" "$RELEASE_LOCK" "$worker_child" >/dev/null 2>&1 &
    stage_leader=$!
    for ((attempt=0; attempt<80; attempt++)); do
        [[ -s $worker_child ]] && break
        sleep 0.05
    done
    [[ -s $worker_child ]]
    kill -0 "$(<"$worker_child")"
    kill -INT -- "-$stage_leader"
    wait "$stage_leader" 2>/dev/null || :
    if kill -0 "$(<"$worker_child")" 2>/dev/null; then exit 1; fi
    flock -n "$RELEASE_LOCK" true
    rm -f -- "$worker_child"

    # ui_init must initialize UI_COLUMNS so ui_run works after exec __apply-updates
    # without calling ui_screen first.
    (
        unset UI_COLUMNS UI_RULE_WIDTH UI_COMPACT UI_INSTALL_CANCEL_FILE
        version_get() { printf '1.4.7\n'; }
        ui_init
        UI_CLEAR=yes
        [[ -n ${UI_COLUMNS:-} ]]
        ui_run 'Проверка' true >/dev/null
    )
)

dpkg-query() {
    local package=${*: -1}
    [[ -f $status_db/$package ]] || return 1
    cat -- "$status_db/$package"
}

apt-mark() {
    [[ $* == showhold ]] || return 1
    cat -- "$holds_db"
}

apt-cache() {
    case "$1" in
        policy) printf '%s\n' "$2:" "  Candidate: $(cat -- "$versions_db/$2")" '  Version table:' ;;
        show)
            if [[ $2 == local-only=* ]]; then
                printf '%s\n' 'Package: local-only'
            else
                printf '%s\n' 'Filename: pool/main/test/package_1.0_all.deb'
            fi
            ;;
        *) return 1 ;;
    esac
}

apt-get() {
    local argument
    printf '%s\n' "$*" >> "$log"
    if [[ ${*: -1} == update ]]; then
        [[ $UPDATE_FAILURE == no ]] || return 100
        printf '%s\n' 'Fetched signed repository indexes'
        return 0
    fi
    [[ " $* " == *' install '* ]] || return 1
    if [[ " $* " == *' --simulate '* ]]; then
        [[ $LC_ALL == C ]] || return 1
        case $SIMULATION in
            ok)
                printf '%s\n' 'Reading package lists...' \
                    'Inst libxtables12:arm64 [1.0] (1.1 Ubuntu:24.04/noble-updates [arm64])' \
                    'Inst ufw [1:0.36-1] (1:0.37-2~ubuntu2 Ubuntu:24.04/noble-updates [all])' \
                    'Inst libxtables12:amd64 [1.0] (1.1 Ubuntu:24.04/noble-updates [amd64])' \
                    'Conf ignored-package (1.0 Ubuntu:24.04/noble-updates [all])'
                ;;
            failed)
                printf '%s\n' 'Dependency resolution failed' 'Inst ufw [1:0.36-1] (1:0.37-2~ubuntu2)'
                return 100
                ;;
            removal)
                printf '%s\n' 'Remv old-package [1.2.0]' 'Inst ufw [1:0.36-1] (1:0.37-2~ubuntu2)'
                ;;
            invalid)
                printf '%s\n' 'Inst malformed/name (1.2.0)' 'Inst ufw [1:0.36-1] (1:0.37-2~ubuntu2)'
                ;;
            incomplete) printf '%s\n' 'Inst libxtables12:arm64 (1.1)' ;;
        esac
        return 0
    fi
    for argument in "$@"; do
        case "$argument" in
            ufw=*|fail2ban=*|nginx=*|certbot=*)
                printf 'installed\t%s\n' "${argument#*=}" > "$status_db/${argument%%=*}"
                ;;
        esac
    done
}

mkdir -p -- "$status_db" "$versions_db"
printf 'installed\t%s\n' '1:0.36-1' > "$status_db/ufw"
printf 'installed\t%s\n' '2.0-1' > "$status_db/fail2ban"
printf 'installed\t%s\n' '4.0-1' > "$status_db/certbot"
printf 'installed\t%s\n' '1.0-1' > "$status_db/local-only"
printf '%s\n' '1:0.37-2~ubuntu2' > "$versions_db/ufw"
printf '%s\n' '2.1-1' > "$versions_db/fail2ban"
printf '%s\n' '3.0-1' > "$versions_db/certbot"
printf '%s\n' '1.24.0-2ubuntu7.1' > "$versions_db/nginx"
printf '%s\n' '(none)' > "$versions_db/unavailable"
printf '%s\n' '1.0-1' > "$versions_db/local-only"
printf '%s\n' 'fail2ban:all' > "$holds_db"

plan=$(apt_upgrade_installed_preview ufw fail2ban nginx certbot 2>"$errors")
[[ $plan == $'ufw\t1:0.36-1\t1:0.37-2~ubuntu2' ]]
grep -Fq 'Fetched signed repository indexes' "$errors"
grep -Fq 'fail2ban: пропущен из-за apt-mark hold.' "$errors"
grep -Fq 'certbot: установленная версия новее' "$errors"
(( $(wc -l < "$log") == 1 ))

effects=$(apt_upgrade_installed_effects "$plan")
[[ $effects == $'libxtables12\nufw' ]]
[[ $(apt_installed_version ufw) == '1:0.36-1' ]]
grep -Fq 'install -y --no-install-recommends --no-remove --only-upgrade --simulate ufw=1:0.37-2~ubuntu2' "$log"
for SIMULATION in failed removal invalid incomplete; do
    if effects=$(apt_upgrade_installed_effects "$plan" 2>"$errors"); then exit 1; fi
    [[ -z $effects && -s $errors ]]
done
SIMULATION=ok

apt_upgrade_installed_apply "$plan"
grep -Fq 'DPkg::Lock::Timeout=300' "$log"
grep -Fq 'DPkg::Options::=--force-confold' "$log"
grep -Fq 'APT::Get::allow-downgrades=false' "$log"
grep -Fq 'APT::Get::allow-change-held-packages=false' "$log"
grep -Fq 'APT::Get::allow-unauthenticated=false' "$log"
grep -Fq 'install -y --no-install-recommends --no-remove --only-upgrade ufw=1:0.37-2~ubuntu2' "$log"
[[ $(apt_installed_version ufw) == '1:0.37-2~ubuntu2' ]]
[[ -z $(apt_installed_version nginx) ]]

: > "$log"
effects=$(apt_upgrade_installed_effects "$plan")
[[ -z $effects && ! -s $log ]]
printf 'installed\t%s\n' '1:0.38-1' > "$status_db/ufw"
if apt_upgrade_installed_apply "$plan" > /dev/null 2>"$errors"; then exit 1; fi
grep -Fq 'Версия пакета ufw изменилась.' "$errors"
[[ ! -s $log ]]

apt_install_current nginx
grep -Fq 'install -y --no-install-recommends --no-remove nginx=1.24.0-2ubuntu7.1' "$log"
[[ $(apt_installed_version nginx) == '1.24.0-2ubuntu7.1' ]]

: > "$log"
if apt_install_current unavailable > /dev/null 2>"$errors"; then exit 1; fi
grep -Fq 'нет пакета unavailable.' "$errors"
(( $(wc -l < "$log") == 1 ))

: > "$log"
if apt_install_current local-only > /dev/null 2>"$errors"; then exit 1; fi
grep -Fq 'не находит эту версию в подключённых репозиториях' "$errors"
(( $(wc -l < "$log") == 1 ))

: > "$log"
if apt_install_current fail2ban > /dev/null 2>"$errors"; then exit 1; fi
grep -Fq 'fail2ban до 2.1-1 заблокированы apt-mark hold.' "$errors"
(( $(wc -l < "$log") == 1 ))

: > "$log"
UPDATE_FAILURE=yes
if apt_upgrade_installed_preview ufw > /dev/null 2>"$errors"; then exit 1; fi
grep -Fq 'Не удалось обновить индексы APT.' "$errors"
(( $(wc -l < "$log") == 1 ))

printf '%s\n' 'Выбор версий APT, режим только обновлений и проверки безопасного применения пройдены.'

(
    # shellcheck source=lib/node.sh
    source "$PROJECT_DIR/lib/node.sh"
    os_release=$test_dir/os-release
    id='' version='' suite=''
    for platform_case in 'ubuntu 24.04 noble' 'ubuntu 26.04 resolute' 'debian 12 bookworm' 'debian 13 trixie'; do
        read -r id version suite <<< "$platform_case"
        printf 'ID=%s\nVERSION_ID="%s"\n' "$id" "$version" > "$os_release"
        [[ $(release_host_platform "$os_release") == "$id $suite" ]]
    done
    printf 'ID=debian\nVERSION_ID=11\n' > "$os_release"
    if release_host_platform "$os_release" >/dev/null 2>&1; then exit 1; fi

    release_host_platform() { printf '%s\n' "$id $expected_suite"; }
    # shellcheck disable=SC2317,SC2329 # Called by node_prepare_docker through the builtin name.
    command() {
        if [[ $* == '-v docker' ]]; then return 1; fi
        builtin command "$@"
    }
    dpkg() { [[ $* == --print-architecture ]] && printf '%s\n' amd64; }
    dpkg-query() { return 1; }
    apt_install_missing() { :; }
    apt_install_current() { [[ $* == 'docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin' ]]; }
    systemctl() { [[ $* == 'enable --now docker.service' ]]; }
    _node_docker() { [[ $* == 'compose version' ]]; }
    install() {
        if [[ $* == '-d -m 0755 /etc/apt/keyrings' ]]; then return 0; fi
        command install "$@"
    }
    curl() {
        local -a arguments=("$@")
        [[ ${arguments[-3]} == "https://download.docker.com/linux/$id/gpg" ]] || return 1
        printf 'fixture\n' > "${@: -1}"
    }
    gpg() { printf '%s\n' 'pub:' 'fpr:::::::::9DC858229FC7DD38854AE2D88D81803C0EBFCD88:'; }
    _node_apt_key=$test_dir/docker.asc
    _node_apt_source=$test_dir/docker.sources
    for platform_case in 'ubuntu noble' 'ubuntu resolute' 'debian bookworm' 'debian trixie'; do
        read -r id expected_suite <<< "$platform_case"
        node_prepare_docker
        grep -Fxq "URIs: https://download.docker.com/linux/$id" "$_node_apt_source"
        grep -Fxq "Suites: $expected_suite" "$_node_apt_source"
        grep -Fxq "Signed-By: $_node_apt_key" "$_node_apt_source"
    done
)
