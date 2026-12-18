#!/usr/bin/env bash
# vps-psiphon 2.1, instance 1 only. Never replace a foreign route or rule.
set -euo pipefail
dev=vps-psiphon
addr=10.9.1.2
table=5101
owner=remna-node-setup-psiphon
bad() { echo "TUN: $*" >&2; exit 1; }
owned() {
    [[ -r /sys/class/net/$dev/ifalias && $(<"/sys/class/net/$dev/ifalias") == "$owner" &&
       -r /sys/class/net/$dev/tun_flags ]]
}
not_foreign() {
    local alias=''
    if [[ -r /sys/class/net/$dev/ifalias ]]; then
        alias=$(<"/sys/class/net/$dev/ifalias")
    fi
    [[ -z $alias || $alias == "$owner" ]]
}
rules() {
    ip -j -4 rule show | jq -ce --argjson n "$table" --arg a "$addr" '
        [.[] | select(.priority == $n or (.table|tostring) == ($n|tostring) or .src == $a)]'
}
routes() {
    ip -j -4 route show table all | jq -ce --argjson n "$table" '
        [.[] | select((.table|tostring) == ($n|tostring))]'
}
interface_ok() {
    [[ -r /sys/class/net/$dev/tun_flags ]] && not_foreign || return 1
    ip -j -4 addr show dev "$dev" | jq -e --arg a "$addr" '
        .[0] | (.flags | index("UP") != null) and ([.addr_info[].local] == [$a])' >/dev/null || return 1
}
table_ok() {
    routes | jq -e --arg d "$dev" '
        length == 1 and .[0].dev == $d and .[0].dst == "default" and .[0].gateway == null' >/dev/null
}
check() {
    interface_ok && table_ok || return 1
    rules | jq -e --arg a "$addr" --argjson n "$table" '
        length == 1 and .[0].src == $a and .[0].priority == $n and
        (.[0].table|tostring) == ($n|tostring)' >/dev/null || return 1
    ip -j -4 route get 1.1.1.1 from "$addr" | jq -e --arg d "$dev" '.[0].dev == $d' >/dev/null
}
ensure_rule() {
    check && return 0
    # A host address change may remove the source rule alone. Never
    # re-create a missing device/table or replace a conflicting policy.
    interface_ok && table_ok && [[ $(rules) == '[]' ]] || return 1
    ip -4 rule add from "$addr" lookup "$table" pref "$table" || return 1
    if ! check; then
        ip -4 rule del from "$addr" lookup "$table" pref "$table"
        return 1
    fi
}
vacant() {
    [[ -c /dev/net/tun && ! -e /sys/class/net/$dev ]] || return 1
    [[ $(rules) == '[]' && $(routes) == '[]' ]] || return 1
    ip -j -4 route show table all | python3 -c '
import ipaddress, json, sys
target = ipaddress.ip_address("10.9.1.2")
for route in json.load(sys.stdin):
    if route.get("dst", "default") != "default" and target in ipaddress.ip_network(route["dst"], strict=False):
        sys.exit(1)'
}
case ${1:-} in
    check) check ;;
    ensure) ensure_rule ;;
    prepare) vacant || bad 'нужны /dev/net/tun и свободные интерфейс vps-psiphon, адрес 10.9.1.2 и таблица 5101' ;;
    up)
        if owned; then ensure_rule || bad 'изменены правила или адрес интерфейса'; exit 0; fi
        vacant || bad 'конфликт маршрутов, интерфейса или адреса'
        ip tuntap add dev "$dev" mode tun user 1000 group 1000
        trap 'ip tuntap del dev "$dev" mode tun' EXIT
        ip link set dev "$dev" alias "$owner"
        ip addr add "$addr/30" dev "$dev" noprefixroute
        ip link set dev "$dev" up
        ip -4 route add default dev "$dev" table "$table"
        ip -4 rule add from "$addr" lookup "$table" pref "$table"
        trap 'ip -4 rule del from "$addr" lookup "$table" pref "$table" || :; ip tuntap del dev "$dev" mode tun' EXIT
        check || bad 'проверка маршрута не пройдена'
        trap - EXIT ;;
    down)
        if [[ ! -e /sys/class/net/$dev ]]; then exit 0; fi
        check || bad 'конфигурация изменилась, удаление отменено'
        ip -4 rule del from "$addr" lookup "$table" pref "$table"
        ip tuntap del dev "$dev" mode tun ||
            { ip -4 rule add from "$addr" lookup "$table" pref "$table"; exit 1; } ;;
    cleanup)
        if [[ -e /sys/class/net/$dev ]] && { [[ ! -r /sys/class/net/$dev/tun_flags ]] || ! not_foreign; }; then
            bad 'конфигурация изменилась, удаление отменено'
        fi
        ip -4 rule del from "$addr" lookup "$table" pref "$table" 2>/dev/null || :
        ip -4 route flush table "$table" 2>/dev/null || :
        if [[ -e /sys/class/net/$dev ]]; then
            ip tuntap del dev "$dev" mode tun
        fi ;;
    *) exit 2 ;;
esac
