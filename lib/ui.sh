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
        ui_attention 'В новом SSH-сеансе «Откат» → [3] или'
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

MENU_TABS=(
    'start|Старт'
    'modules|Модули'
    'psiphon|Psiphon'
    'checks|Проверки'
    'updates|Обновления'
    'recovery|Откат'
)

MENU_ACTIONS=(
    'start|1|Установить всё под ключ|install|install_hint|Пошаговый мастер: нода (или перенос чужой), защита, заглушка, Psiphon и автообновления.'
    'start|2|Обновить всё на сервере|update all|sub:1 клик|Обновит скрипт, ноду, Psiphon 2.1, списки TrafficGuard и системные пакеты Ubuntu.'
    'start|3|Живая проверка всего сервера|audit|sub:doctor + audit|Проверит порты, службы, DNS, сертификат, прямой YouTube и выход Gemini через Psiphon.'
    'start|4|Памятка новичку (где взять данные)|guide|sub:новичку|Откуда скопировать Node Port, Secret Key и IP панели Remnawave.'
    'modules|1|Нода Remnawave|install node-only|node|Отдельная установка или перенос чужого контейнера remnanode под наше управление.'
    'modules|2|Сайт-заглушка (HTTPS)|selfsteal|selfsteal|Nginx или Caddy + автосертификат Certbot на 127.0.0.1:8443 для маскировки REALITY.'
    'modules|3|Общий сертификат TLS|tls|tls|Раздача одного сертификата на несколько серверов (для БРС / кластера).'
    'modules|4|Фаервол UFW + Fail2Ban|security|security|Закрывает лишние порты, оставляет SSH, панель и VPN; защищает SSH от подбора.'
    'modules|5|Сменить порт VPN|vpn-port|vpnport|Безопасная смена рабочего порта VPN (например 443 → 8443) без обрыва клиентов.'
    'modules|6|TrafficGuard (от сканеров)|update traffic-guard|tg|Блокирует ~2960 известных IP-сканеров в фаерволе, списки обновляются в 05:00.'
    'modules|7|Psiphon 2.1 (TUN)|psiphon|psiphon|Виртуальный канал 10.9.1.2 для Gemini и сайтов РФ без лишнего порта 1080.'
    'modules|8|Ускорение BBR + fq|bbr|bbr|Ускоряет TCP-соединения — VPN работает быстрее и стабильнее на дальних маршрутах.'
    'modules|9|Отключить IPv6|ipv6|ipv6|Переводит сервер на чистый IPv4, убирая утечки и зависания IPv6.'
    'psiphon|1|Установить или сменить страны|psiphon|psiphon|Ставит Psiphon 2.1 (TUN) или меняет список стран (например US,CA,NL,DE,FR,SE,GB).'
    'psiphon|2|Проверить Gemini сейчас|psiphon check|sub:разовый тест|Разовая проверка ответа Gemini через текущий выход Psiphon без смены IP.'
    'psiphon|3|Состояние и активная страна|psiphon status|sub:быстро|Показывает статус службы, таймер, активный регион и результат фоновой проверки.'
    'psiphon|4|Шаблон для панели: Gemini|psiphon profile|sub:JSON|Выводит готовый JSON (outbounds + routing.rules) для обычного профиля Remnawave.'
    'psiphon|5|Шаблон для панели: Gemini + РФ (БРС)|psiphon profile --ru|sub:JSON + RU|Тот же JSON плюс правила отправки российских доменов и IP через Psiphon.'
    'checks|1|Полная диагностика (doctor)|doctor|sub:порты и службы|Проверяет ноду, порты Xray, UFW, TrafficGuard, Psiphon, BBR, IPv6, время и диск.'
    'checks|2|Живой аудит (Gemini · YouTube · TLS)|audit|sub:живой тест|Тестирует реальный выход Psiphon, прямой YouTube и тестовое продление сертификата.'
    'checks|3|Проверка связи панель → нода|preflight|sub:порты снаружи|Проверяет открытость служебного порта ноды и портов VPN со стороны панели.'
    'checks|4|Краткий статус компонентов|status|sub:сводка|Короткая сводка по состоянию всех служб на сервере.'
    'checks|5|Проверить DNS домена|dns|sub:A-запись|Сверяет, что домен действительно направлен на IP этого сервера.'
    'checks|6|Логи ноды|logs|sub:100 строк|Показывает последние 100 строк логов remnanode со скрытием Secret Key.'
    'updates|1|Обновить всё сразу|update all|sub:1 команда|Обновляет скрипт, ноду, Psiphon, списки TrafficGuard и системные пакеты Ubuntu.'
    'updates|2|Актуальные версии (таблица)|versions|sub:таблица|Сверяет установленные и свежие версии всех компонентов и пакетов.'
    'updates|3|Нода (обновить / выбрать версию)|update node|node|Обновляет до latest или закрепляет нужную версию X.Y.Z.'
    'updates|4|Обновить Psiphon|update psiphon|psiphon|Обновляет vps-psiphon до проверенной версии, сохраняя список стран.'
    'updates|5|Обновить TrafficGuard и списки|update traffic-guard|tg|Проверяет версию TrafficGuard и подтягивает свежие списки сканеров.'
    'updates|6|Обновить пакеты Ubuntu (APT)|update packages|sub:Nginx · Docker|Обновляет системные пакеты с безопасным откатом при изменении сети.'
    'updates|7|Обновить сам скрипт|update tool|sub:remna-node-setup|Обновляет мастер управления до последнего релиза и перезапускает меню.'
    'updates|8|Ночные автообновления (04:00)|auto-updates|autoupd|Включает или выключает автоматическое обновление сервера каждую ночь в 04:00.'
    'recovery|1|Сохранить снимок настроек|backup|sub:бэкап|Создаёт резервную копию конфигов, UFW, Nginx и TrafficGuard.'
    'recovery|2|Восстановить из снимка|restore|sub:откат|Откатывает все настройки сервера из выбранного сохранённого снимка.'
    'recovery|3|Подтвердить сеть новым SSH|confirm|sub:confirm|Останавливает 10-минутный автооткат после изменения правил фаервола.'
    'recovery|4|Откатить сетевые изменения|rollback|sub:rollback|Немедленно возвращает прошлые правила фаервола и Fail2Ban.'
    'recovery|5|Восстановить автозапуск UFW / TG|security boot|sub:после ребута|Чинит автозапуск фаервола и TrafficGuard после перезагрузки VPS.'
    'recovery|6|Откатить версию скрипта|rollback tool|sub:прошлый релиз|Переключает remna-node-setup обратно на предыдущий релиз.'
)

_ui_tab_title() {
    local target=$1 row id title
    for row in "${MENU_TABS[@]}"; do
        IFS='|' read -r id title <<< "$row"
        if [[ $id == "$target" ]]; then printf '%s\n' "$title"; return 0; fi
    done
    printf '%s\n' "$target"
}

_ui_tab_step() {
    local current=$1 delta=$2 total=${#MENU_TABS[@]} idx=0 i row id
    for ((i=0; i<total; i++)); do
        IFS='|' read -r id _ <<< "${MENU_TABS[i]}"
        if [[ $id == "$current" ]]; then idx=$i; break; fi
    done
    idx=$(( (idx + delta + total) % total ))
    IFS='|' read -r id _ <<< "${MENU_TABS[idx]}"
    printf '%s\n' "$id"
}

_ui_tui_collect_state() (
    local sum_dot='○' sum_kind='warn' sum_title='Сервер ещё не настроен'
    local sum_sub='Начните с [1] «Установить всё под ключ»'
    local b_node='○ не стоит' k_node='muted' c_node='○ нет'
    local b_self='○ нет' k_self='muted' c_self='○ нет'
    local b_tls='○ свой' k_tls='muted'
    local b_sec='○ выкл' k_sec='muted' c_sec='○ выкл'
    local b_vpn='—' k_vpn='muted'
    local b_tg='○ выкл' k_tg='muted' c_tg='○ выкл'
    local b_psi='○ нет' k_psi='muted' c_psi='○ нет'
    local b_bbr='○ выкл' k_bbr='muted'
    local b_ipv6='○ IPv6 вкл' k_ipv6='muted'
    local b_auto='○ выкл' k_auto='muted' c_auto='○ выкл'
    local b_inst='начать отсюда' k_inst='warn'
    local has_cfg=no node_ver='' psi_ver='' psi_reg='' tg_ver='' ext_dom=''

    if load_config 2>/dev/null; then
        has_cfg=yes
        if [[ -n ${NODE_DIR:-} ]] && declare -F _node_owned_config >/dev/null && _node_owned_config; then
            local nimg
            nimg=$(jq -er '.services.remnanode.image // empty' "$NODE_DIR/compose.yaml" 2>/dev/null || :)
            node_ver=$(_node_pinned_image_version "$nimg" 2>/dev/null || :)
        fi
        b_node="● ${node_ver:+${node_ver} · }:${NODE_PORT:-?}"
        c_node="● ${node_ver:-:${NODE_PORT:-?}}"
        k_node='ok'
        sum_dot='●'
        sum_kind='ok'
        sum_title="Нода${NODE_DOMAIN:+ · $NODE_DOMAIN} · ${NODE_PORT:-?}/tcp"
        b_inst='перенастроить'
        k_inst='muted'
    elif declare -F _node_external_inspect >/dev/null && _node_external_inspect; then
        b_node="● внешняя${_NODE_EXT_PORT:+ · :$_NODE_EXT_PORT}"
        c_node='● внешняя'
        k_node='warn'
        sum_dot='●'
        sum_kind='ok'
        if declare -F _selfsteal_external_detect >/dev/null && _selfsteal_external_detect; then
            ext_dom=$_SELFSTEAL_EXT_DOMAIN
        fi
        sum_title="Внешняя нода${ext_dom:+ · $ext_dom}${_NODE_EXT_PORT:+ · $_NODE_EXT_PORT/tcp}"
        b_inst='перенести ноду'
        k_inst='warn'
    elif [[ -s ${CONFIG_DIR:-/etc/remna-node-setup}/host.json ]]; then
        _standalone_load 2>/dev/null || :
        sum_title='Компоненты настроены · ноды пока нет'
    fi

    if [[ -f ${STATE_DIR:-/var/lib/remna-node-setup}/shared-tls/source ]]; then
        local src_dom
        read -r src_dom _ < "$STATE_DIR/shared-tls/source" 2>/dev/null || src_dom=''
        b_tls="● ${src_dom:-общий}"
        k_tls='ok'
        b_self="● общий${src_dom:+ · $src_dom}"
        c_self='● общий TLS'
        k_self='ok'
    elif [[ $has_cfg == yes && ${ENABLE_SELFSTEAL:-no} == yes ]]; then
        b_self="● ${SELFSTEAL_SERVER:-nginx}${NODE_DOMAIN:+ · $NODE_DOMAIN}"
        c_self="● ${SELFSTEAL_SERVER:-nginx}"
        k_self='ok'
    elif declare -F _selfsteal_external_detect >/dev/null && _selfsteal_external_detect; then
        b_self="● ${_SELFSTEAL_EXT_SERVER:-nginx}${_SELFSTEAL_EXT_DOMAIN:+ · $_SELFSTEAL_EXT_DOMAIN}"
        c_self="● ${_SELFSTEAL_EXT_SERVER:-nginx}"
        k_self='ok'
    fi

    if [[ ${ENABLE_SECURITY:-no} == yes ]] ||
       { declare -F security_ufw_active >/dev/null && security_ufw_active 2>/dev/null; }; then
        b_sec='● UFW + SSH'
        c_sec='● UFW'
        k_sec='ok'
    fi
    if [[ -n ${VPN_PORTS:-} ]]; then
        b_vpn=$VPN_PORTS
        k_vpn='ok'
    fi
    if [[ -s ${STATE_DIR:-/var/lib/remna-node-setup}/traffic-guard/version ]]; then
        tg_ver=$(< "$STATE_DIR/traffic-guard/version")
        b_tg="● $tg_ver"
        c_tg="● $tg_ver"
        k_tg='ok'
    elif [[ ${ENABLE_TRAFFIC_GUARD:-no} == yes ]] ||
         { declare -F traffic_guard_firewall_active >/dev/null && traffic_guard_firewall_active 2>/dev/null; }; then
        b_tg='● вкл'
        c_tg='● вкл'
        k_tg='ok'
    fi
    if declare -F psiphon_is_managed >/dev/null && psiphon_is_managed; then
        psi_ver=$(jq -r '.version // "2.1"' "$(_psiphon_marker)" 2>/dev/null || printf '2.1')
        psi_reg=$(_psiphon_env_region 2>/dev/null || :)
        b_psi="● ${psi_ver}${psi_reg:+ · $psi_reg}"
        c_psi=$b_psi
        k_psi='ok'
    elif declare -F _psiphon_existing_install >/dev/null && _psiphon_existing_install 2>/dev/null; then
        b_psi='● внешний'
        c_psi='● внешний'
        k_psi='ok'
    fi
    if [[ ${ENABLE_BBR:-no} == yes ]] ||
       [[ $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || :) == bbr ]]; then
        b_bbr='● bbr + fq'
        k_bbr='ok'
    fi
    if [[ ${DISABLE_IPV6:-no} == yes ]] ||
       [[ -r /proc/sys/net/ipv6/conf/all/disable_ipv6 && $(< /proc/sys/net/ipv6/conf/all/disable_ipv6) == 1 ]]; then
        b_ipv6='● только IPv4'
        k_ipv6='ok'
    fi
    if declare -F auto_update_enabled >/dev/null && auto_update_enabled 2>/dev/null; then
        b_auto='● 04:00'
        c_auto='● 04:00'
        k_auto='ok'
    fi

    if [[ $sum_dot == '●' ]]; then
        local parts=()
        if [[ $k_sec == ok ]]; then parts+=('UFW'); fi
        if [[ $k_tg == ok ]]; then parts+=('TG'); fi
        if [[ $k_psi == ok ]]; then parts+=('Psiphon'); fi
        if [[ $k_ipv6 == ok ]]; then parts+=('IPv4-only'); fi
        if (( ${#parts[@]} )); then
            local joined
            printf -v joined '%s · ' "${parts[@]}"
            sum_sub=${joined% · }
        else
            sum_sub='Базовая установка · откройте «Модули» для настройки защиты'
        fi
    fi

    local pending_json='[]'
    if [[ -s ${PENDING_FILE:-} ]]; then
        local raw_pending
        raw_pending=$(UI_DANGER='' UI_BOLD='' UI_RESET='' ui_network_confirmation menu 2>/dev/null || :)
        if [[ -n $raw_pending ]]; then
            pending_json=$(jq -Rsc 'split("\n") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0))' <<< "$raw_pending")
        fi
    fi

    local tabs_tsv='' actions_tsv='' row
    for row in "${MENU_TABS[@]}"; do tabs_tsv+="$row"$'\n'; done
    for row in "${MENU_ACTIONS[@]}"; do actions_tsv+="$row"$'\n'; done

    jq -n \
        --arg version "${UI_VERSION:-}" \
        --arg tab "$1" \
        --argjson cursor "${2:-0}" \
        --arg notice "${3:-}" \
        --arg notice_kind "${4:-ok}" \
        --argjson pending "$pending_json" \
        --arg sum_dot "$sum_dot" --arg sum_kind "$sum_kind" --arg sum_title "$sum_title" --arg sum_sub "$sum_sub" \
        --arg b_node "$b_node" --arg k_node "$k_node" --arg c_node "$c_node" \
        --arg b_self "$b_self" --arg k_self "$k_self" --arg c_self "$c_self" \
        --arg b_tls "$b_tls" --arg k_tls "$k_tls" \
        --arg b_sec "$b_sec" --arg k_sec "$k_sec" --arg c_sec "$c_sec" \
        --arg b_vpn "$b_vpn" --arg k_vpn "$k_vpn" \
        --arg b_tg "$b_tg" --arg k_tg "$k_tg" --arg c_tg "$c_tg" \
        --arg b_psi "$b_psi" --arg k_psi "$k_psi" --arg c_psi "$c_psi" \
        --arg b_bbr "$b_bbr" --arg k_bbr "$k_bbr" \
        --arg b_ipv6 "$b_ipv6" --arg k_ipv6 "$k_ipv6" \
        --arg b_auto "$b_auto" --arg k_auto "$k_auto" --arg c_auto "$c_auto" \
        --arg b_inst "$b_inst" --arg k_inst "$k_inst" \
        --arg tabs_tsv "$tabs_tsv" --arg actions_tsv "$actions_tsv" '
        {
            node: {badge: $b_node, kind: $k_node},
            selfsteal: {badge: $b_self, kind: $k_self},
            tls: {badge: $b_tls, kind: $k_tls},
            security: {badge: $b_sec, kind: $k_sec},
            vpnport: {badge: $b_vpn, kind: $k_vpn},
            tg: {badge: $b_tg, kind: $k_tg},
            psiphon: {badge: $b_psi, kind: $k_psi},
            bbr: {badge: $b_bbr, kind: $k_bbr},
            ipv6: {badge: $b_ipv6, kind: $k_ipv6},
            autoupd: {badge: $b_auto, kind: $k_auto},
            install_hint: {badge: $b_inst, kind: $k_inst}
        } as $bmap |
        ($actions_tsv | split("\n") | map(select(length > 0) | split("|")) | map({
            tab: .[0], key: .[1], label: .[2], action: .[3], bkey: .[4], tip: (.[5] // "")
        })) as $items |
        {
            version: $version,
            tab: $tab,
            cursor: $cursor,
            notice: $notice,
            notice_kind: $notice_kind,
            pending: $pending,
            summary: {dot: $sum_dot, kind: $sum_kind, title: $sum_title, subtitle: $sum_sub},
            card: [
                [{label:"Нода",value:$c_node,kind:$k_node}, {label:"Заглушка",value:$c_self,kind:$k_self}, {label:"Защита",value:$c_sec,kind:$k_sec}],
                [{label:"TG",value:$c_tg,kind:$k_tg}, {label:"Psiphon",value:$c_psi,kind:$k_psi}, {label:"Автообн.",value:$c_auto,kind:$k_auto}]
            ],
            tabs: ($tabs_tsv | split("\n") | map(select(length > 0) | split("|")) | map(
                .[0] as $tid | {
                    id: $tid,
                    title: .[1],
                    items: ($items | map(select(.tab == $tid)) | map(
                        (if (.bkey | startswith("sub:")) then {badge: (.bkey | ltrimstr("sub:")), kind: "muted"}
                         elif ($bmap[.bkey] != null) then $bmap[.bkey]
                         else {badge: "", kind: "muted"} end) as $b |
                        {key: .key, label: .label, action: .action, badge: $b.badge, badge_kind: $b.kind, tip: .tip}
                    ))
                }
            ))
        }
    '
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
    local page=start cursor=0 title choice row section index label action notice=${1-} id snapshots installed_version
    local notice_kind=ok notice_color=${UI_OK:-$UI_BOLD} result pause_mode
    local -a command=()
    if [[ $intro == demo ]]; then
        ui_splash_intro
        intro=off
    fi
    while ui_menu_session_current; do
        ui_reenter_menu_screen
        title=$(_ui_tab_title "$page")

        if [[ $UI_CLEAR == yes && -r ${PROJECT_DIR:-}/lib/tui-menu.py ]]; then
            local payload_file result_file tui_rc=0 cmd_kind='' res_tab='' res_cur='' res_key=''
            payload_file=$(mktemp) || return 1
            result_file=$(mktemp) || { rm -f -- "$payload_file"; return 1; }
            if [[ $intro == default ]] && _ui_splash_available; then
                printf '\033[H\033[2J'
                _ui_splash_eye '▰▱▱'
                ui_layout
                _ui_splash_eye '▰▰▱'
                if ! _ui_tui_collect_state "$page" "$cursor" "$notice" "$notice_kind" > "$payload_file"; then
                    rm -f -- "$payload_file" "$result_file"
                    return 1
                fi
                _ui_splash_eye '▰▰▰'
                intro=off
            else
                intro=off
                if ! _ui_tui_collect_state "$page" "$cursor" "$notice" "$notice_kind" > "$payload_file"; then
                    rm -f -- "$payload_file" "$result_file"
                    return 1
                fi
            fi
            notice=
            notice_kind=ok
            local tui_pid=''
            # shellcheck disable=SC2317,SC2329 # Invoked by traps while tui-menu.py is active.
            _ui_tui_signal() {
                local sig=$1
                if [[ -n $tui_pid ]]; then
                    kill "-$sig" "$tui_pid" 2>/dev/null || :
                    wait "$tui_pid" 2>/dev/null || :
                fi
                rm -f -- "$payload_file" "$result_file"
                exit $((128 + sig))
            }
            trap '_ui_tui_signal 15' TERM
            trap '_ui_tui_signal 2' INT
            trap '_ui_tui_signal 1' HUP
            python3 -B "$PROJECT_DIR/lib/tui-menu.py" "$payload_file" "$result_file" <&0 &
            tui_pid=$!
            wait "$tui_pid" || tui_rc=$?
            tui_pid=''
            trap 'exit 130' INT
            trap 'exit 143' TERM
            trap 'exit 129' HUP
            if [[ -s $result_file ]]; then
                read -r cmd_kind res_tab res_cur res_key < "$result_file" || :
            fi
            rm -f -- "$payload_file" "$result_file"
            if (( tui_rc >= 128 )); then return "$tui_rc"; fi
            if [[ $cmd_kind != run ]]; then return 0; fi
            page=$res_tab
            cursor=${res_cur:-0}
            choice=$res_key
            title=$(_ui_tab_title "$page")
            local -A labels=() actions=()
            for row in "${MENU_ACTIONS[@]}"; do
                IFS='|' read -r section index label action _ <<< "$row"
                [[ $section == "$page" ]] || continue
                labels[$index]=$label
                actions[$index]=$action
            done
        else
            ui_screen "$title" 'Меню'
            local tab_bar='' tid tlabel
            for row in "${MENU_TABS[@]}"; do
                IFS='|' read -r tid tlabel <<< "$row"
                if [[ $tid == "$page" ]]; then
                    tab_bar+="[▸ $tlabel]  "
                else
                    tab_bar+="$tlabel  "
                fi
            done
            printf '  %s\n\n' "${tab_bar%  }"
            if [[ -s ${PENDING_FILE:-} ]]; then
                ui_network_confirmation menu
                printf '\n'
            elif [[ $page == start ]]; then
                ui_menu_status main
            fi
            local -A labels=() actions=()
            for row in "${MENU_ACTIONS[@]}"; do
                IFS='|' read -r section index label action _ <<< "$row"
                [[ $section == "$page" ]] || continue
                labels[$index]=$label
                actions[$index]=$action
                ui_menu_key "$index" "$label"
            done
            printf '\n  %s[0] Выйти   [< / >] Вкладки%s\n' "$UI_MUTED" "$UI_RESET"
            if [[ -n $notice ]]; then
                printf '\n  %s%s%s\n' "$notice_color" "$(ui_fit "$notice" "$((UI_COLUMNS - 3))")" "$UI_RESET"
                notice=
                notice_kind=ok
            fi
            printf '%s  Номер пункта →%s ' "$UI_BOLD" "$UI_RESET" >&2
            ui_read_line choice || return 0
            choice=${choice#"${choice%%[![:space:]]*}"}
            choice=${choice%"${choice##*[![:space:]]}"}
            case "$choice" in
                q|Q|0) return 0 ;;
                '>'|n|N|tab) page=$(_ui_tab_step "$page" 1); cursor=0; continue ;;
                '<'|p|P) page=$(_ui_tab_step "$page" -1); cursor=0; continue ;;
                t1|start) page=start; cursor=0; continue ;;
                t2|modules) page=modules; cursor=0; continue ;;
                t3|psiphon) page=psiphon; cursor=0; continue ;;
                t4|checks) page=checks; cursor=0; continue ;;
                t5|updates) page=updates; cursor=0; continue ;;
                t6|recovery) page=recovery; cursor=0; continue ;;
            esac
            if [[ ! $choice =~ ^[1-9][0-9]*$ ]] || [[ -z ${actions[$choice]+x} ]]; then
                notice='Выберите номер из списка.'
                notice_kind=warn
                notice_color=${UI_WARN:-$UI_BOLD}
                continue
            fi
        fi

        action=${actions[$choice]}
        case "$action" in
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
        case "$action" in
            'psiphon check'|'psiphon status') dispatch "${command[@]}" || result=$? ;;
            install|'install node-only'|selfsteal|tls|security|vpn-port|bbr|ipv6|'update traffic-guard'|psiphon|'update node')
                pause_mode=main
                _ui_dispatch_install "${command[@]}" || result=$?
                if [[ -n ${UI_MENU_SCROLL_FLAG:-} ]]; then
                    if [[ -s $UI_MENU_SCROLL_FLAG ]]; then UI_MENU_SCREEN_EXIT=; fi
                    rm -f -- "$UI_MENU_SCROLL_FLAG"
                    UI_MENU_SCROLL_FLAG=
                fi
                if (( result == 130 )); then
                    page=start
                    cursor=0
                    if [[ $action == 'update node' ]]; then
                        notice='Смена версии отменена.'
                    else
                        notice='Установка прервана.'
                    fi
                    notice_kind=ok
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
            if (( result == 130 )); then page=start; cursor=0; continue; fi
            if (( result != 0 )); then return 0; fi
            return 42
        fi
        result=0
        ui_pause 'вернуться в меню' "$pause_mode" || result=$?
        if (( result == 130 )); then page=start; cursor=0; continue; fi
        if (( result != 0 )); then return 0; fi
        if [[ $action == 'update all' && -x ${RELEASE_COMMAND:-} ]]; then
            installed_version=$("$RELEASE_COMMAND" --version) || return
            if [[ $installed_version != "$UI_VERSION" ]]; then ui_restart_menu; return; fi
        fi
    done
}
