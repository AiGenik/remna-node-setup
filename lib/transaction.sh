#!/usr/bin/env bash

SNAPSHOT_CONFIG=("$CONFIG_DIR/node.json" "$CONFIG_DIR/host.json" "$CONFIG_DIR/vpn-port.json" "$NODE_SECRET")
SNAPSHOT_NODE=("$NODE_DIR/compose.yaml" /etc/logrotate.d/remna-node-setup /etc/logrotate.d/remna-node-setup-node)
SNAPSHOT_CADDY=(/etc/caddy/Caddyfile /var/www/remna-node-setup/index.html
    /var/www/remna-node-setup/robots.txt /var/www/remna-node-setup/favicon.svg)
SNAPSHOT_NGINX=("$STATE_DIR/shared-tls" /etc/nginx/conf.d/remna-node-setup.conf /etc/nginx/sites-enabled/default
    /etc/systemd/system/remna-node-setup-certbot.service /etc/systemd/system/remna-node-setup-certbot.timer)
SELFSTEAL_UNITS=(caddy.service nginx.service remna-node-setup-certbot.timer)
SNAPSHOT_NETWORK=(/etc/ufw /etc/default/ufw /etc/fail2ban/jail.d/remna-node-setup.local
    /etc/ipset.conf /etc/systemd/system/antiscan-ipset-restore.service
    /etc/systemd/system/antiscan-move-rules.service "$STATE_DIR/traffic-guard")
SNAPSHOT_BBR=(/etc/sysctl.d/90-remna-node-setup-bbr.conf)
SNAPSHOT_IPV6=(/etc/sysctl.d/91-remna-node-setup-ipv6.conf)
TG_UNITS=(antiscan-ipset-restore.service antiscan-move-rules.service)
ROLLBACK_UNIT=remna-node-setup-rollback
PENDING_FILE=$STATE_DIR/pending
NETWORK_APPLY_LIMIT=480
NETWORK_RESTORE_LIMIT=90

path_snapshot() {
    local dir=$1 path
    shift
    storage_guard backup "$dir" "$@" || return 1
    for path in "$@"; do
        if [[ -e $path || -L $path ]]; then
            mkdir -p -- "$dir/files${path%/*}" || return
            cp -a -- "$path" "$dir/files$path" || return
            printf 'present %s\n' "$path" >> "$dir/paths" || return
        else
            printf 'absent %s\n' "$path" >> "$dir/paths" || return
        fi
    done
}

path_restore() {
    local dir=$1 path backup stage parent
    shift
    for path in "$@"; do
        backup=$dir/files$path
        if [[ -f $dir/paths ]]; then
            if grep -Fxq -- "present $path" "$dir/paths"; then
                [[ -e $backup || -L $backup ]] || { fail "В снимке отсутствует сохранённый файл $path."; return 1; }
            elif ! grep -Fxq -- "absent $path" "$dir/paths"; then
                continue
            fi
        fi
        if [[ ! -e $backup && ! -L $backup ]]; then
            # Earlier releases did not record which paths they inspected.
            # Missing optional files may never have been part of that snapshot.
            if [[ ! -f $dir/paths ]]; then
                case $path in
                    "$STATE_DIR/shared-tls"|"$CONFIG_DIR/host.json"|"$CONFIG_DIR/vpn-port.json"|/etc/nginx/sites-enabled/default|\
                    /var/www/remna-node-setup/robots.txt|/var/www/remna-node-setup/favicon.svg) continue ;;
                esac
            fi
            rm -rf -- "$path" || return
            continue
        fi
        parent=${path%/*}
        mkdir -p -- "$parent" || return
        stage=$(mktemp -d "$parent/.remna-restore.XXXXXX") || return
        if ! cp -a -- "$backup" "$stage/replacement"; then
            rm -rf -- "$stage"
            return 1
        fi
        if [[ ( -d $path && ! -L $path ) || ( -d $stage/replacement && ! -L $stage/replacement ) ]]; then
            if [[ -e $path || -L $path ]] && ! mv -T -- "$path" "$stage/original"; then
                rm -rf -- "$stage"
                return 1
            fi
        fi
        if ! mv -Tf -- "$stage/replacement" "$path"; then
            if [[ -e $stage/original || -L $stage/original ]] && ! mv -T -- "$stage/original" "$path"; then
                fail "Сохранённый перед восстановлением путь находится в $stage/original."
                return 1
            fi
            rm -rf -- "$stage"
            return 1
        fi
        rm -rf -- "$stage" || return
    done
}

valid_snapshot_id() {
    [[ $1 =~ ^[0-9]{8}T[0-9]{6}Z-[a-zA-Z0-9]{6}$ ]]
}

has_scope() {
    [[ " $1 " == *" $2 "* ]]
}

capture_snapshot() (
    local scope=$1 dir unit ufw_state ufw_boot origin
    if has_scope "$scope" network; then
        ufw_state=$(security_ufw_state) || { fail 'Не удалось надёжно определить состояние UFW. Сеть не изменена.'; return 1; }
    fi
    dir=$(mktemp -d "$BACKUP_DIR/$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX") || return
    trap 'rm -rf -- "$dir"' EXIT
    mkdir -- "$dir/files" || return
    if has_scope "$scope" config; then path_snapshot "$dir" "${SNAPSHOT_CONFIG[@]}" || return; fi
    if has_scope "$scope" node; then
        path_snapshot "$dir" "${SNAPSHOT_NODE[@]}" || return
        node_runtime_state > "$dir/node-runtime" || return
    fi
    if has_scope "$scope" selfsteal; then
        path_snapshot "$dir" "${SNAPSHOT_CADDY[@]}" "${SNAPSHOT_NGINX[@]}" || return
        for unit in "${SELFSTEAL_UNITS[@]}"; do
            active "$unit" > "$dir/${unit%.*}.active" || return
            enabled "$unit" > "$dir/${unit%.*}.enabled" || return
        done
    fi
    if has_scope "$scope" bbr; then
        path_snapshot "$dir" "${SNAPSHOT_BBR[@]}" || return
        sysctl -n net.core.default_qdisc > "$dir/qdisc" 2>/dev/null || :
        sysctl -n net.ipv4.tcp_congestion_control > "$dir/cc" 2>/dev/null || :
    fi
    if has_scope "$scope" ipv6; then
        path_snapshot "$dir" "${SNAPSHOT_IPV6[@]}" || return
        sysctl -n net.ipv6.conf.all.disable_ipv6 > "$dir/ipv6-all" 2>/dev/null || :
        sysctl -n net.ipv6.conf.default.disable_ipv6 > "$dir/ipv6-default" 2>/dev/null || :
    fi
    if has_scope "$scope" network; then
        path_snapshot "$dir" "${SNAPSHOT_NETWORK[@]}" || return
        if [[ $ufw_state == active ]]; then
            printf 'yes\n' > "$dir/ufw.active"
        else
            printf 'no\n' > "$dir/ufw.active"
        fi
        if ufw_boot=$(security_ufw_boot_state); then
            printf '%s\n' "$ufw_boot" > "$dir/ufw.boot" || return
        fi
        active fail2ban.service > "$dir/fail2ban.active" || return
        enabled fail2ban.service > "$dir/fail2ban.enabled" || return
        for unit in "${TG_UNITS[@]}"; do
            enabled "$unit" > "$dir/$unit.enabled" || return
        done
        traffic_guard_capture_runtime "$dir" || return
        origin=$(ssh_context) || return
        if [[ -z $origin ]] && ssh_transport_start >/dev/null; then origin=ssh; fi
        printf '%s\n' "$origin" > "$dir/initiator-ssh" || return
    fi
    printf '%s\n' "$scope" > "$dir/scopes" || return
    printf '%s\n' "${dir##*/}" || return
    trap - EXIT
)

restore_service() {
    local unit=$1 was_active=$2 was_enabled=$3 errors=0
    if [[ $was_enabled == yes ]]; then
        systemctl enable "$unit" || errors=1
    elif [[ $(enabled "$unit") == yes ]]; then
        systemctl disable "$unit" || errors=1
    fi
    if [[ $was_active == yes ]]; then
        systemctl restart "$unit" || errors=1
    elif [[ $(active "$unit") == yes ]]; then
        systemctl stop "$unit" || errors=1
    fi
    return "$errors"
}

restore_step() {
    local description=$1
    shift
    if "$@"; then return 0; fi
    warn "Не удалось восстановить $description."
    return 1
}

restore_selfsteal_files() {
    local dir=$1 unit name keep_active keep_enabled errors=0 restore_nginx=no
    if [[ -r $dir/nginx.active ]] || _selfsteal_nginx_owned_config; then
        restore_nginx=yes
        for unit in remna-node-setup-certbot.timer remna-node-setup-certbot.service; do
            if [[ $unit == remna-node-setup-certbot.service && ${TLS_SYNC_WORKER:-no} == yes ]]; then continue; fi
            if [[ $(active "$unit") == yes ]]; then systemctl stop "$unit" || errors=1; fi
        done
    fi
    for unit in "${SELFSTEAL_UNITS[@]}"; do
        name=${unit%.*}
        keep_active=no
        keep_enabled=no
        if [[ -r $dir/$name.active ]]; then
            keep_active=$(< "$dir/$name.active")
            keep_enabled=$(< "$dir/$name.enabled")
        elif [[ $restore_nginx != yes || $unit == caddy.service ]]; then
            continue
        fi
        if [[ $keep_active != yes && $(active "$unit") == yes ]]; then
            systemctl stop "$unit" || errors=1
        fi
        if [[ $keep_enabled != yes && $(enabled "$unit") == yes ]]; then
            systemctl disable "$unit" || errors=1
        fi
    done
    path_restore "$dir" "${SNAPSHOT_CADDY[@]}" || errors=1
    if [[ $restore_nginx == yes ]]; then
        path_restore "$dir" "${SNAPSHOT_NGINX[@]}" || errors=1
        systemctl daemon-reload || errors=1
    fi
    return "$errors"
}

restore_selfsteal_runtime() {
    local dir=$1 unit name errors=0
    for unit in "${SELFSTEAL_UNITS[@]}"; do
        name=${unit%.*}
        if [[ -r $dir/$name.active ]]; then
            restore_service "$unit" "$(< "$dir/$name.active")" "$(< "$dir/$name.enabled")" || errors=1
        fi
    done
    return "$errors"
}

restore_network() {
    local dir=$1 unit errors=0 ufw_active expected
    ufw_active=$(< "$dir/ufw.active") || return
    case $ufw_active in
        yes) expected=active ;;
        no) expected=inactive ;;
        *) fail 'Снимок не содержит достоверного состояния UFW.'; return 1 ;;
    esac
    if [[ $(active fail2ban.service) == yes ]]; then systemctl stop fail2ban.service || errors=1; fi
    for unit in "${TG_UNITS[@]}"; do
        if [[ $(active "$unit") == yes ]]; then systemctl stop "$unit" || errors=1; fi
        if [[ $(enabled "$unit") == yes ]]; then systemctl disable "$unit" || errors=1; fi
    done
    path_restore "$dir" "${SNAPSHOT_NETWORK[@]}" || return
    systemctl daemon-reload || errors=1
    restore_step 'наборы TrafficGuard' traffic_guard_restore_before_ufw "$dir" || errors=1
    if [[ $ufw_active == yes ]]; then
        ufw --force enable || errors=1
    else
        ufw --force disable || errors=1
    fi
    if [[ $(security_ufw_state) != "$expected" ]]; then
        warn 'Состояние UFW после восстановления не подтверждено.'
        errors=1
    fi
    restore_step 'цепочки TrafficGuard' traffic_guard_restore_after_ufw "$dir" || errors=1
    for unit in "${TG_UNITS[@]}"; do
        if [[ $(< "$dir/$unit.enabled") == yes ]]; then systemctl enable "$unit" || errors=1; fi
    done
    if [[ -r $dir/ufw.boot ]]; then
        restore_step 'автозапуск UFW' security_ufw_set_boot "$(< "$dir/ufw.boot")" || errors=1
    fi
    restore_step 'Fail2Ban' restore_service fail2ban.service "$(< "$dir/fail2ban.active")" "$(< "$dir/fail2ban.enabled")" || errors=1
    return "$errors"
}

restore_snapshot() {
    local id=$1 scope=$2 dir=$BACKUP_DIR/$1 errors=0 node_state=running
    if ! valid_snapshot_id "$id" || [[ ! -r $dir/scopes ]]; then
        fail 'Снимок не найден или неполон.'
        return 1
    fi
    if has_scope "$scope" node; then
        if [[ -r $dir/node-runtime ]]; then
            node_state=$(< "$dir/node-runtime")
            [[ $node_state =~ ^(running|stopped|missing)$ ]] || return 1
        elif [[ ! -f $dir/files$NODE_DIR/compose.yaml ]]; then
            # Early versions had no node-runtime file. A pre-install snapshot
            # has neither a Compose file nor a managed container to restart.
            node_state=missing
        fi
        if [[ $node_state != missing ]] && ! _node_owned_config "$dir/files$NODE_DIR/compose.yaml"; then
            fail 'В снимке отсутствует управляемый Compose для сохранённого контейнера.'
            return 1
        fi
        if has_scope "$scope" network; then
            restore_step 'безопасную остановку нового порта ноды' \
                node_stop_for_network_restore "$dir/files$NODE_DIR/compose.yaml" "$node_state" || return 1
        fi
    fi
    if has_scope "$scope" config; then path_restore "$dir" "${SNAPSHOT_CONFIG[@]}" || errors=1; fi
    if has_scope "$scope" node; then
        path_restore "$dir" "${SNAPSHOT_NODE[@]}" || errors=1
        if [[ ! -f $NODE_DIR/compose.yaml ]]; then node_restore_runtime "$node_state" || errors=1; fi
    fi
    if has_scope "$scope" selfsteal; then
        restore_step 'конфигурацию self-steal' restore_selfsteal_files "$dir" || errors=1
    fi
    if has_scope "$scope" network; then restore_step 'сетевые правила' restore_network "$dir" || errors=1; fi
    if has_scope "$scope" ipv6; then
        path_restore "$dir" "${SNAPSHOT_IPV6[@]}" || errors=1
        if [[ -s $dir/ipv6-all && $(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null) != "$(< "$dir/ipv6-all")" ]]; then
            restore_step IPv6 sysctl -qw "net.ipv6.conf.all.disable_ipv6=$(< "$dir/ipv6-all")" || errors=1
        fi
        if [[ -s $dir/ipv6-default && $(sysctl -n net.ipv6.conf.default.disable_ipv6 2>/dev/null) != "$(< "$dir/ipv6-default")" ]]; then
            restore_step IPv6 sysctl -qw "net.ipv6.conf.default.disable_ipv6=$(< "$dir/ipv6-default")" || errors=1
        fi
    fi
    if has_scope "$scope" selfsteal; then
        restore_step 'сервисы self-steal' restore_selfsteal_runtime "$dir" || errors=1
    fi
    if has_scope "$scope" node; then
        if [[ -f $NODE_DIR/compose.yaml ]]; then
            restore_step 'контейнер ноды' node_restore_runtime "$node_state" || errors=1
        elif [[ $node_state == missing ]] && declare -F _node_restore_adopted_backup >/dev/null; then
            restore_step 'исходный контейнер ноды' _node_restore_adopted_backup || errors=1
        fi
    fi
    if has_scope "$scope" bbr; then
        path_restore "$dir" "${SNAPSHOT_BBR[@]}" || errors=1
        if [[ -s $dir/qdisc && $(sysctl -n net.core.default_qdisc 2>/dev/null) != "$(< "$dir/qdisc")" ]]; then
            restore_step qdisc sysctl -qw "net.core.default_qdisc=$(< "$dir/qdisc")" || errors=1
        fi
        if [[ -s $dir/cc && $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null) != "$(< "$dir/cc")" ]]; then
            restore_step BBR sysctl -qw "net.ipv4.tcp_congestion_control=$(< "$dir/cc")" || errors=1
        fi
    fi
    return "$errors"
}

pending_id() {
    if [[ -r $PENDING_FILE ]]; then cat -- "$PENDING_FILE"; fi
}

network_boot_clock() {
    python3 -c 'import os, time; print(time.clock_gettime_ns(time.CLOCK_BOOTTIME) * os.sysconf("SC_CLK_TCK") // 10**9)'
}

ssh_transport_start() {
    # The privileged SSH transport is parent to its session channels. Using
    # its kernel start time also catches a new channel reused via ControlMaster.
    python3 - "$BASHPID" <<'PY'
import re
import sys
from pathlib import Path

pid = int(sys.argv[1])
session_start = None
while pid > 1:
    try:
        process = Path(f"/proc/{pid}")
        stat = (process / "stat").read_text()
        end = stat.rfind(") ")
        name = stat[stat.index("(") + 1:end]
        fields = stat[end + 2:].split()
        if name in ("sshd", "sshd-session"):
            command = (process / "cmdline").read_bytes().split(b"\0", 1)[0]
            start = int(fields[19])
            if command.endswith(b" [priv]"):
                session_start = start
                break
            if re.fullmatch(rb"(sshd|sshd-session): [^ ]+@(?:pts/\d+|notty)", command):
                # Root sessions can use the transport process directly.
                session_start = start
        pid = int(fields[1])
    except (IndexError, OSError, ValueError):
        break
if session_start is None or session_start < 0:
    sys.exit(1)
print(session_start)
PY
}

network_mark_applied() {
    local id=$1 boot clock
    IFS= read -r boot < /proc/sys/kernel/random/boot_id || return
    clock=$(network_boot_clock) || return
    if [[ -n ${SSH_MENU_TICKET:-} ]]; then
        valid_ssh_ticket "$SSH_MENU_TICKET" || return 1
        printf '%s\n' "$SSH_MENU_TICKET" > "$BACKUP_DIR/$id/ssh-ticket" || return
    fi
    printf '%s %s\n' "$boot" "$clock" > "$BACKUP_DIR/$id/network-applied" || return
}

valid_ssh_ticket() {
    [[ $1 =~ ^[a-f0-9]{32}$ ]]
}

network_ssh_ticket_matches() {
    local id=$1 ticket=$2
    valid_snapshot_id "$id" && valid_ssh_ticket "$ticket" &&
        [[ -r $BACKUP_DIR/$id/network-applied && -r $BACKUP_DIR/$id/ssh-ticket ]] &&
        [[ $(< "$BACKUP_DIR/$id/ssh-ticket") == "$ticket" ]]
}

network_group_running() {
    local group=$1 processes
    kill -0 -- "-$group" 2>/dev/null || return 1
    processes=$(ps -eo pgid=,stat=) || return 0
    awk -v group="$group" '$1 == group && $2 !~ /^Z/ {live = 1} END {exit !live}' <<< "$processes"
}

network_stop_worker() {
    local worker=$1 attempt
    network_group_running "$worker" || return 0
    kill -TERM -- "-$worker" 2>/dev/null || :
    for ((attempt=0; attempt<15; attempt++)); do
        network_group_running "$worker" || return 0
        sleep 1
    done
    kill -KILL -- "-$worker" 2>/dev/null || :
    for ((attempt=0; attempt<5; attempt++)); do
        network_group_running "$worker" || return 0
        sleep 1
    done
    ! network_group_running "$worker"
}

finish_network_worker() {
    local result=$1 worker=$2 alarm=$3 timed_out=$4
    trap - EXIT
    trap '' INT TERM HUP
    if ! network_stop_worker "$worker"; then
        warn 'Изменяющий сеть процесс ещё работает. Откат будет ждать освобождения блокировки.'
        result=125
    fi
    kill -TERM -- "-$alarm" 2>/dev/null || :
    wait "$alarm" 2>/dev/null || :
    if (( result != 125 )); then
        wait "$worker" 2>/dev/null || :
        if [[ ${RELEASE_LOCK_TRACKING:-no} == yes ]]; then release_worker_record 'done' || exit 1; fi
        if [[ -s $timed_out ]]; then
            warn 'Операция не уложилась в отведённое время.'
            result=124
        fi
    fi
    rm -f -- "$timed_out"
    exit "$result"
}

run_network_worker() (
    local limit=$1 worker alarm timed_out result=0
    shift
    timed_out=$(mktemp "$STATE_DIR/.network-limit.XXXXXX") || return
    # Both children get separate process groups. Only the mutating group
    # inherits the operation lock, including any unfinished descendants.
    if [[ ${RELEASE_LOCK_TRACKING:-no} == yes ]]; then release_worker_record start || return 1; fi
    set -m
    (set +m; trap - EXIT INT TERM HUP; UI_INSTALL_BACKGROUND=yes "$@") &
    worker=$!
    (
        exec 9<&-
        set +m
        sleep "$limit"
        printf 'timeout\n' > "$timed_out" || :
        kill -TERM -- "-$worker" 2>/dev/null || exit 0
        sleep 15
        kill -KILL -- "-$worker" 2>/dev/null || :
    ) &
    alarm=$!
    set +m
    trap 'finish_network_worker "$?" "$worker" "$alarm" "$timed_out"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    while network_group_running "$worker" && [[ ! -s $timed_out ]]; do
        if ! network_group_running "$alarm"; then
            warn 'Не удалось контролировать время выполнения. Останавливаю операцию.'
            return 124
        fi
        if [[ -n ${UI_INSTALL_CANCEL_FILE:-} && $1 != restore_snapshot ]]; then
            ui_install_tick
        else
            sleep 0.25
        fi
    done
    if [[ ! -s $timed_out ]]; then wait "$worker" 2>/dev/null || result=$?; fi
    return "$result"
)

arm_rollback() {
    local id=$1 unit_dir=/etc/systemd/system
    local manager=/usr/local/bin/remna-node-setup
    [[ -x $manager ]] || { fail 'Сначала установите скрипт через install.sh.'; return 1; }
    printf '%s\n' "$id" > "$PENDING_FILE" || return
    cat > "$unit_dir/$ROLLBACK_UNIT.service" <<UNIT || return
[Unit]
Description=Remna Node Setup network rollback
[Service]
Type=oneshot
ExecStart=$manager __network-timeout $id
TimeoutStartSec=3min
Restart=on-failure
RestartSec=30s
UNIT
    cat > "$unit_dir/$ROLLBACK_UNIT.timer" <<UNIT || return
[Unit]
Description=Revert unconfirmed Remna Node Setup network configuration
[Timer]
OnActiveSec=10min
AccuracySec=1s
Unit=$ROLLBACK_UNIT.service
[Install]
WantedBy=timers.target
UNIT
    systemctl daemon-reload && systemctl enable --now "$ROLLBACK_UNIT.timer"
}

network_rollback_remaining() {
    local unit path deadline now
    local path_pattern='^o "(/org/freedesktop/systemd1/unit/[A-Za-z0-9_]+)"$'
    unit=$(busctl --system --timeout=2s call org.freedesktop.systemd1 /org/freedesktop/systemd1 \
        org.freedesktop.systemd1.Manager GetUnit s "$ROLLBACK_UNIT.timer" 2>/dev/null) || return
    [[ $unit =~ $path_pattern ]] || return 1
    path=${BASH_REMATCH[1]}
    deadline=$(busctl --system --timeout=2s get-property org.freedesktop.systemd1 "$path" \
        org.freedesktop.systemd1.Timer NextElapseUSecMonotonic 2>/dev/null) || return
    [[ $deadline =~ ^t\ (0|[1-9][0-9]{0,17})$ ]] || return 1
    deadline=${BASH_REMATCH[1]}
    now=$(python3 -c 'import time; print(time.monotonic_ns() // 1000)' 2>/dev/null) || return
    if (( deadline > now )); then
        printf '%s\n' "$(((deadline - now + 999999) / 1000000))"
    else
        printf '0\n'
    fi
}

disarm_rollback() {
    local dir=/etc/systemd/system
    if [[ -e $dir/$ROLLBACK_UNIT.timer ]]; then systemctl disable --now "$ROLLBACK_UNIT.timer" || return; fi
    rm -f -- "$PENDING_FILE" "$dir/$ROLLBACK_UNIT.timer" "$dir/$ROLLBACK_UNIT.service" || return
    systemctl daemon-reload
}

rollback_pending() {
    local requested=${1:-} id scope
    id=$(pending_id) || return
    if [[ -z $id || ( -n $requested && $id != "$requested" ) ]]; then return 0; fi
    if ! valid_snapshot_id "$id" || [[ ! -r $BACKUP_DIR/$id/scopes ]]; then
        fail 'Повреждён идентификатор отката.'
        return 1
    fi
    scope=$(< "$BACKUP_DIR/$id/scopes")
    info "Восстанавливаю снимок $id."
    run_network_worker "$NETWORK_RESTORE_LIMIT" restore_snapshot "$id" "$scope" ||
        { fail "Откат не завершён. Снимок сохранён в $BACKUP_DIR/$id."; return 1; }
    disarm_rollback
}

confirm_network() {
    local ticket=${1-} id original current transport boot applied_boot applied_time
    id=$(pending_id) || return
    valid_snapshot_id "$id" || { fail 'Нет сетевых изменений для подтверждения.'; return 1; }
    if [[ -n $ticket ]] && ! network_ssh_ticket_matches "$id" "$ticket"; then
        fail 'Ожидающее изменение принадлежит другой операции. Проверьте меню снимков.'
        return 1
    fi
    if ! read -r applied_boot applied_time < "$BACKUP_DIR/$id/network-applied" ||
       ! [[ $applied_boot =~ ^[a-f0-9-]{36}$ && $applied_time =~ ^(0|[1-9][0-9]{0,17})$ ]] ||
       ! IFS= read -r boot < /proc/sys/kernel/random/boot_id; then
        fail 'Нет отметки о завершении сетевых изменений. Дождитесь отката.'
        return 1
    fi
    original=$(< "$BACKUP_DIR/$id/initiator-ssh") || return
    current=$(ssh_context) || return
    transport=$(ssh_transport_start) || transport=
    if [[ ! $transport =~ ^(0|[1-9][0-9]{0,17})$ || ( -n $current && $current == "$original" ) ]]; then
        fail 'Откройте новое подключение по SSH и повторите sudo remna-node-setup confirm.'
        return 1
    fi
    if [[ $applied_boot == "$boot" ]] && (( transport <= applied_time )); then
        fail 'Этот SSH-сеанс открыт до применения правил. Создайте новое соединение без ControlMaster.'
        return 1
    fi
    if [[ -f $BACKUP_DIR/$id/firewall-check ]]; then
        security_firewall_confirm "$BACKUP_DIR/$id/firewall-check" || return
    fi
    disarm_rollback || return
    if declare -F _node_cleanup_adopted_backup >/dev/null; then _node_cleanup_adopted_backup; fi
    info 'Сетевые настройки подтверждены.'
}

finish_change() {
    local result=$1 scope=$2 id=$3 changed=$4 committed=$5
    trap - EXIT
    if [[ $changed == yes && $committed == no ]]; then
        warn 'Операция прервана. Восстанавливаю конфигурацию.'
        if restore_interrupted_change "$id" "$scope"; then
            if has_scope "$scope" network; then disarm_rollback || result=1; fi
        else
            warn "Не все настройки удалось восстановить. Снимок $id сохранён."
        fi
    fi
    exit "$result"
}

restore_interrupted_change() {
    local id=$1 scope=$2
    if has_scope "$scope" network; then
        run_network_worker "$NETWORK_RESTORE_LIMIT" restore_snapshot "$id" "$scope"
    else
        restore_snapshot "$id" "$scope"
    fi
}

run_change() (
    local scope=$1 id changed=no committed=no result=0 confirmation=ssh
    # shellcheck disable=SC2034 # Read by node_apply in lib/node.sh.
    local REMNA_IN_TRANSACTION=yes
    shift
    if [[ ${1-} == --verified-network ]]; then
        confirmation=verified
        shift
    fi
    ui_install_checkpoint || return
    id=$(capture_snapshot "$scope") || return
    info "Снимок $id."
    trap 'finish_change "$?" "$scope" "$id" "$changed" "$committed"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    if has_scope "$scope" network && ! arm_rollback "$id"; then
        disarm_rollback || warn 'Проверьте состояние таймера отката.'
        fail 'Не удалось запустить таймер отката. Изменения не применены.'
        return 1
    fi
    changed=yes
    if has_scope "$scope" network; then
        run_network_worker "$NETWORK_APPLY_LIMIT" "$@" || result=$?
        # Another process in this group may still own the lock. Never restore
        # over a worker that could still finish a write.
        if (( result == 125 )); then changed=no; fi
        if (( result != 0 )); then return "$result"; fi
        ui_install_checkpoint || return
        if [[ $confirmation == verified ]]; then
            disarm_rollback || return
        else
            network_mark_applied "$id" || return
        fi
    else
        "$@" || return
        ui_install_checkpoint || return
    fi
    committed=yes
    if [[ $confirmation == ssh ]] && has_scope "$scope" network; then
        ui_network_confirmation
    elif declare -F _node_cleanup_adopted_backup >/dev/null; then
        _node_cleanup_adopted_backup
    fi
)
