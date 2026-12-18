#!/usr/bin/env bash

info() { printf '%s\n' "$*"; }
warn() { printf 'Внимание. %s\n' "$*" >&2; }
fail() { printf 'Ошибка. %s\n' "$*" >&2; return 1; }

version_get() {
    jq -er --arg key "$1" '.[$key] | select(type == "string" and length > 0)' "$PROJECT_DIR/versions.json"
}

ensure_host() {
    if [[ $EUID != 0 ]]; then
        fail 'Запустите команду через sudo.'
        return 1
    fi
    release_host_platform /etc/os-release >/dev/null || return 1
    case "$(uname -m)" in
        x86_64|aarch64) ;;
        *) fail 'Поддерживаются amd64 и arm64.'; return 1 ;;
    esac
    if [[ $(cat /proc/1/comm) != systemd ]]; then
        fail 'Для установки нужен VPS с systemd.'
        return 1
    fi
    command -v jq >/dev/null || fail 'Установите jq или запустите install.sh.'
}

active() {
    if systemctl is-active --quiet "$1"; then printf 'yes\n'; else printf 'no\n'; fi
}

enabled() {
    local load_state
    load_state=$(systemctl show -p LoadState --value "$1") || return
    if [[ $load_state != not-found ]] && systemctl is-enabled --quiet "$1"; then
        printf 'yes\n'
    else
        printf 'no\n'
    fi
}

apt_install_missing() {
    local package
    local -a missing=()
    for package in "$@"; do
        if [[ $(dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null) != installed ]]; then
            missing+=("$package")
        fi
    done
    if (( ${#missing[@]} )); then
        apt_install_current "${missing[@]}"
    fi
}

apt_installed_version() {
    local record status=0
    record=$(dpkg-query -W -f='${db:Status-Status}\t${Version}' "$1" 2>/dev/null) || status=$?
    if (( status > 1 )); then
        fail "Не удалось прочитать статус пакета $1."
        return 1
    fi
    if [[ $record == installed$'\t'* ]]; then printf '%s\n' "${record#*$'\t'}"; fi
}

_apt_refresh_indexes() {
    if declare -F release_wait_for_apt >/dev/null; then
        release_wait_for_apt || return 1
    fi
    if declare -F release_repair_dpkg >/dev/null; then
        release_repair_dpkg || return 1
    fi
    apt-get -o DPkg::Lock::Timeout=300 -o APT::Update::Error-Mode=any \
        -o Acquire::AllowInsecureRepositories=false \
        -o Acquire::AllowDowngradeToInsecureRepositories=false \
        -o Acquire::AllowWeakRepositories=false update 9<&- || {
        fail 'Не удалось обновить индексы APT. Проверьте репозитории и повторите.'
        return 1
    }
}

_apt_package_plan() {
    local mode=$1 package installed policy candidate holds metadata
    shift
    holds=$(LC_ALL=C apt-mark showhold) || return 1
    for package in "$@"; do
        if [[ ! $package =~ ^[a-z0-9][a-z0-9+.-]+$ ]]; then
            fail "Некорректное имя пакета APT: $package."
            return 1
        fi
        installed=$(apt_installed_version "$package") || return 1
        if [[ $mode == upgrade && -z $installed ]]; then continue; fi
        policy=$(LC_ALL=C apt-cache policy "$package") || return 1
        candidate=$(awk '$1 == "Candidate:" { print $2; exit }' <<< "$policy") || return 1
        if [[ -z $candidate || $candidate == '(none)' ]]; then
            if [[ $mode == install ]]; then
                fail "В подключённых репозиториях APT нет пакета $package."
                return 1
            fi
            warn "$package: APT не нашёл доступную версию."
            continue
        fi
        if [[ -n $installed ]] && dpkg --compare-versions "$candidate" le "$installed"; then
            if dpkg --compare-versions "$candidate" lt "$installed"; then
                warn "$package: установленная версия новее версии из репозитория."
            elif [[ $mode == install ]]; then
                # APT can designate a locally installed version as the candidate
                # even when it only knows the dpkg status record.
                metadata=$(LC_ALL=C apt-cache show "$package=$candidate") || return 1
                if ! grep -q '^Filename: ' <<< "$metadata"; then
                    fail "APT знает установленный $package, но не находит эту версию в подключённых репозиториях."
                    return 1
                fi
            fi
            continue
        fi
        if awk -F: -v name="$package" '$1 == name { held = 1 } END { exit !held }' <<< "$holds"; then
            if [[ $mode == install ]]; then
                fail "Обновление или установка $package до $candidate заблокированы apt-mark hold."
                return 1
            fi
            warn "$package: пропущен из-за apt-mark hold."
            continue
        fi
        printf '%s\t%s\t%s\n' "$package" "${installed:--}" "$candidate"
    done
}

_apt_run_package_plan() {
    local mode=$1 plan=$2 action=$3 package before candidate extra installed target
    local simulation effects
    local -a selection=() options=()
    [[ -n $plan ]] || return 0
    if [[ $mode == upgrade ]]; then options+=(--only-upgrade); fi
    if [[ $action == simulate ]]; then options+=(--simulate); fi
    while IFS=$'\t' read -r package before candidate extra; do
        if [[ ! $package =~ ^[a-z0-9][a-z0-9+.-]+$ ||
              ! $candidate =~ ^[0-9][a-zA-Z0-9.+:~-]*$ || -n $extra ]]; then
            fail 'Некорректный план обновления APT. Повторите проверку пакетов.'
            return 1
        fi
        installed=$(apt_installed_version "$package") || return 1
        if [[ $installed == "$candidate" ]]; then continue; fi
        if [[ $mode == upgrade && ( -z $installed || $installed != "$before" ) ]] ||
           { [[ -n $installed ]] && dpkg --compare-versions "$candidate" lt "$installed"; }; then
            fail "Версия пакета $package изменилась. Повторите проверку пакетов."
            return 1
        fi
        selection+=("$package=$candidate")
    done <<< "$plan"
    if (( ${#selection[@]} == 0 )); then return 0; fi

    # Keep existing dpkg conffiles. Dependencies may be added, but APT must
    # reject removals, downgrades, untrusted downloads, and held-package changes.
    local -a apt_args=(
        -o DPkg::Lock::Timeout=300
        -o DPkg::Options::=--force-confold -o APT::Ignore-Hold=false
        -o APT::Get::allow-change-held-packages=false -o APT::Get::allow-downgrades=false
        -o APT::Get::allow-unauthenticated=false -o APT::Get::force-yes=false
        install -y --no-install-recommends --no-remove "${options[@]}" "${selection[@]}"
    )
    if [[ $action == simulate ]]; then
        if ! simulation=$(LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get "${apt_args[@]}" 9<&-); then
            if [[ -n $simulation ]]; then printf '%s\n' "$simulation" >&2; fi
            fail 'APT не смог рассчитать изменения пакетов.'
            return 1
        fi
        effects=$(awk '
            $1 == "Remv" || $1 == "Purg" { invalid = 1 }
            $1 == "Inst" {
                if ($2 !~ /^[a-z0-9][a-z0-9+.-]+(:[a-z0-9-]+)?$/) { invalid = 1; next }
                name = $2
                sub(/:.*/, "", name)
                if (!seen[name]++) ordered[++count] = name
            }
            END {
                if (invalid) exit 1
                for (i = 1; i <= count; ++i) print ordered[i]
            }
        ' <<< "$simulation") || {
            fail 'APT вернул непонятный план изменения пакетов.'
            return 1
        }
        for target in "${selection[@]}"; do
            package=${target%%=*}
            if ! grep -Fxq -- "$package" <<< "$effects"; then
                fail "APT не подтвердил изменение $package. Повторите проверку пакетов."
                return 1
            fi
        done
        printf '%s\n' "$effects"
        return 0
    fi
    if declare -F release_repair_dpkg >/dev/null; then
        release_repair_dpkg || return 1
    fi
    DEBIAN_FRONTEND=noninteractive apt-get "${apt_args[@]}" 9<&- || {
        fail 'APT не завершил установку выбранных пакетов.'
        return 1
    }
    for target in "${selection[@]}"; do
        package=${target%%=*}
        candidate=${target#*=}
        installed=$(apt_installed_version "$package") || return 1
        if [[ -z $installed ]] || ! dpkg --compare-versions "$installed" ge "$candidate"; then
            fail "Не удалось подтвердить установленную версию $package."
            return 1
        fi
    done
}

apt_install_current() {
    local plan
    (( $# )) || return 0
    _apt_refresh_indexes || return 1
    plan=$(_apt_package_plan install "$@") || return 1
    _apt_run_package_plan install "$plan" apply
}

apt_upgrade_installed_preview() {
    (( $# )) || return 0
    _apt_refresh_indexes >&2 || return 1
    _apt_package_plan upgrade "$@"
}

apt_upgrade_installed_apply() {
    _apt_run_package_plan upgrade "$1" apply
}

apt_upgrade_installed_effects() {
    _apt_run_package_plan upgrade "$1" simulate
}

normalize_ips() {
    python3 - "$1" "${2:-address}" <<'PY'
import ipaddress
import sys

items = []
try:
    for entry in sys.argv[1].replace(",", " ").split():
        if "%" in entry:
            raise ValueError()
        address = ipaddress.ip_network(entry, strict=True) if sys.argv[2] == "network" and "/" in entry else ipaddress.ip_address(entry)
        if address.is_unspecified or address.is_loopback or address.is_multicast or address.is_link_local or getattr(address, "prefixlen", 1) == 0:
            raise ValueError()
        items.append(str(address))
except ValueError:
    print("Введите отдельные IP-адреса или сети подходящего формата.", file=sys.stderr)
    sys.exit(1)
print(" ".join(dict.fromkeys(items)))
PY
}

valid_port() {
    [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 65535 ))
}

valid_domain() {
    [[ $1 != .* && $1 != *. && $1 != *..* && ${#1} -le 253 && $1 == *.* ]] || return 1
    [[ $1 =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$ ]]
}

ui_process_start() {
    local stat
    local -a fields
    [[ $1 =~ ^[0-9]+$ && -r /proc/$1/stat ]] || return 1
    IFS= read -r stat 2>/dev/null < "/proc/$1/stat" || return 1
    read -r -a fields <<< "${stat##*) }"
    [[ ${fields[19]:-} =~ ^[0-9]+$ && ${fields[0]} != Z && ${fields[0]} != X ]] || return 1
    printf '%s\n' "${fields[19]}"
}

ui_menu_session_begin() {
    local transport=${1:-} pid=$BASHPID pending boot start owner old_boot born order
    UI_MENU_SESSION_PATH=$STATE_DIR/menu-session
    # exec after a tool update keeps the same PID and the original session.
    if [[ ${UI_MENU_SESSION_ID:-} == "$pid."* ]]; then return 0; fi
    IFS= read -r boot < /proc/sys/kernel/random/boot_id || return
    start=$(ui_process_start "$pid") || return
    UI_MENU_SESSION_ID=$pid.$boot.$start.${transport:-$start}
    export UI_MENU_SESSION_ID UI_MENU_SESSION_PATH
    {
        flock -x 8 || return 1
        # A slow update from an earlier SSH login may finish after a later login opened its menu.
        if [[ $transport =~ ^[0-9]+$ && -f $UI_MENU_SESSION_PATH ]] &&
            IFS=. read -r owner old_boot born order < "$UI_MENU_SESSION_PATH" &&
            [[ $boot == "$old_boot" && $order =~ ^[0-9]+$ ]] && (( order > transport )) &&
            [[ $(ui_process_start "$owner") == "$born" ]]; then
            return 0
        fi
        pending=$(mktemp "$STATE_DIR/.menu-session.XXXXXXXXXX") || return
        if ! printf '%s\n' "$UI_MENU_SESSION_ID" > "$pending" || ! mv -fT -- "$pending" "$UI_MENU_SESSION_PATH"; then
            rm -f -- "$pending"
            return 1
        fi
    } 8>> "$STATE_DIR/menu-session.lock"
}

ui_menu_session_current() {
    local current
    [[ -n ${UI_MENU_SESSION_ID:-} ]] || return 0
    [[ -f ${UI_MENU_SESSION_PATH:-} ]] &&
        IFS= read -r current < "$UI_MENU_SESSION_PATH" && [[ $current == "$UI_MENU_SESSION_ID" ]]
}

ui_read_line() {
    if [[ -z ${UI_MENU_SESSION_ID:-} ]]; then IFS= read -r "$1"; return; fi
    local part previous='' status
    while ui_menu_session_current; do
        if IFS= read -r -t 0.25 part; then
            ui_menu_session_current || return 1
            printf -v "$1" '%s' "$previous$part"
            return 0
        else
            status=$?
            (( status > 128 )) || return "$status"
            previous+=$part
        fi
    done
    return 1
}

ui_install_checkpoint() {
    if [[ -n ${UI_INSTALL_CANCEL_FILE:-} && -s $UI_INSTALL_CANCEL_FILE ]]; then
        if [[ -n ${UI_INSTALL_WORKER_TOKEN:-} ]]; then
            # Let ui_run distinguish a completed checkpoint from a worker killed by SIGINT.
            printf '%s\n' "$UI_INSTALL_WORKER_TOKEN" >> "$UI_INSTALL_CANCEL_FILE" || return 1
            return 122
        fi
        return 130
    fi
}

ui_install_input() {
    if [[ -n ${UI_INSTALL_CANCEL_FILE:-} && $1 == [qQ] ]]; then
        printf 'cancel\n' >> "$UI_INSTALL_CANCEL_FILE" || return
        return 130
    fi
}

prompt() {
    local message=$1 default=${2-} answer
    ui_install_checkpoint || return
    if [[ -n $default ]]; then
        printf '%s%s [%s]%s ' "${UI_BOLD:-}" "$message" "$default" "${UI_RESET:-}" >&2
    else
        printf '%s%s%s ' "${UI_BOLD:-}" "$message" "${UI_RESET:-}" >&2
    fi
    ui_read_line answer || return
    ui_install_input "$answer" || return
    printf '%s\n' "${answer:-$default}"
}

yes_no() {
    local answer choices='y/N'
    if [[ $2 == y ]]; then choices='Y/n'; fi
    while answer=$(prompt "$1 [$choices]"); do
        answer=${answer:-$2}
        case "${answer,,}" in
            y|yes) printf 'yes\n'; return 0 ;;
            n|no) printf 'no\n'; return 0 ;;
        esac
        warn 'Введите y или n.'
        if [[ ${UI_INTERACTIVE:-no} != yes ]]; then return 1; fi
    done
    return 1
}

compose_value() {
    local value=${1%$'\r'} key=$2
    local prefix="^[[:blank:]]*(-[[:blank:]]*)?${key}[[:blank:]]*[=:][[:blank:]]*"
    if [[ $value =~ $prefix ]]; then
        value=${value#"${BASH_REMATCH[0]}"}
    fi
    value=${value#"${value%%[![:blank:]]*}"}
    value=${value%"${value##*[![:blank:]]}"}
    if [[ $value == \"*\" || $value == \'*\' ]]; then
        value=${value:1:-1}
    fi
    printf '%s\n' "$value"
}

ssh_context() {
    local value=${SSH_CONNECTION:-}
    local pid=$PPID candidate
    # sudo may discard SSH_CONNECTION. Read only this variable from ancestors.
    while [[ -z $value && $pid =~ ^[0-9]+$ ]] && (( pid > 1 )); do
        if [[ -r /proc/$pid/environ ]]; then
            candidate=$(tr '\0' '\n' < "/proc/$pid/environ" | sed -n 's/^SSH_CONNECTION=//p' | head -n1) || candidate=
            value=$candidate
        fi
        pid=$(awk '$1 == "PPid:" {print $2}' "/proc/$pid/status" 2>/dev/null) || break
    done
    if [[ $value =~ ^[[:xdigit:].:]+\ [0-9]+\ [[:xdigit:].:]+\ [0-9]+$ ]]; then
        printf '%s\n' "$value"
    fi
    return 0
}

_node_version_pattern='(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)'

valid_node_version() {
    [[ $1 =~ ^${_node_version_pattern}$ ]]
}

load_config() {
    local file=$CONFIG_DIR/node.json data
    [[ -r $file ]] || return 1
    data=$(jq -er --arg version_pattern "$_node_version_pattern" '
      if .schema == 1 and (.node_port|type) == "number"
        and ((.ssh_port|type) == "number" or (.ssh_port == null and .security == "no"))
        and ((.security // "yes") | . == "yes" or . == "no")
        and ((.disable_ipv6 // "no") | . == "yes" or . == "no")
        and ((.vpn_ports // "") | type) == "string"
        and (if has("node_version") then
            (.node_version | type == "string" and test("\\A\($version_pattern)\\z"))
          else true end)
      then [.node_domain, .node_port, .panel_ips, (.ssh_port // ""), .admin_ips, .selfsteal, .bbr, .traffic_guard,
            (.selfsteal_server // "caddy"), (.security // "yes"),
            (.vpn_ports // (if .security == "no" then "" else "443/tcp" end)),
            (if has("vpn_ports") then "yes" else "no" end),
            (.node_version // ""),
            (.disable_ipv6 // "no")] | .[]
      else error("unsupported configuration")
      end' "$file") || return
    local fields
    mapfile -t fields <<< "$data"
    [[ ${#fields[@]} == 14 && ${fields[8]} =~ ^(caddy|nginx)$ ]] || return 1
    NODE_DOMAIN=${fields[0]}
    NODE_PORT=${fields[1]}
    PANEL_IPS=${fields[2]}
    SSH_PORT=${fields[3]}
    ADMIN_IPS=${fields[4]}
    ENABLE_SELFSTEAL=${fields[5]}
    ENABLE_BBR=${fields[6]}
    ENABLE_TRAFFIC_GUARD=${fields[7]}
    SELFSTEAL_SERVER=${fields[8]}
    # shellcheck disable=SC2034 # Consumed by the manager and security modules.
    ENABLE_SECURITY=${fields[9]}
    VPN_PORTS=${fields[10]}
    # shellcheck disable=SC2034 # Consumed by security_prompt_vpn_ports.
    VPN_PORTS_SAVED=${fields[11]}
    NODE_VERSION=${fields[12]}
    # shellcheck disable=SC2034 # Consumed by ipv6_apply and selfsteal.
    DISABLE_IPV6=${fields[13]}
}

save_config() {
    local tmp version=${NODE_VERSION:-}
    if [[ -n $version ]] && ! valid_node_version "$version"; then
        fail 'Некорректная закреплённая версия ноды.'
        return 1
    fi
    tmp=$(mktemp "$CONFIG_DIR/.node.XXXXXX") || return
    if ! jq -n --arg domain "$NODE_DOMAIN" --argjson port "$NODE_PORT" \
        --arg panel "$PANEL_IPS" --argjson ssh "${SSH_PORT:-null}" --arg admin "$ADMIN_IPS" \
        --arg selfsteal "$ENABLE_SELFSTEAL" --arg webserver "$SELFSTEAL_SERVER" \
        --arg bbr "$ENABLE_BBR" --arg traffic "$ENABLE_TRAFFIC_GUARD" \
        --arg security "${ENABLE_SECURITY:-yes}" --arg vpn "${VPN_PORTS-443/tcp}" \
        --arg ipv6 "${DISABLE_IPV6:-no}" --arg version "$version" \
        '{schema:1,node_domain:$domain,node_port:$port,panel_ips:$panel,ssh_port:$ssh,admin_ips:$admin,
          selfsteal:$selfsteal,selfsteal_server:$webserver,bbr:$bbr,traffic_guard:$traffic,security:$security,vpn_ports:$vpn,disable_ipv6:$ipv6}
         | if $version != "" then .node_version = $version else . end' > "$tmp"; then
        rm -f -- "$tmp"
        return 1
    fi
    mv -f -- "$tmp" "$CONFIG_DIR/node.json"
}

save_secret() {
    local tmp
    [[ -n ${NEW_NODE_SECRET:-} ]] || return 0
    tmp=$(mktemp "$CONFIG_DIR/.secret.XXXXXX") || return
    if ! printf '%s\n' "$NEW_NODE_SECRET" > "$tmp" || ! mv -f -- "$tmp" "$NODE_SECRET"; then
        rm -f -- "$tmp"
        return 1
    fi
    unset NEW_NODE_SECRET
}

storage_guard() {
    python3 -B "$PROJECT_DIR/lib/storage.py" "${CONFIG_DIR:-/etc/remna-node-setup}" "$@"
}
