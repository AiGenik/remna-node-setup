#!/usr/bin/env bash
# Этот файл запускается как установщик и загружается менеджером для обновлений.

RELEASE_ROOT=/opt/remna-node-setup
RELEASE_COMMAND=/usr/local/bin/remna-node-setup
RELEASE_LOCK=/run/lock/remna-node-setup.lock
RELEASE_LOCK_TRACKING=no
RELEASE_ARCHIVE=remna-node-setup.tar.gz
RELEASE_DEFAULT_REPOSITORY=AiGenik/remna-node-setup

release_error() {
    printf 'Ошибка: %s\n' "$*" >&2
    return 1
}

release_apt_is_busy() {
    local states locks
    if states=$(systemctl show -p ActiveState --value apt-daily.service apt-daily-upgrade.service 2>/dev/null) &&
        grep -Eq '^(activating|active|deactivating|reloading)$' <<< "$states"; then
        return 0
    fi
    locks=$(lslocks --noheadings --notruncate --output PATH 2>/dev/null) || return 1
    grep -Eq '^[[:space:]]*/var/(lib/(dpkg/lock(-frontend)?|apt/lists/lock)|cache/apt/archives/lock)\*?[[:space:]]*$' <<< "$locks"
}

_release_apt_holder() {
    local units holder=''
    units=$(systemctl list-units --state=activating,active --no-legend 'apt-daily*' 2>/dev/null |
        awk '{print $1}' | paste -sd ', ' -) || units=
    holder=$(pgrep -fa 'unattended-upgrade|apt\.systemd\.daily|apt-get|aptitude|dpkg' 2>/dev/null |
        awk '!/pgrep/ {print $2; exit}') || holder=
    holder=${holder##*/}
    if [[ -n $units && -n $holder ]]; then
        printf '%s (%s)' "$holder" "$units"
    elif [[ -n $holder ]]; then
        printf '%s' "$holder"
    elif [[ -n $units ]]; then
        printf '%s' "$units"
    else
        printf 'apt/dpkg'
    fi
}

release_wait_for_apt() {
    local deadline=$((SECONDS + 600)) start=$SECONDS elapsed holder last_log=-15
    if ! release_apt_is_busy; then return 0; fi
    holder=$(_release_apt_holder)
    printf 'Системное обновление APT (%s) ещё выполняется — ожидаем освобождения (до 10 мин).\n' "$holder" >&2
    while release_apt_is_busy; do
        if declare -F ui_install_checkpoint >/dev/null; then ui_install_checkpoint || return; fi
        elapsed=$((SECONDS - start))
        if (( SECONDS >= deadline )); then
            release_error 'APT всё ещё занят системным обновлением. Подождите 1–2 минуты и повторите.'
            return 1
        fi
        holder=$(_release_apt_holder)
        if [[ -t 2 ]]; then
            printf '\r\033[K  ⏳ Ждём завершения %s [%02d:%02d / 10:00]…' \
                "$holder" "$((elapsed / 60))" "$((elapsed % 60))" >&2
        elif (( elapsed - last_log >= 15 )); then
            last_log=$elapsed
            printf '  … ждём %s (%d с)\n' "$holder" "$elapsed" >&2
        fi
        sleep 2 || return 1
    done
    if [[ -t 2 ]]; then printf '\r\033[K' >&2; fi
    printf 'Системное обновление завершено, APT свободен. Продолжаю установку.\n' >&2
}

release_repair_dpkg() {
    local updates=${RELEASE_DPKG_UPDATES:-/var/lib/dpkg/updates}
    [[ ( -n ${RELEASE_DPKG_UPDATES:-} || ${EUID:-$(id -u)} -eq 0 ) && -d $updates ]] &&
        command -v dpkg >/dev/null || return 0
    [[ -n $(find "$updates" -maxdepth 1 -name '[0-9]*' -print -quit 2>/dev/null) ]] || return 0
    release_wait_for_apt || return 1
    [[ -n $(find "$updates" -maxdepth 1 -name '[0-9]*' -print -quit 2>/dev/null) ]] || return 0
    printf 'Завершаю прерванную настройку пакетов dpkg…\n' >&2
    DEBIAN_FRONTEND=noninteractive dpkg --force-confdef --force-confold --configure -a 9<&- || {
        release_error 'Не удалось завершить прерванную настройку dpkg.'
        return 1
    }
}

release_acquire_lock() {
    local -a options=(-xn)
    if [[ ! -e "$RELEASE_LOCK" && ! -L "$RELEASE_LOCK" ]]; then
        (umask 077; set -o noclobber; : > "$RELEASE_LOCK") 2>/dev/null || :
    fi
    if ! [[ -f "$RELEASE_LOCK" && -O "$RELEASE_LOCK" && ! -L "$RELEASE_LOCK" ]]; then
        release_error "Небезопасный файл блокировки $RELEASE_LOCK."
        return 1
    fi
    exec 9<"$RELEASE_LOCK" || return 1
    if [[ ${1:-} == wait ]]; then
        options=(-x)
    elif [[ -n ${UI_MENU_SESSION_ID:-} ]]; then
        options=(-x -w 2)
    fi
    if ! flock "${options[@]}" 9; then
        exec 9<&-
        release_error 'Другая операция ещё выполняется.'
        return 1
    fi
    : > /proc/self/fd/9 || return 1
    RELEASE_LOCK_TRACKING=yes
}

# These records survive shell boundaries, including an exec into a newer release.
# If a worker is interrupted before it is joined, its inherited flock stays valid.
release_worker_record() {
    printf '%s\n' "$1" >> /proc/self/fd/9
}

release_finish_lock() {
    local status=$1
    [[ ${RELEASE_LOCK_TRACKING:-no} == yes ]] || return 0
    if (( status == 125 )); then return 0; fi
    if (( status >= 128 )) && ! [[ $status == 130 && -s ${UI_INSTALL_CANCEL_FILE:-} ]]; then return 0; fi
    if [[ -s /proc/self/fd/9 ]] && ! awk '
        $0 == "start" { active++; next }
        $0 == "done" && active > 0 { active--; next }
        { invalid = 1 }
        END { exit (invalid || active != 0) }
    ' /proc/self/fd/9; then return 0; fi
    flock -u 9
}

release_run_locked() (
    local status=0
    trap 'release_finish_lock "$status"' EXIT
    trap 'status=129; exit 129' HUP
    trap 'status=130; exit 130' INT
    trap 'status=143; exit 143' TERM
    ( "$@" ) || status=$?
    return "$status"
)

release_is_repository() {
    [[ "$1" =~ ^[[:alnum:]][[:alnum:]-]*/[[:alnum:]_.-]+$ && "${1##*/}" != . && "${1##*/}" != .. ]]
}

release_is_version() {
    [[ "$1" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]
}

release_check_inputs() {
    release_is_repository "$1" || {
        release_error 'Укажите публичный репозиторий в формате OWNER/REPO.'
        return 1
    }
    if [[ -n "$2" ]] && { [[ "$2" != v* ]] || ! release_is_version "${2#v}"; }; then
        release_error 'Укажите тег стабильного релиза в формате v1.2.3.'
        return 1
    fi
}

release_create_stage() {
    if [[ -L "$RELEASE_ROOT" || -L "$RELEASE_ROOT/releases" ]]; then
        release_error 'Каталог релизов не должен быть симлинком.'
        return 1
    fi
    install -d -m 0755 -- "$RELEASE_ROOT" "$RELEASE_ROOT/releases" || return 1
    mktemp -d "$RELEASE_ROOT/.stage.XXXXXXXX"
}

release_payload_permissions() {
    # The command and its bundled libraries are probed before sudo by remna-ssh.
    # A release contains public sources; the private staging parent stays 0700.
    chmod -R u=rwX,go=rX -- "$1"
}

release_validate() {
    local payload=$1 expected=${2:-} version
    if ! [[ -x "$payload/remna-node-setup" && -f "$payload/install.sh" &&
            -d "$payload/lib" && -f "$payload/versions.json" ]]; then
        release_error 'В комплекте отсутствуют необходимые файлы.'
        return 1
    fi
    version=$(jq -er '.version | strings' "$payload/versions.json") || return 1
    if ! release_is_version "$version" || [[ -n "$expected" && "$version" != "$expected" ]]; then
        release_error 'Версия комплекта не совпадает с тегом релиза.'
        return 1
    fi
    "$payload/remna-node-setup" --self-test >&2 || {
        release_error 'Новый комплект не прошёл самопроверку.'
        return 1
    }
    printf '%s\n' "$version"
}

release_curl() {
    curl --disable --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
        --connect-timeout 10 --max-time 120 "$@"
}

release_install_client() (
    local directory=$1 stage checksum filename extra
    local assets="https://github.com/$RELEASE_DEFAULT_REPOSITORY/releases/latest/download"
    mkdir -p -- "$directory" || return 1
    stage=$(mktemp -d "$directory/.remna-ssh.XXXXXXXX") || return 1
    trap 'rm -rf -- "$stage"' EXIT

    release_curl -o "$stage/remna-ssh" "$assets/remna-ssh" || return 1
    release_curl -o "$stage/remna-ssh.sha256" "$assets/remna-ssh.sha256" || return 1
    read -r checksum filename extra < "$stage/remna-ssh.sha256" || return 1
    if ! [[ "$checksum" =~ ^[a-f0-9]{64}$ && "$filename" == remna-ssh && -z "$extra" ]]; then
        release_error 'В релизе отсутствует корректная сумма SHA-256 для remna-ssh.'
        return 1
    fi
    (
        cd -- "$stage" || exit 1
        printf '%s  remna-ssh\n' "$checksum" > checksum
        if command -v sha256sum >/dev/null; then
            sha256sum -c checksum
        else
            shasum -a 256 -c checksum
        fi
    ) || return 1

    if [[ -d "$directory/remna-ssh" ]]; then
        release_error "Каталог $directory/remna-ssh занимает место файла помощника."
        return 1
    fi
    chmod 0755 "$stage/remna-ssh" || return 1
    mv -f -- "$stage/remna-ssh" "$directory/remna-ssh" || return 1
    if [[ ! -e "$directory/rns" && ! -L "$directory/rns" ]]; then
        ln -s remna-ssh "$directory/rns" || return 1
    fi
    if [[ "$directory/rns" -ef "$directory/remna-ssh" ]]; then
        printf 'Помощник установлен. Команда запуска: %s (коротко: rns)\n' "$directory/remna-ssh"
    else
        printf 'Имя %s/rns занято. Помощник установлен как %s/remna-ssh.\n' "$directory" "$directory"
    fi
)

release_check_latest_version() {
    local candidate=$1 current version
    current=$(release_get_optional_link "$RELEASE_ROOT/current") || return 1
    [[ -n $current ]] || return 0
    # The installer names each release directory after its version. This still
    # works if the active copy lost versions.json and needs a verified reinstall.
    version=${current##*/}
    version=${version%%-*}
    if ! release_is_version "$version"; then
        version=$(jq -er '.version | strings' "$current/versions.json") || return 1
        release_is_version "$version" || return 1
    fi
    if dpkg --compare-versions "$candidate" lt "$version"; then
        release_error "В GitHub найдена версия $candidate, а установлена $version. Для возврата используйте rollback tool."
    fi
}

release_fetch() {
    local repository=$1 requested_tag=$2 stage=$3 mode=${4:-install} endpoint tag digest content installed
    local metadata_timeout=120
    if [[ $mode == if-newer ]]; then metadata_timeout=15; fi
    release_check_inputs "$repository" "$requested_tag" || return 1
    endpoint="https://api.github.com/repos/$repository/releases"
    if [[ -n "$requested_tag" ]]; then
        endpoint+="/tags/$requested_tag"
    else
        endpoint+=/latest
    fi

    release_curl -H 'Accept: application/vnd.github+json' -o "$stage/release.json" --max-time "$metadata_timeout" "$endpoint" || {
        release_error 'Не удалось получить метаданные публичного релиза GitHub.'
        return 1
    }
    tag=$(jq -er 'select(.draft == false and .prerelease == false) | .tag_name | strings' "$stage/release.json") || return 1
    release_check_inputs "$repository" "$tag" || return 1
    if [[ -z "$tag" || ( -n "$requested_tag" && "$requested_tag" != "$tag" ) ]]; then
        release_error 'Ответ GitHub не соответствует запрошенному тегу.'
        return 1
    fi
    if [[ "$mode" == if-newer && "$RELEASE_COMMAND" -ef "$RELEASE_ROOT/current/remna-node-setup" ]]; then
        installed=$("$RELEASE_COMMAND" --version 2>/dev/null) || installed=''
        if release_is_version "$installed" && dpkg --compare-versions "$installed" ge "${tag#v}" &&
           "$RELEASE_COMMAND" --self-test >/dev/null 2>&1; then
            # No staged payload. Keep both active and rollback links untouched.
            return 0
        fi
    fi
    if [[ -z "$requested_tag" ]]; then release_check_latest_version "${tag#v}" || return 1; fi
    digest=$(jq -er --arg name "$RELEASE_ARCHIVE" '
        [.assets[] | select(.name == $name)] | select(length == 1)
        | .[0].digest | strings | select(test("^sha256:[0-9a-f]{64}$"))
    ' "$stage/release.json") || {
        release_error 'В релизе отсутствует архив с проверяемой суммой SHA-256.'
        return 1
    }

    release_curl -o "$stage/$RELEASE_ARCHIVE" \
        "https://github.com/$repository/releases/download/$tag/$RELEASE_ARCHIVE" || return 1
    (
        cd -- "$stage" || exit 1
        printf '%s  %s\n' "${digest#sha256:}" "$RELEASE_ARCHIVE" | sha256sum -c -
    ) || {
        release_error 'Контрольная сумма архива не совпала.'
        return 1
    }

    # Пропускаем только обычные файлы и каталоги. GNU tar также отклоняет выход через ../.
    tar --quoting-style=escape -tvzf "$stage/$RELEASE_ARCHIVE" > "$stage/files" || return 1
    if ! awk 'substr($0, 1, 1) !~ /^[-d]$/ {exit 1} END {if (NR == 0) exit 1}' "$stage/files"; then
        release_error 'В архиве есть недопустимые типы файлов.'
        return 1
    fi
    install -d -m 0755 -- "$stage/payload" || return 1
    tar --no-same-owner --no-same-permissions --keep-old-files -xzf "$stage/$RELEASE_ARCHIVE" -C "$stage/payload" || return 1
    release_payload_permissions "$stage/payload" || return 1
    content=$(release_validate "$stage/payload" "${tag#v}") || return 1
    printf '%s\n' "$digest" > "$stage/payload/.archive-digest" || return 1
    printf '%s\n' "$content" > "$stage/version"
}

release_prepare_local() {
    local source=$1 stage=$2 version
    local -a payload_files=(remna-node-setup install.sh versions.json lib)
    if [[ -d "$source/templates" ]]; then
        payload_files+=(templates)
    fi
    install -d -m 0755 -- "$stage/payload" || return 1
    (
        cd -- "$source" || exit 1
        if [[ -n "$(find "${payload_files[@]}" -type l -print -quit)" ]]; then
            release_error 'Симлинки в исходных файлах не поддерживаются.'
            exit 1
        fi
        cp -R -- "${payload_files[@]}" "$stage/payload/"
    ) || return 1
    release_payload_permissions "$stage/payload" || return 1
    version=$(release_validate "$stage/payload") || return 1
    printf '%s-local.%s\n' "$version" "${stage##*.}" > "$stage/version"
}

release_read_link() {
    local link=$1 target id
    [[ -L "$link" ]] || return 1
    target=$(readlink -- "$link") || return 1
    if [[ $target == releases/* ]]; then target="$RELEASE_ROOT/$target"; fi
    id=${target#"$RELEASE_ROOT/releases/"}
    if ! [[ "$target" == "$RELEASE_ROOT/releases/"* && "$id" =~ ^[0-9][0-9A-Za-z.-]+$ && ! -L "$target" ]]; then
        release_error "Некорректная ссылка релиза $link."
        return 1
    fi
    if [[ ! -d "$target" ]]; then
        if [[ ${2-} == optional && ! -e "$target" ]]; then return 0; fi
        release_error "Каталог релиза $target недоступен."
        return 1
    fi
    printf '%s\n' "$target"
}

release_get_optional_link() {
    if [[ -e "$1" || -L "$1" ]]; then
        release_read_link "$1" optional
    fi
}

release_set_link() (
    local link=$1 target=$2 temporary
    if [[ -z "$target" ]]; then
        rm -f -- "$link"
        return
    fi
    temporary=$(mktemp -d "$RELEASE_ROOT/.link.XXXXXXXX") || return 1
    trap 'rm -rf -- "$temporary"' EXIT
    ln -s -- "$target" "$temporary/link" || return 1
    mv -Tf -- "$temporary/link" "$link"
)

release_guard_units() {
    local unit=remna-node-setup-guard suffix file source changed=no
    [[ $RELEASE_ROOT == /opt/remna-node-setup ]] || return 0
    source=$RELEASE_ROOT/current/lib
    for suffix in service timer; do
        file=/etc/systemd/system/$unit.$suffix
        if [[ -L $file ]] || { [[ -e $file ]] && ! grep -Fxq '# Managed by remna-node-setup' "$file"; }; then
            release_error "Сторонний файл $file оставлен без изменений."
            return 1
        fi
    done
    if [[ ! -f $source/$unit.timer ]]; then
        if [[ -f /etc/systemd/system/$unit.timer ]]; then
            systemctl disable --now "$unit.timer" &&
                rm -f -- "/etc/systemd/system/$unit.timer" "/etc/systemd/system/$unit.service" &&
                systemctl daemon-reload || return 1
        fi
        return 0
    fi
    for suffix in service timer; do
        file=/etc/systemd/system/$unit.$suffix
        if ! cmp -s -- "$source/$unit.$suffix" "$file"; then
            install -m 0644 -- "$source/$unit.$suffix" "$file" || return 1
            changed=yes
        fi
    done
    if [[ $changed == yes ]]; then systemctl daemon-reload || return 1; fi
    systemctl enable --now "$unit.timer"
}

release_doctor_unit() {
    local unit=remna-node-setup-doctor.service file source
    [[ $RELEASE_ROOT == /opt/remna-node-setup ]] || return 0
    release_guard_units || return 1
    file=/etc/systemd/system/$unit
    source=$RELEASE_ROOT/current/lib/$unit
    if [[ -e $file || -L $file ]]; then
        if [[ -L $file || ! -f $file ]] || ! grep -Fxq '# Managed by remna-node-setup' "$file"; then
            release_error "Сторонняя служба $file оставлена без изменений."
            return 1
        fi
    fi
    if [[ ! -f $source ]]; then
        # Older releases do not support doctor --json.
        if [[ -f $file ]]; then
            systemctl disable "$unit" && rm -f -- "$file" && systemctl daemon-reload || return 1
        fi
        return 0
    fi
    if ! cmp -s -- "$source" "$file"; then
        install -m 0644 -- "$source" "$file" && systemctl daemon-reload || return 1
    fi
    systemctl is-enabled --quiet "$unit" || systemctl enable "$unit"
}

release_switch() {
    local selected=$1 current="$RELEASE_ROOT/current" previous="$RELEASE_ROOT/previous"
    local current_target previous_target next_previous command_created=no
    local existing_link command_target="$RELEASE_ROOT/current/remna-node-setup"

    current_target=$(release_get_optional_link "$current") || return 1
    previous_target=$(release_get_optional_link "$previous") || return 1
    if [[ -e "$RELEASE_COMMAND" || -L "$RELEASE_COMMAND" ]]; then
        existing_link=$(readlink -- "$RELEASE_COMMAND") || existing_link=''
        if [[ $existing_link != /* ]]; then existing_link="$(dirname -- "$RELEASE_COMMAND")/$existing_link"; fi
        if ! [[ -L "$RELEASE_COMMAND" && "$(realpath -ms -- "$existing_link")" == "$command_target" ]]; then
            release_error "Команда $RELEASE_COMMAND уже занята."
            return 1
        fi
    else
        ln -s -- "$command_target" "$RELEASE_COMMAND" || return 1
        command_created=yes
    fi

    if [[ "$selected" != "$current_target" ]]; then
        next_previous=${current_target:-$previous_target}
        if [[ ${2-} == repair ]]; then next_previous=$previous_target; fi
        if ! release_set_link "$previous" "$next_previous" ||
            ! release_set_link "$current" "$selected" ||
            ! "$RELEASE_COMMAND" --self-test >&2 || ! release_doctor_unit; then
            release_set_link "$current" "$current_target" &&
                release_set_link "$previous" "$previous_target" && release_doctor_unit ||
                printf 'Не удалось восстановить ссылки релиза в %s.\n' "$RELEASE_ROOT" >&2
            if [[ "$command_created" == yes ]]; then
                rm -f -- "$RELEASE_COMMAND"
            fi
            release_error 'Новый выпуск не активирован.'
            return 1
        fi
    else
        "$RELEASE_COMMAND" --self-test >&2 && release_doctor_unit || return 1
    fi
}

release_activate() {
    local stage=$1 id=$2 destination current mode='' payload="$1/payload"
    destination="$RELEASE_ROOT/releases/$id"
    current=$(release_get_optional_link "$RELEASE_ROOT/current") || return 1
    if [[ $current == "$destination-repair."* ]]; then destination=$current; fi
    if [[ -e "$destination" || -L "$destination" ]]; then
        if ! [[ -d "$destination" && ! -L "$destination" &&
                -f "$payload/.archive-digest" && ! -L "$destination/.archive-digest" ]]; then
            release_error 'Путь выпуска занят сторонним файлом.'
            return 1
        fi
        if [[ -e "$destination/.archive-digest" ]] &&
            ! [[ -f "$destination/.archive-digest" &&
                 "$(<"$destination/.archive-digest")" == "$(<"$payload/.archive-digest")" ]]; then
            release_error 'Установленный выпуск с таким тегом отличается от загруженного.'
            return 1
        fi
        if ! diff -qr --no-dereference -- "$payload" "$destination" >/dev/null ||
           ! release_payload_permissions "$destination" ||
           ! release_validate "$destination" "$id" >/dev/null; then
            # The archive has already passed checksum and self-test. Publish a
            # fresh copy before switching; retain the last usable rollback point.
            if [[ $current == "$destination" ]]; then mode=repair; fi
            destination="$RELEASE_ROOT/releases/$id-repair.${stage##*.}"
        fi
    fi
    if [[ ! -d "$destination" ]]; then
        mv -T -- "$payload" "$destination" || return 1
    fi
    release_switch "$destination" "$mode" || return 1
    printf 'Активная версия скрипта %s.\n' "$id"
}

release_usage() {
    cat <<'USAGE'
sudo bash install.sh
sudo bash install.sh OWNER/REPO [vX.Y.Z]
sudo ./install.sh --local
bash install.sh --client
USAGE
}

release_host_platform() (
    local ID='' VERSION_ID=''
    # shellcheck source=/dev/null
    source "$1" || return 1
    case "$ID:$VERSION_ID" in
        ubuntu:24.04) printf '%s\n' 'ubuntu noble' ;;
        ubuntu:26.04) printf '%s\n' 'ubuntu resolute' ;;
        debian:12) printf '%s\n' 'debian bookworm' ;;
        debian:13) printf '%s\n' 'debian trixie' ;;
        *) release_error 'Поддерживаются Ubuntu 24.04 и 26.04, Debian 12 и 13.'; return 1 ;;
    esac
)

release_install_main() (
    local repository="" tag="" mode=install
    case "${1:-}" in
        -h|--help) release_usage; return 0 ;;
        --client)
            [[ $# -eq 1 ]] || { release_usage >&2; return 2; }
            release_install_client "$HOME/.local/bin"
            return
            ;;
        --ensure-latest)
            [[ $# -eq 1 ]] || { release_usage >&2; return 2; }
            mode=if-newer
            repository=$RELEASE_DEFAULT_REPOSITORY
            ;;
        --local) [[ $# -eq 1 && -f ${BASH_SOURCE[0]:-} ]] || { release_usage >&2; return 2; } ;;
        '') [[ $# -eq 0 ]] || { release_usage >&2; return 2; }; repository=$RELEASE_DEFAULT_REPOSITORY ;;
        *)
            if (( $# < 1 || $# > 2 )); then
                release_usage >&2
                return 2
            fi
            repository=$1
            tag=${2:-}
            release_check_inputs "$repository" "$tag" || return 2
            ;;
    esac

    if (( EUID != 0 )); then
        release_error 'Запустите установщик через sudo.'
        return 1
    fi
    release_host_platform /etc/os-release >/dev/null || return 1
    if [[ $mode == install && -z ${UI_MENU_SESSION_ID:-} && ( -t 0 || -t 1 || -t 2 ) &&
          $RELEASE_LOCK == /run/lock/remna-node-setup.lock && -d /var/lib/remna-node-setup ]]; then
        local session_tmp=''
        UI_MENU_SESSION_ID="install.$$"
        if session_tmp=$(mktemp /var/lib/remna-node-setup/.menu-session.XXXXXXXXXX 2>/dev/null); then
            if printf '%s\n' "$UI_MENU_SESSION_ID" > "$session_tmp" 2>/dev/null; then
                mv -fT -- "$session_tmp" /var/lib/remna-node-setup/menu-session 2>/dev/null || rm -f -- "$session_tmp"
            else
                rm -f -- "$session_tmp"
            fi
        fi
    fi
    release_acquire_lock nowait || return 1
    release_run_locked release_install_payload "$repository" "$tag" "$mode"
)

release_install_payload() (
    local repository=$1 tag=$2 mode=$3 stage source pending_repo="" config_dir=/etc/remna-node-setup
    if [[ -s /var/lib/remna-node-setup/pending ]]; then
        if [[ $mode == if-newer && "$RELEASE_COMMAND" -ef "$RELEASE_ROOT/current/remna-node-setup" ]] &&
           "$RELEASE_COMMAND" --self-test >/dev/null 2>&1; then
            return 0
        fi
        release_error 'Сначала подтвердите или отмените ожидающие сетевые изменения.'
        return 1
    fi
    if [[ $mode == if-newer && -f "$config_dir/release-repository" ]]; then
        repository=$(<"$config_dir/release-repository")
        release_check_inputs "$repository" '' || return 1
    fi
    if ! command -v jq >/dev/null || ! command -v curl >/dev/null; then
        release_wait_for_apt || return 1
        release_repair_dpkg || return 1
        apt-get -o APT::Update::Error-Mode=any \
            -o Acquire::AllowInsecureRepositories=false \
            -o Acquire::AllowDowngradeToInsecureRepositories=false \
            -o Acquire::AllowWeakRepositories=false update 9<&- || return 1
        DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 \
            -o DPkg::Options::=--force-confold -o APT::Ignore-Hold=false \
            -o APT::Get::allow-unauthenticated=false -o APT::Get::force-yes=false \
            -o APT::Get::allow-downgrades=false -o APT::Get::allow-change-held-packages=false \
            install -y --no-install-recommends --no-remove jq curl ca-certificates 9<&- || return 1
    fi

    stage=$(release_create_stage) || return 1
    trap 'rm -rf -- "$stage"; if [[ -n "$pending_repo" ]]; then rm -f -- "$pending_repo"; fi' EXIT
    if [[ -n "$repository" ]]; then
        release_fetch "$repository" "$tag" "$stage" "$mode" || return 1
        if [[ $mode != if-newer || ! -f "$config_dir/release-repository" ]]; then
            install -d -m 0700 -- "$config_dir" || return 1
            pending_repo=$(mktemp "$config_dir/.repository.XXXXXXXX") || return 1
            printf '%s\n' "$repository" > "$pending_repo" || return 1
        fi
    else
        source=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || return 1
        release_prepare_local "$source" "$stage" || return 1
    fi
    if [[ $mode != if-newer || -f "$stage/version" ]]; then
        release_activate "$stage" "$(cat "$stage/version")" || return 1
    fi
    if [[ -n "$pending_repo" ]]; then
        mv -Tf -- "$pending_repo" "$config_dir/release-repository" || return 1
    fi
    if [[ $mode == install ]]; then printf 'Меню открывается командой sudo remna-node-setup.\n'; fi
)

if [[ "${BASH_SOURCE[0]:-$0}" == "$0" ]]; then
    set -Eeuo pipefail
    umask 022
    release_install_main "$@"
    if (( $# == 0 )) && [[ -t 0 && -t 1 ]]; then exec "$RELEASE_COMMAND"; fi
fi
