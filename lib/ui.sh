#!/usr/bin/env bash

ui_init() {
    UI_INTERACTIVE=no
    UI_CLEAR=no
    UI_ACCENT=
    UI_OK=
    UI_BOLD=
    UI_MUTED=
    UI_WARN=
    UI_DANGER=
    UI_RESET=
    UI_LOGO='[o]'
    UI_EYE_FRAME='╭─[  ◉  ]─╮'
    UI_VERSION=$(version_get version) || return
    if [[ -t 0 && -t 1 && -t 2 ]]; then
        UI_INTERACTIVE=yes
        if [[ -n ${TERM:-} && $TERM != dumb ]]; then
            UI_CLEAR=yes
            UI_LOGO='╭─[ ◉ ]─╮'
            UI_BOLD=$'\033[1m'
            UI_RESET=$'\033[0m'
            if [[ -z ${NO_COLOR+x} ]]; then
                UI_ACCENT=$'\033[1;96m'
                UI_OK=$'\033[1;92m'
                UI_MUTED=$'\033[2m'
                UI_WARN=$'\033[1;93m'
                UI_DANGER=$'\033[1;91m'
            fi
        fi
    fi
    ui_layout
}

ui_layout() {
    local rows=24 columns=80 measured_rows measured_columns
    if [[ $UI_CLEAR == yes ]] && read -r measured_rows measured_columns < <(stty size 2>/dev/null); then
        if [[ $measured_rows =~ ^[1-9][0-9]*$ ]]; then rows=$measured_rows; fi
        if [[ $measured_columns =~ ^[1-9][0-9]*$ ]]; then columns=$measured_columns; fi
    fi
    UI_COMPACT=no
    if (( columns < 58 || rows < 24 )); then UI_COMPACT=yes; fi
    UI_COLUMNS=$columns
    UI_RULE_WIDTH=$(( columns > 62 ? 58 : columns - 4 ))
}

ui_fit() {
    local value=$1 width=$2
    if (( width < 1 )); then return 0; fi
    if (( ${#value} > width )); then value=${value:0:width-1}…; fi
    printf '%s' "$value"
}

_ui_render_header_box() {
    local eye=$1 title=$2 parent=${3-} line inner_width title_text padding left_pad
    if [[ $UI_CLEAR == yes && $UI_COMPACT != yes ]] && (( UI_RULE_WIDTH >= 42 )); then
        inner_width=$((UI_RULE_WIDTH - 2))
        printf -v line '%*s' "$inner_width" ''
        title_text="REMNA NODE SETUP"
        padding=$((inner_width - ${#eye} - ${#title_text} - ${#UI_VERSION} - 5))
        if (( padding < 1 )); then padding=1; fi
        printf -v left_pad '%*s' "$padding" ''
        printf '  %s╭%s╮%s\n' "$UI_MUTED" "${line// /─}" "$UI_RESET"
        printf '  %s│%s %s%s%s  %s%s%s%s%sv%s%s %s│%s\n' \
            "$UI_MUTED" "$UI_RESET" \
            "${UI_ACCENT:-$UI_BOLD}" "$eye" "$UI_RESET" \
            "$UI_BOLD" "$title_text" "$UI_RESET" "$left_pad" \
            "$UI_MUTED" "$UI_VERSION" "$UI_RESET" \
            "$UI_MUTED" "$UI_RESET"
        printf '  %s╰%s╯%s\n' "$UI_MUTED" "${line// /─}" "$UI_RESET"
    else
        local brand
        brand="$UI_LOGO  REMNA NODE SETUP"
        if (( ${#brand} + ${#UI_VERSION} + 6 > UI_COLUMNS )); then brand='REMNA NODE SETUP'; fi
        brand=$(ui_fit "$brand" "$((UI_COLUMNS - ${#UI_VERSION} - 6))")
        printf '  %s%s%s  %sv%s%s\n' \
            "${UI_ACCENT:-$UI_BOLD}" "$brand" "$UI_RESET" "$UI_MUTED" "$UI_VERSION" "$UI_RESET"
        if (( UI_RULE_WIDTH >= 10 )); then
            printf -v line '%*s' "$UI_RULE_WIDTH" ''
            printf '  %s%s%s\n' "$UI_MUTED" "${line// /─}" "$UI_RESET"
        fi
    fi
    if [[ -n $title ]]; then
        if [[ -n $parent ]] && (( ${#parent} + ${#title} + 3 <= UI_RULE_WIDTH )); then
            printf '  %s%s / %s%s%s\n\n' "$UI_MUTED" "$parent" "$UI_RESET$UI_BOLD" "$title" "$UI_RESET"
        else
            printf '  %s%s%s\n\n' "$UI_BOLD" "$(ui_fit "$title" "$((UI_COLUMNS - 3))")" "$UI_RESET"
        fi
    fi
}

_ui_splash_available() {
    local val
    [[ ${UI_CLEAR:-no} == yes && -z ${NO_COLOR+x} && ${UI_NO_ANIMATION:-no} != yes ]] || return 1
    case "${REMNA_NO_INTRO:-}" in
        1|[yY][eE][sS]|[tT][rR][uU][eE]|[oO][nN]) return 1 ;;
    esac
    for val in "${CI:-}" "${GITHUB_ACTIONS:-}" "${GITLAB_CI:-}" "${JENKINS_URL:-}" \
               "${BUILDKITE:-}" "${CIRCLECI:-}" "${TRAVIS:-}" "${TF_BUILD:-}"; do
        case "$val" in
            ''|0|[fF][aA][lL][sS][eE]|[nN][oO]) ;;
            *) return 1 ;;
        esac
    done
    return 0
}

_ui_splash_eye() {
    printf '\r\033[2K  %s⟨ ◉ %s ⟩%s' "${UI_ACCENT:-$UI_BOLD}" "$1" "$UI_RESET"
}

ui_splash_intro() {
    local frame
    _ui_splash_available || return 0
    for frame in '▰▱▱' '▰▰▱' '▰▰▰'; do
        _ui_splash_eye "$frame"
        if IFS= read -rsn 1 -t 0.25; then break; fi
    done
    printf '\r\033[2K'
}

_ui_menu_screen() {
    local heading=$1 parent=$2 page=$3 intro=$4 status=''
    if [[ $intro == demo ]]; then
        ui_splash_intro
    elif [[ $intro == default ]] && _ui_splash_available; then
        printf '\033[H\033[2J'
        _ui_splash_eye '▰▱▱'
        ui_layout
        _ui_splash_eye '▰▰▱'
        # Keep the eye on screen while reading status. Preserve trailing line breaks.
        status=$(ui_menu_status "$page" && printf '.')
        _ui_splash_eye '▰▰▰'
    fi
    ui_screen "$heading" "$parent"
    if [[ -n $status ]]; then
        printf '%s' "${status%.}"
    else
        ui_menu_status "$page"
    fi
}

ui_screen() {
    local title=${1-} parent=${2-}
    ui_layout
    if [[ $UI_CLEAR == yes ]]; then
        # Redraw the viewport and leave the SSH terminal's scrollback intact.
        printf '\033[H\033[2J'
    else
        printf '\n'
    fi
    _ui_render_header_box "$UI_EYE_FRAME" "$title" "$parent"
}

ui_section() {
    printf '  %s%s%s\n' "${UI_ACCENT:-$UI_BOLD}" "$1" "$UI_RESET"
}

ui_attention() {
    printf '  %s%s%s\n' "${UI_DANGER:-${UI_BOLD:-}}" "$1" "${UI_RESET:-}"
}

ui_network_confirmation() {
    local remaining mode=${1-}
    remaining=$(network_rollback_remaining) || remaining=
    ui_attention '● Сеть ждёт подтверждения SSH'
    if [[ -n ${SSH_MENU_TICKET:-} ]] && network_ssh_ticket_matches "$(pending_id)" "$SSH_MENU_TICKET"; then
        ui_attention 'Enter · проверка новым SSH'
    else
        if [[ $mode != menu ]]; then ui_attention 'Оставьте этот SSH-сеанс открытым.'; fi
        ui_attention 'В новом SSH-сеансе [4] → [3] или'
        ui_attention 'sudo remna-node-setup confirm'
    fi
    case "$remaining" in
        '') ui_attention 'Без подтверждения будет автооткат.' ;;
        0) ui_attention 'Срок истёк. Проверьте состояние сети.' ;;
        *) ui_attention "Автооткат через $((remaining / 60)) мин $((remaining % 60)) с." ;;
    esac
}

ui_progress_bar() {
    local completed=$1 current=$2 total=$3 width filled completed_bar remaining_bar
    width=$(( UI_RULE_WIDTH > 48 ? 36 : UI_RULE_WIDTH - 9 ))
    if (( width >= 4 )); then
        filled=$(( width * completed / total ))
        printf -v completed_bar '%*s' "$filled" ''
        printf -v remaining_bar '%*s' "$((width - filled))" ''
        printf '  %s%s%s%s%s  ' "${UI_ACCENT:-$UI_BOLD}" "${completed_bar// /━}" \
            "$UI_MUTED" "${remaining_bar// /─}" "$UI_RESET"
    fi
    printf '  %s%s / %s%s\n\n' "${UI_ACCENT:-$UI_BOLD}" "$current" "$total" "$UI_RESET"
}

ui_step() {
    local current=$1 total=$3
    ui_screen "$2" 'Установка'
    ui_progress_bar "$((current - 1))" "$current" "$total"
    ui_install_exit_hint
}

ui_pause() {
    local answer
    if [[ $UI_INTERACTIVE != yes ]]; then return 0; fi
    ui_install_checkpoint || return
    printf '\n  %sEnter — %s%s' "$UI_BOLD" "$1" "$UI_RESET" >&2
    if [[ ${2-} == main || -n ${UI_INSTALL_CANCEL_FILE:-} ]]; then
        printf ' · q + Enter — в главное меню' >&2
    fi
    printf ' ' >&2
    ui_read_line answer || return
    if [[ ${2-} == main && $answer == [qQ] ]]; then return 130; fi
    ui_install_input "$answer"
}

_ui_live_tail() {
    local file=$1 count=${2:-4}
    [[ -s $file ]] || return 0
    tail -n 32 -- "$file" 2>/dev/null | LC_ALL=C awk -v count="$count" '
        {
            gsub(/\033\[[0-9;?]*[A-Za-z]/, "")
            n = split($0, parts, /\r/)
            line = parts[n]
            gsub(/[[:cntrl:]]/, "", line)
            sub(/^[[:space:]]+/, "", line)
            sub(/[[:space:]]+$/, "", line)
            if (length(line) > 0) buf[++total] = line
        }
        END {
            start = total - count + 1
            if (start < 1) start = 1
            for (i = start; i <= total; i++) {
                print buf[i]
            }
        }
    ' 2>/dev/null || :
}

ui_install_exit_hint() {
    if [[ -n ${UI_INSTALL_CANCEL_FILE:-} ]]; then
        info '  q + Enter — в главное меню'
    fi
}

ui_install_tick() {
    local answer
    if [[ -n ${UI_INSTALL_CANCEL_FILE:-} && -t 0 ]] && ui_install_checkpoint; then
        if IFS= read -rs -t 0.25 answer; then ui_install_input "$answer" || :; fi
    else
        sleep 0.25
    fi
}

_ui_worker_running() {
    local worker=$1 own_group=$2 processes
    if [[ $own_group == yes ]]; then
        kill -0 -- "-$worker" 2>/dev/null || return 1
        processes=$(ps -eo pgid=,stat= 2>/dev/null) || return 0
        awk -v group="$worker" '$1 == group && $2 !~ /^Z/ {live = 1} END {exit !live}' <<< "$processes"
        return
    fi
    kill -0 "$worker" 2>/dev/null
}

_ui_stop_worker() {
    local worker=$1 own_group=$2 target=$1 attempt
    if [[ $own_group == yes ]]; then target="-$worker"; fi
    _ui_worker_running "$worker" "$own_group" || return 0
    kill -TERM -- "$target" 2>/dev/null || :
    for ((attempt=0; attempt<50; attempt++)); do
        _ui_worker_running "$worker" "$own_group" || return 0
        sleep 0.1
    done
    kill -KILL -- "$target" 2>/dev/null || :
    for ((attempt=0; attempt<20; attempt++)); do
        _ui_worker_running "$worker" "$own_group" || return 0
        sleep 0.1
    done
    ! _ui_worker_running "$worker" "$own_group"
}

ui_run() {
    local title=$1
    shift
    ui_install_checkpoint || return
    if [[ ${UI_CLEAR:-no} != yes && -z ${UI_INSTALL_CANCEL_FILE:-} ]]; then
        printf '\n  %s\n' "$title"
        "$@"
        return
    fi
    (
        local output pid='' worker_token='' worker_recorded=no own_group=no status=0 mark='✓' mark_color=${UI_OK:-$UI_BOLD}
        local start=$SECONDS elapsed=0 last_elapsed=-1 last='' line limit=16 cancelling=no
        local width=$(( ${UI_COLUMNS:-80} - 1 ))
        output=$(mktemp) || return
        # shellcheck disable=SC2317,SC2329 # Invoked by the EXIT trap below.
        _ui_finish_run() {
            local exit_code=$1
            trap - EXIT
            trap '' INT TERM HUP
            if [[ -n $pid ]]; then
                _ui_stop_worker "$pid" "$own_group" || exit_code=125
                wait "$pid" 2>/dev/null || :
            fi
            rm -f -- "$output"
            exit "$exit_code"
        }
        trap '_ui_finish_run "$?"' EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM
        trap 'exit 129' HUP
        if [[ ${RELEASE_LOCK_TRACKING:-no} == yes ]]; then
            release_worker_record start || return 1
            worker_recorded=yes
            worker_token=${output##*/}
        fi
        if [[ ${UI_INSTALL_BACKGROUND:-no} != yes ]]; then
            own_group=yes
            set -m
        fi
        (
            if [[ $own_group == yes ]]; then set +m; trap - EXIT INT TERM HUP; fi
            UI_INSTALL_WORKER_TOKEN=$worker_token "$@"
        ) </dev/null > "$output" 2>&1 &
        pid=$!
        if [[ $own_group == yes ]]; then set +m; fi
        if [[ ${UI_INSTALL_PROGRESS:-no} == yes || -n ${UI_INSTALL_CANCEL_FILE:-} ]]; then limit=4; fi
        if [[ $UI_CLEAR != yes ]]; then
            printf '  %s\n' "$title"
        fi
        while kill -0 "$pid" 2>/dev/null; do
            elapsed=$((SECONDS - start))
            if [[ $cancelling == no ]] && ! ui_install_checkpoint; then
                cancelling=yes
                last_elapsed=-1
            fi
            if [[ $UI_CLEAR == yes ]] && (( elapsed != last_elapsed )); then
                last_elapsed=$elapsed
                if [[ $cancelling == no ]]; then
                    last=$(_ui_live_tail "$output" 1)
                    printf -v line '  %s [%02d:%02d]%s' "$title" "$((elapsed / 60))" "$((elapsed % 60))" "${last:+ · $last}"
                else
                    line='  Завершаю этап перед возвратом в меню…'
                fi
                # A single physical line also works at the bottom of the SSH terminal.
                printf '\r\033[2K\033[?7l%s%s%s\033[?7h' "$UI_MUTED" "$(ui_fit "$line" "$width")" "$UI_RESET"
            fi
            if [[ ${UI_INSTALL_BACKGROUND:-no} == yes ]]; then sleep .25; else ui_install_tick; fi
        done
        wait "$pid" || status=$?
        if [[ $own_group == yes ]] && ! _ui_stop_worker "$pid" yes; then
            status=125
        fi
        pid=''
        if [[ $worker_recorded == yes ]] && (( status < 128 && status != 125 )); then
            release_worker_record 'done' || return 1
            worker_recorded=no
        fi
        if (( status == 122 )) && [[ -n $worker_token && -s ${UI_INSTALL_CANCEL_FILE:-} ]] &&
           grep -Fxq -- "$worker_token" "$UI_INSTALL_CANCEL_FILE"; then ui_install_checkpoint || status=$?; fi
        elapsed=$((SECONDS - start))
        if (( status != 0 )); then mark='×'; mark_color=${UI_DANGER:-$UI_BOLD}; fi
        last=''
        if [[ $limit == 4 && $status == 0 ]]; then
            last=$(_ui_live_tail "$output" 1)
        fi
        printf -v line '  %s %s (%d с)%s' "$mark" "$title" "$elapsed" "${last:+ · $last}"
        if [[ $UI_CLEAR == yes ]]; then
            printf '\r\033[2K\033[?7l%s%s%s\033[?7h\n' "$mark_color" "$(ui_fit "$line" "$width")" "$UI_RESET"
        else
            printf '%s\n' "$(ui_fit "$line" "$width")"
        fi
        if (( status != 0 )); then
            if [[ $limit == 4 ]]; then
                while IFS= read -r line; do
                    printf '%s\n' "$(ui_fit "$line" "$width")" >&2
                done < <(_ui_live_tail "$output" "$limit")
            else
                tail -n "$limit" -- "$output" >&2
            fi
            return "$status"
        fi
        ui_install_checkpoint
    )
}

ui_install_progress() {
    local completed=$1 total=${#UI_INSTALL_PHASES[@]} current index mark color first last
    if [[ $UI_CLEAR != yes ]]; then return 0; fi
    current=$((completed < total ? completed + 1 : total))
    ui_screen "$UI_INSTALL_TITLE"
    ui_progress_bar "$completed" "$current" "$total"
    first=$((completed > 0 ? completed - 1 : 0))
    last=$((current < total && completed == 0 ? 1 : current - 1))
    for ((index=first; index<=last; index++)); do
        mark='○'
        color=$UI_MUTED
        if (( index < completed )); then
            mark='✓'
            color=${UI_OK:-$UI_BOLD}
        elif (( index == completed )); then
            mark='›'
            color=${UI_ACCENT:-$UI_BOLD}
        fi
        printf '  %s%s%s  %s\n' "$color" "$mark" "$UI_RESET" "$(ui_fit "${UI_INSTALL_PHASES[index]}" "$((UI_COLUMNS - 6))")"
    done
    ui_install_exit_hint
}

ui_install_phase() {
    local title=${UI_INSTALL_PHASES[UI_PROGRESS_DONE]}
    local UI_INSTALL_PROGRESS=yes
    ui_install_checkpoint || return
    if [[ $UI_CLEAR == yes ]]; then
        ui_install_progress "$UI_PROGRESS_DONE"
    else
        title="[$((UI_PROGRESS_DONE + 1))/${#UI_INSTALL_PHASES[@]}] $title"
    fi
    ui_run "$title" "$@" || return
    UI_PROGRESS_DONE=$((UI_PROGRESS_DONE + 1))
}

ui_menu_status() (
    local page=$1 configured='Нода ещё не настроена' address mark='○' color=$UI_MUTED badges=''
    if [[ -s ${PENDING_FILE:-} ]]; then
        ui_network_confirmation menu
        printf '\n'
    elif [[ $page == main ]]; then
        if load_config 2>/dev/null; then
            configured='Настройки ноды сохранены'
            mark='●'
            color=${UI_OK:-$UI_BOLD}
            if valid_port "$NODE_PORT"; then
                address="$NODE_PORT/tcp"
                if [[ -n $NODE_DOMAIN ]]; then address="$NODE_DOMAIN · $address"; fi
                if (( ${#address} + 11 <= UI_RULE_WIDTH )); then configured="Нода · $address"; fi
            fi
            if [[ $UI_COMPACT != yes ]]; then
                if [[ ${ENABLE_SECURITY:-no} == yes ]]; then badges+='UFW '; else badges+='UFW(выкл) '; fi
                if [[ ${ENABLE_TRAFFIC_GUARD:-no} == yes ]]; then badges+='· TG '; fi
                if declare -F psiphon_is_managed >/dev/null && psiphon_is_managed; then
                    badges+='· Psiphon '
                fi
                if [[ ${DISABLE_IPV6:-no} == yes ]]; then badges+='· IPv4-only'; fi
            fi
        elif [[ -s ${CONFIG_DIR:-/etc/remna-node-setup}/host.json ]]; then
            configured='Компоненты настроены · ноды пока нет'
            if declare -F _node_external_inspect >/dev/null && _node_external_inspect; then
                mark='●'
                color=${UI_OK:-$UI_BOLD}
                configured='Внешняя нода'
                if valid_port "${_NODE_EXT_PORT:-}"; then
                    address="${_NODE_EXT_PORT}/tcp"
                    if declare -F _selfsteal_external_detect >/dev/null && _selfsteal_external_detect; then
                        address="$_SELFSTEAL_EXT_DOMAIN · $address"
                    fi
                    if (( ${#address} + 19 <= UI_RULE_WIDTH )); then configured="Внешняя нода · $address"; fi
                fi
            fi
        elif declare -F _node_external_inspect >/dev/null && _node_external_inspect; then
            mark='●'
            color=${UI_OK:-$UI_BOLD}
            configured='Внешняя нода (не в мастере)'
            if valid_port "${_NODE_EXT_PORT:-}"; then
                address="${_NODE_EXT_PORT}/tcp"
                if declare -F _selfsteal_external_detect >/dev/null && _selfsteal_external_detect; then
                    address="$_SELFSTEAL_EXT_DOMAIN · $address"
                fi
                if (( ${#address} + 19 <= UI_RULE_WIDTH )); then configured="Внешняя нода · $address"; fi
            fi
        fi
        if [[ $UI_COMPACT != yes && -z $badges && $mark == '●' ]]; then
            if declare -F security_ufw_active >/dev/null && security_ufw_active 2>/dev/null; then
                badges+='UFW '
            fi
            if declare -F traffic_guard_firewall_active >/dev/null && traffic_guard_firewall_active 2>/dev/null; then
                badges+='· TG '
            fi
            if declare -F _psiphon_existing_install >/dev/null && _psiphon_existing_install 2>/dev/null; then
                badges+='· Psiphon '
            fi
            if [[ -r /proc/sys/net/ipv6/conf/all/disable_ipv6 && $(< /proc/sys/net/ipv6/conf/all/disable_ipv6) == 1 ]]; then
                badges+='· IPv4-only'
            fi
            badges=${badges#· }
        fi
        printf '  %s%s%s  %s%s%s\n' "$color" "$mark" "$UI_RESET" "$UI_BOLD" "$configured" "$UI_RESET"
        if [[ -n $badges ]]; then
            printf '     %s%s%s\n\n' "$UI_MUTED" "$(ui_fit "$badges" "$((UI_COLUMNS - 6))")" "$UI_RESET"
        else
            printf '\n'
        fi
    fi
)

ui_menu_key() {
    printf '  %s[%2s]%s %s%s%s\n' "${UI_ACCENT:-$UI_BOLD}" "$1" "$UI_RESET" "$UI_BOLD" \
        "$(ui_fit "$2" "$((UI_COLUMNS - 8))")" "$UI_RESET"
}

ui_preparation() {
    ui_screen 'Подготовка к установке'
    ui_section 'Адрес ноды'
    info '  IP VPS или домен с A-записью на IP.'
    info '  Для self-steal нужен домен.'
    info '  В Cloudflare выберите DNS only.'
    printf '\n'
    ui_section 'Панель Remnawave'
    info '  Ноды → Управление → + → адрес ноды'
    info '  Скопируйте Node Port и Secret Key.'
    printf '\n'
    ui_section 'IP панели для UFW'
    info '  Выполните на VPS панели'
    info '  curl -4fsS https://api.ipify.org'
}

select_selfsteal_server() {
    local current=$1 requested=${2:-} choice default=1
    case "$requested" in
        nginx|caddy) printf '%s\n' "$requested"; return 0 ;;
        '') ;;
        *) fail 'Укажите nginx или caddy.'; return 1 ;;
    esac
    if [[ $UI_INTERACTIVE != yes ]]; then printf '%s\n' "${current:-nginx}"; return 0; fi
    if [[ $current == caddy ]]; then default=2; fi
    printf '    1  Nginx  — сертификат Certbot + изоляция IP (рекомендуется)\n    2  Caddy  — автоматический HTTPS\n' >&2
    while choice=$(prompt '  Веб-сервер →' "$default"); do
        case "$choice" in
            1) printf 'nginx\n'; return 0 ;;
            2) printf 'caddy\n'; return 0 ;;
            *) warn 'Выберите 1 или 2.' ;;
        esac
    done
    return 1
}

MENU_ACTIONS=(
    'main|1|Нода|@node'
    'main|2|Psiphon и Gemini|@psiphon'
    'main|3|Обновления|@updates'
    'main|4|Восстановление|@recovery'
    'node|1|Всё под ключ · полная установка ноды|install'
    'node|2|Установить только ноду (без защиты)|install node-only'
    'node|3|Настроить компоненты|@components'
    'node|4|Проверки и аудит|@diagnostics'
    'node|5|Где взять данные для установки|guide'
    'components|1|Self-steal · Nginx или Caddy (HTTPS)|selfsteal'
    'components|2|Порты, UFW и защита SSH (Fail2Ban)|security'
    'components|3|Сменить порт VPN (например 443)|vpn-port'
    'components|4|Ускорение TCP (BBR и очередь fq)|bbr'
    'components|5|Отключить или включить IPv6|ipv6'
    'components|6|TrafficGuard (защита от сканеров)|update traffic-guard'
    'components|7|Восстановить автозапуск защиты (UFW/TG)|security boot'
    'components|8|Общий TLS-сертификат для self-steal|tls'
    'diagnostics|1|Проверка связи от панели к ноде|preflight'
    'diagnostics|2|Статус ноды и компонентов|status'
    'diagnostics|3|Проверка портов, служб и автозапуска|doctor'
    'diagnostics|4|Живой тест: Gemini, YouTube и Certbot|audit'
    'diagnostics|5|Проверить DNS домена|dns'
    'diagnostics|6|Логи ноды|logs'
    'psiphon|1|Штатная проверка Gemini|psiphon check'
    'psiphon|2|Состояние Psiphon|psiphon status'
    'psiphon|3|Установка и настройка Psiphon|psiphon'
    'psiphon|4|Шаблон Gemini для Remnawave (профиль)|psiphon profile'
    'psiphon|5|Шаблон Psiphon для Gemini и российских сайтов|psiphon profile --ru'
    'recovery|1|Сохранить снимок настроек|backup'
    'recovery|2|Восстановить снимок|restore'
    'recovery|3|Подтвердить сетевые настройки (SSH)|confirm'
    'recovery|4|Откатить сетевые изменения|rollback'
    'updates|1|Актуальные версии (установлено / онлайн)|versions'
    'updates|2|Обновить всё (скрипт + нода + базы + пакеты)|update all'
    'updates|3|Обновить ноду или выбрать версию (Xray/VLESS)|update node'
    'updates|4|Обновить Psiphon (vps-psiphon)|update psiphon'
    'updates|5|Обновить TrafficGuard и список сканеров|update traffic-guard'
    'updates|6|Обновить системные пакеты (Nginx, Certbot...)|update packages'
    'updates|7|Обновить скрипт (remna-node-setup)|update tool'
    'updates|8|Откатить версию скрипта|rollback tool'
    'updates|9|Ночные автообновления (04:00)|auto-updates'
)

ui_enter_menu_screen() {
    local enter_screen leave_screen
    UI_MENU_SCREEN_ENTER=
    UI_MENU_SCREEN_EXIT=
    trap ui_menu_exit EXIT
    if [[ $UI_CLEAR == yes ]]; then
        if ! enter_screen=$(tput smcup 2>/dev/null) || ! leave_screen=$(tput rmcup 2>/dev/null) ||
           [[ -z $enter_screen || -z $leave_screen ]]; then
            case "${TERM:-}" in
                *xterm*|*screen*|*tmux*|*rxvt*|*vt100*|*ansi*|*kitty*|*alacritty*|*foot*|*wezterm*|*ghostty*)
                    enter_screen=$'\033[?1049h'
                    leave_screen=$'\033[?1049l'
                    ;;
                *) enter_screen='' leave_screen='' ;;
            esac
        fi
        if [[ -n $enter_screen && -n $leave_screen ]]; then
            UI_MENU_SCREEN_ENTER=$enter_screen
            UI_MENU_SCREEN_EXIT=$leave_screen
            trap 'exit 130' INT
            trap 'exit 143' TERM
            trap 'exit 129' HUP
            printf '%s' "$enter_screen"
        fi
    fi
}

ui_reenter_menu_screen() {
    if [[ -n ${UI_MENU_SCREEN_ENTER:-} && -z ${UI_MENU_SCREEN_EXIT:-} ]]; then
        if [[ $UI_MENU_SCREEN_ENTER == $'\033[?1049h' ]]; then
            UI_MENU_SCREEN_EXIT=$'\033[?1049l'
        else
            UI_MENU_SCREEN_EXIT=$(tput rmcup 2>/dev/null) || UI_MENU_SCREEN_EXIT=$'\033[?1049l'
        fi
        printf '%s' "$UI_MENU_SCREEN_ENTER"
    fi
}

ui_ensure_scrollable() {
    # Alternate screen buffers drop lines that scroll past the top edge.
    # Switch back to the main screen before printing long copyable output.
    if [[ -n ${UI_MENU_SCREEN_EXIT:-} ]]; then
        printf '%s\n' "$UI_MENU_SCREEN_EXIT"
        if [[ -n ${UI_MENU_SCROLL_FLAG:-} ]]; then
            printf '1\n' > "$UI_MENU_SCROLL_FLAG" 2>/dev/null || :
        fi
        UI_MENU_SCREEN_EXIT=
    fi
}

ui_leave_menu_screen() {
    if [[ -n ${UI_MENU_SCREEN_EXIT:-} ]]; then
        printf '%s' "$UI_MENU_SCREEN_EXIT" || :
        UI_MENU_SCREEN_EXIT=
    fi
}

ui_menu_exit() {
    if [[ -n ${UI_MENU_SCROLL_FLAG:-} ]]; then
        if [[ -s $UI_MENU_SCROLL_FLAG ]]; then UI_MENU_SCREEN_EXIT=; fi
        rm -f -- "$UI_MENU_SCROLL_FLAG" 2>/dev/null || :
        UI_MENU_SCROLL_FLAG=
    fi
    ui_leave_menu_screen
    if ! ui_menu_session_current; then
        # Drop a partially typed line before returning the terminal to the calling shell.
        if [[ -t 0 ]]; then IFS= read -rs -N 65536 -t 0.05 _ || :; fi
        info 'Меню закрыто. Открыт новый сеанс мастера.'
    fi
}

ui_restart_menu() {
    ui_leave_menu_screen
    export REMNA_NO_INTRO=1
    if [[ -n ${SSH_PANEL_PROBE_HOST:-} ]]; then
        if [[ -n ${SSH_PANEL_SOURCE_HOST:-} ]] && "$RELEASE_COMMAND" --supports-panel-source-host >/dev/null 2>&1; then
            exec "$RELEASE_COMMAND" __ssh-menu "$SSH_MENU_TICKET" - "$SSH_PANEL_PROBE_HOST" "$SSH_PANEL_SOURCE_HOST"
        fi
        if "$RELEASE_COMMAND" --supports-panel-probe >/dev/null 2>&1; then
            exec "$RELEASE_COMMAND" __ssh-menu "$SSH_MENU_TICKET" - "$SSH_PANEL_PROBE_HOST"
        fi
        info 'Для автоматической проверки с панели нужен Remna Node Setup 1.1 или новее.'
    fi
    if [[ -n ${SSH_MENU_TICKET:-} ]]; then
        if "$RELEASE_COMMAND" --supports-ssh-menu >/dev/null 2>&1; then
            exec "$RELEASE_COMMAND" __ssh-menu "$SSH_MENU_TICKET"
        fi
        info 'Открываю меню старого выпуска. Сетевые изменения подтверждаются отдельным SSH-сеансом.'
    fi
    exec "$RELEASE_COMMAND"
}

_ui_dispatch_install() (
    local UI_INSTALL_CANCEL_FILE result=0
    UI_INSTALL_CANCEL_FILE=$(mktemp) || return
    trap 'rm -f -- "$UI_INSTALL_CANCEL_FILE"' EXIT
    ui_install_exit_hint
    dispatch "$@" || result=$?
    ui_install_checkpoint || return
    return "$result"
)

show_menu() {
    local intro=${2:-off}
    local page=main back parent title heading choice row section index label action notice=${1-} id snapshots installed_version
    local notice_color=${UI_OK:-$UI_BOLD} result pause_mode
    local -a command=()
    while ui_menu_session_current; do
        ui_reenter_menu_screen
        back=main
        parent='Меню'
        case "$page" in
            main) title='Главное меню'; parent= ;;
            node) title='Нода' ;;
            components) title='Настроить компоненты'; back=node; parent='Нода' ;;
            diagnostics) title='Проверки и аудит'; back=node; parent='Нода' ;;
            psiphon) title='Psiphon и Gemini' ;;
            updates) title='Обновления' ;;
            recovery) title='Восстановление' ;;
        esac
        heading=$title
        if [[ $page == main ]]; then heading=; fi
        _ui_menu_screen "$heading" "$parent" "$page" "$intro"
        intro=off

        local -A labels=() actions=()
        for row in "${MENU_ACTIONS[@]}"; do
            IFS='|' read -r section index label action <<< "$row"
            [[ $section == "$page" ]] || continue
            labels[$index]=$label
            actions[$index]=$action
            ui_menu_key "$index" "$label"
        done
        if [[ $UI_COMPACT != yes ]]; then printf '\n'; fi
        if [[ $page == main ]]; then
            printf '  %s[0] Выйти%s\n' "$UI_MUTED" "$UI_RESET"
        else
            printf '  %s[0] Назад   [q] Выйти%s\n' "$UI_MUTED" "$UI_RESET"
        fi
        if [[ -n $notice ]]; then
            printf '\n  %s%s%s\n' "$notice_color" "$(ui_fit "$notice" "$((UI_COLUMNS - 3))")" "$UI_RESET"
            notice=
        fi
        printf '%s  Номер пункта →%s ' "$UI_BOLD" "$UI_RESET" >&2
        ui_read_line choice || return 0
        choice=${choice#"${choice%%[![:space:]]*}"}
        choice=${choice%"${choice##*[![:space:]]}"}
        if [[ $choice == [qQ] ]]; then return 0; fi
        if [[ $choice == 0 ]]; then
            if [[ $page == main ]]; then return 0; fi
            page=$back
            continue
        fi
        if [[ ! $choice =~ ^[1-9][0-9]*$ ]] || [[ -z ${actions[$choice]+x} ]]; then
            notice='Выберите номер из списка.'
            notice_color=${UI_WARN:-$UI_BOLD}
            continue
        fi

        action=${actions[$choice]}
        case "$action" in
            @*) page=${action#@}; continue ;;
            guide)
                ui_preparation
                ui_pause 'вернуться в меню' || return 0
                continue
                ;;
            'psiphon profile'|'psiphon profile --ru'|logs|doctor|audit)
                ui_ensure_scrollable
                ui_layout
                _ui_render_header_box "$UI_EYE_FRAME" "${labels[$choice]}" "$title"
                ;;
            *) ui_screen "${labels[$choice]}" "$title" ;;
        esac

        read -r -a command <<< "$action"
        if [[ $action == restore ]]; then
            snapshots=$(find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -printf '  %f\n' | sort -r) || return
            if [[ -z $snapshots ]]; then
                info '  Сначала сохраните снимок в пункте [1].'
                ui_pause 'вернуться в меню' || return 0
                continue
            fi
            printf '%s\n' "$snapshots"
            id=$(prompt '  Идентификатор снимка [0 — назад] →') || return 0
            if [[ $id == 0 ]]; then continue; fi
            command+=("$id")
        fi
        result=0
        pause_mode=
        UI_MENU_SCROLL_FLAG=
        if [[ -n ${UI_MENU_SCREEN_EXIT:-} ]] && [[ $action == install || $action == psiphon ]]; then
            UI_MENU_SCROLL_FLAG=$(mktemp) || UI_MENU_SCROLL_FLAG=
        fi
        case "$page:$action" in
            'psiphon:psiphon check'|'psiphon:psiphon status') dispatch "${command[@]}" || result=$? ;;
            node:install|'node:install node-only'|components:*|psiphon:*|'updates:update node')
                pause_mode=main
                _ui_dispatch_install "${command[@]}" || result=$?
                if [[ -n ${UI_MENU_SCROLL_FLAG:-} ]]; then
                    if [[ -s $UI_MENU_SCROLL_FLAG ]]; then UI_MENU_SCREEN_EXIT=; fi
                    rm -f -- "$UI_MENU_SCROLL_FLAG"
                    UI_MENU_SCROLL_FLAG=
                fi
                if (( result == 130 )); then
                    page=main
                    if [[ $action == 'update node' ]]; then
                        notice='Смена версии отменена.'
                    else
                        notice='Установка прервана.'
                    fi
                    notice_color=${UI_MUTED:-$UI_BOLD}
                    continue
                fi
                ;;
            *) dispatch "${command[@]}" || result=$? ;;
        esac
        if [[ -n ${UI_MENU_SCROLL_FLAG:-} ]]; then
            if [[ -s $UI_MENU_SCROLL_FLAG ]]; then UI_MENU_SCREEN_EXIT=; fi
            rm -f -- "$UI_MENU_SCROLL_FLAG"
            UI_MENU_SCROLL_FLAG=
        fi
        ui_menu_session_current || return 0
        if (( result == 0 )); then
            if [[ $action == 'update tool' || $action == 'rollback tool' ]]; then
                ui_restart_menu
                return
            fi
        elif [[ $action != 'psiphon check' ]]; then
            warn 'Команда завершилась с ошибкой.'
        fi
        if [[ -n ${SSH_MENU_TICKET:-} ]] && network_ssh_ticket_matches "$(pending_id)" "$SSH_MENU_TICKET"; then
            result=0
            ui_pause 'проверить SSH' "$pause_mode" || result=$?
            if (( result == 130 )); then page=main; continue; fi
            if (( result != 0 )); then return 0; fi
            return 42
        fi
        result=0
        ui_pause 'вернуться в меню' "$pause_mode" || result=$?
        if (( result == 130 )); then page=main; continue; fi
        if (( result != 0 )); then return 0; fi
        if [[ $action == 'update all' && -x ${RELEASE_COMMAND:-} ]]; then
            installed_version=$("$RELEASE_COMMAND" --version) || return
            if [[ $installed_version != "$UI_VERSION" ]]; then ui_restart_menu; return; fi
        fi
    done
}
