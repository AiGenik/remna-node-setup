#!/usr/bin/env bash

# Keep probes in a subshell. Calling docker against an inactive socket can start the daemon.
doctor_json() (
    local configured=no external=no firewall=null psi=null guard=off security=no listeners='' web='' domain='' owned=no
    # shellcheck disable=SC2034 # Read by the sourced security probes.
    local NODE_PORT='' VPN_PORTS='' PANEL_IPS='' SSH_PORT='' ENABLE_SECURITY=no ENABLE_SELFSTEAL=no
    local ENABLE_TRAFFIC_GUARD=no SELFSTEAL_SERVER='' NODE_DOMAIN='' docker_state
    export LC_ALL=C PYTHONDONTWRITEBYTECODE=1
    docker_state=$(systemctl show docker.service -p ActiveState --value 2>/dev/null) || docker_state=unknown
    if [[ $docker_state != active ]]; then
        # shellcheck disable=SC2317,SC2329 # Also used inside external detection.
        _node_docker() { return 1; }
    fi
    if [[ -e $CONFIG_DIR/node.json || -L $CONFIG_DIR/node.json ]]; then
        if load_config 2>/dev/null && valid_port "$NODE_PORT"; then configured=node; else configured=invalid; fi
    elif [[ -e $CONFIG_DIR/host.json || -L $CONFIG_DIR/host.json ]]; then
        if load_host_settings 2>/dev/null; then configured=host; else configured=invalid; fi
    fi
    if [[ $configured != node ]] && _node_external_inspect 2>/dev/null; then
        external=yes
        if [[ -z $NODE_PORT ]]; then NODE_PORT=${_NODE_EXT_PORT:-}; fi
    fi
    if [[ $configured == no && -e $NODE_DIR/compose.yaml ]]; then configured=invalid; fi
    if [[ -n $NODE_PORT || -n $VPN_PORTS || $external == yes ]]; then
        listeners=$(security_detect_vpn_ports 2>/dev/null) || listeners=unknown
    fi
    if [[ $ENABLE_SECURITY == yes || $external == yes ]] || security_ufw_active 2>/dev/null ||
        { [[ $configured == no ]] && grep -q '^ENABLED=yes' /etc/ufw/ufw.conf 2>/dev/null; }; then
        security=yes
    fi
    if [[ $security == yes ]]; then
        # Include discovered public listeners on legacy installations.
        firewall=$(VPN_PORTS="$VPN_PORTS ${listeners/unknown/}" security_firewall_report --json 2>/dev/null) || :
        [[ -n $firewall ]] || firewall='{"status":"unknown"}'
    fi
    if [[ $ENABLE_TRAFFIC_GUARD == yes || -s $STATE_DIR/traffic-guard/version ]] || _traffic_guard_external_present 2>/dev/null; then
        if traffic_guard_status required >/dev/null 2>&1; then guard=healthy; else guard=failed; fi
    fi
    if [[ $ENABLE_SELFSTEAL == yes ]]; then
        web=$SELFSTEAL_SERVER
        domain=$NODE_DOMAIN
        if [[ $web == nginx ]] && _selfsteal_nginx_owned_config; then owned=yes; fi
    elif _selfsteal_external_detect 2>/dev/null; then
        web=$_SELFSTEAL_EXT_SERVER
        domain=$_SELFSTEAL_EXT_DOMAIN
    fi
    psi=$(psiphon_status_json 2>/dev/null) || psi='{"status":"unknown"}'
    printf '%s\n%s\n' "$firewall" "$psi" | jq -sc '.' |
        python3 -B "$PROJECT_DIR/lib/diagnostics.py" "$CONFIG_DIR" "$STATE_DIR" "$BACKUP_DIR" \
            "$configured" "$external" "$docker_state" "$NODE_PORT" "$VPN_PORTS" "$listeners" "$guard" "$web" "$domain" "$owned"
)

doctor_large() {
    local root path
    local -a paths=(/home /usr/local /var/log "$STATE_DIR" "$BACKUP_DIR" /var/lib/containerd /root /opt /tmp /var/tmp)
    if systemctl is-active --quiet docker.service; then
        root=$(_node_docker info --format '{{.DockerRootDir}}') || return 1
        paths+=("$root")
    fi
    for path in "${paths[@]}"; do
        if [[ -d $path ]]; then du -x -B1M --max-depth=1 -- "$path" || return 1; fi
    done | sort -nr | sed -n '1,25p' | awk '{print $1 " МиБ\t" substr($0,index($0,"\t")+1)}'
}

doctor_summary() {
    local report result=0
    report=$(doctor_json) || result=1
    jq -er '
        def title: {healthy:"исправно", failed:"ошибка", degraded:"частично работает",
                    unknown:"не проверено", starting:"запускается", unconfigured:"не настроено"}[.] // .;
        "Локальная диагностика · " + (.status | title),
        (if .waiting_profile then "Xray · ожидается профиль из панели" else empty end),
        (.checks | to_entries[] | select(.value.status!="healthy") |
            "  " + .key + " · " + (.value.status|title) + " " + (.value.message // .value.reason // "")),
        (if .checks.xray.unsupported_sockopt | length > 0 then
            "  Xray · игнорируемые поля sockopt · " + (.checks.xray.unsupported_sockopt | join(", ")) else empty end),
        (.checks.storage.paths // {} | to_entries | group_by(.value.device)[] | select(.[0].value.free_mib != null) |
            "  " + (map(.key) | join(", ")) + (.[0].value |
                " · занято \(.used_percent)% · свободно \(.free_mib) МиБ, inode \(.free_inodes // "—")")),
        ("Ядро · активно " + (.reboot.running_kernel // "—") + " · установлено " + (.reboot.newest_kernel // "—")),
        (if .reboot.required then "Требуется перезагрузка · " + (.reboot.reason // "reboot-required") +
            " " + (.reboot.packages | join(" ")) else empty end)
    ' <<< "$report" || return 1
    if jq -e '.checks.psiphon.local' <<< "$report" >/dev/null; then
        jq '.checks.psiphon' <<< "$report" | _psiphon_summary
    fi
    return "$result"
}
