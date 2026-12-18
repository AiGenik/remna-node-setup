#!/usr/bin/env bash
set -euo pipefail
PROJECT_DIR=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
STATE_DIR=$(mktemp -d)
trap 'rm -rf -- "$STATE_DIR"' EXIT
# shellcheck source=lib/common.sh
source "$PROJECT_DIR/lib/common.sh"
# shellcheck source=lib/psiphon.sh
source "$PROJECT_DIR/lib/psiphon.sh"
# shellcheck source=lib/manager.sh
source "$PROJECT_DIR/lib/manager.sh"
# shellcheck source=lib/psiphon-profile.sh
source "$PROJECT_DIR/lib/psiphon-profile.sh"
_psiphon_environment=$STATE_DIR/environment
_psiphon_tun_tool=$STATE_DIR/tun
printf 'REMNA_TUN=1\n' >"$_psiphon_environment"
# shellcheck disable=SC2016 # The fixture checks its own argument.
printf '#!/bin/sh\n[ "$1" = check ]\n' >"$_psiphon_tun_tool"
chmod 700 "$_psiphon_tun_tool"
(
    printf "EGRESS_REGION=DE\nDENY_REGIONS='RU BY'\nREGION_POOL='NL DE CA'\n" >> "$_psiphon_environment"
    _psiphon_verify_pool NL,DE,CA
    [[ $(_psiphon_settings_region) == DE,CA,NL ]]
    sed -i "s/DE CA/DE RU/" "$_psiphon_environment"
    if _psiphon_verify_pool NL,DE,RU 2>/dev/null; then exit 1; fi
    sed -i "s/REGION_POOL=.*/REGION_POOL=''/" "$_psiphon_environment"
    _psiphon_verify_pool DE
    [[ $(_psiphon_settings_region) == DE ]]
)
# No second probing or rotation policy may run in the native TUN path.
(
    program=$STATE_DIR/launcher
    sed -e "s|/run/lock/vps-psiphon-watchdog.lock|$STATE_DIR/lock|g" \
        -e "s|/usr/local/libexec/vps-psiphon/tun|$STATE_DIR/route|g" \
        -e "s|/usr/local/sbin/vps-psiphon-watchdog|$STATE_DIR/upstream|g" \
        "$PROJECT_DIR/lib/psiphon-native.bash" > "$program"
    printf '#!/bin/sh\necho upstream\n' > "$STATE_DIR/upstream"
    printf '#!/bin/sh\nexit 1\n' > "$STATE_DIR/route"
    chmod 700 "$STATE_DIR/route" "$STATE_DIR/upstream"
    if bash "$program"; then exit 1; fi
    printf '#!/bin/sh\nexit 0\n' > "$STATE_DIR/route"
    [[ -z $(flock "$STATE_DIR/lock" bash "$program") ]]
    [[ $(bash "$program") == upstream ]]
)
printf 'MODE=packet\nTUN_DEV=vps-psiphon\n' >"$_psiphon_environment"
psiphon_active_port() { return 1; }
profile=$(psiphon_profile all)
outbound=$(dispatch psiphon outbound)
jq -e --argjson outbound "$outbound" 'any(.outbounds[]; . == $outbound)' <<< "$profile" >/dev/null
jq -e '
    any(.outbounds[]; .tag == "psiphon-out" and .protocol == "freedom" and .sendThrough == "10.9.1.2"
        and .streamSettings.sockopt.domainStrategy == "ForceIPv4")
    and all(.outbounds[]; .protocol != "socks")
    and any(.routing.rules[]; .ruleTag == "youtube-direct" and .outboundTag == "DIRECT")
    and any(.routing.rules[]; .ruleTag == "gemini-psiphon-tcp" and .outboundTag == "psiphon-out"
        and (.domain | index("domain:cloudaicompanion.googleapis.com") != null)
        and (.domain | index("domain:daily-cloudcode-pa.sandbox.googleapis.com") != null)
        and (.domain | index("domain:autopush-cloudcode-pa.googleapis.com") != null))
' <<<"$profile" >/dev/null
psiphon_profile_merge all <<<"$profile" | jq -e --argjson p "$profile" '. == $p' >/dev/null
if psiphon_profile_merge all <<<'{"outbounds":[{"tag":"psiphon-out","protocol":"freedom"}]}' 2>/dev/null; then exit 1; fi
if psiphon_profile_merge all <<<'{"outbounds":[{"tag":"psiphon-out","protocol":"socks"}]}' 2>/dev/null; then exit 1; fi
profile=$(psiphon_profile all --ru --google-sorry)
jq -e '
    .routing.rules[0].ruleTag == "youtube-direct" and
    any(.routing.rules[]; .ruleTag == "ru-psiphon-tcp-domain") and
    any(.routing.rules[]; .ruleTag == "google-sorry-psiphon-tcp" and .outboundTag == "psiphon-out" and
        .domain == ["full:www.google.com", "full:google.com"]) and
    any(.routing.rules[]; .ruleTag == "google-sorry-block-quic" and .network == "udp" and .port == "443")
' <<< "$profile" >/dev/null
[[ $(psiphon_profile_merge all --ru <<< "$profile") == "$profile" ]]
profile=$(jq '
    .outbounds += [{protocol:"blackhole",tag:"BLOCK"}] |
    (.routing.rules[] | select(.ruleTag == "google-sorry-block-quic") | .outboundTag) = "BLOCK"
' <<< "$profile")
[[ $(psiphon_profile_merge all --ru --google-sorry <<< "$profile") == "$profile" ]]

_psiphon_tun_tool=/bin/false
if psiphon_profile all 2>/dev/null; then exit 1; fi
: > "$_psiphon_environment"
if dispatch psiphon outbound 2>/dev/null; then exit 1; fi
psiphon_outbound 1080 | jq -e '.protocol=="socks" and .settings.address=="127.0.0.1"' >/dev/null
echo 'TUN and SOCKS profiles OK'

# Touch only a disposable network namespace, never the host routing table.
if [[ $EUID == 0 && -c /dev/net/tun ]] && unshare -nm true 2>/dev/null; then
    unshare -nm --propagation private bash -s -- "$PROJECT_DIR/lib/psiphon-tun.bash" <<'LAB'
set -eu
mount -t sysfs sysfs /sys
ip link set lo up
before=$(ip -4 rule show)
bash "$1" prepare
ip -4 rule add pref 5101 from 192.0.2.1 lookup 100
if bash "$1" up 2>/dev/null; then exit 1; fi
ip -4 rule show pref 5101 | grep -q 192.0.2.1
ip -4 rule del pref 5101
bash "$1" up
bash "$1" up
bash "$1" check
ip -4 rule del pref 5101
if bash "$1" check; then exit 1; fi
ip -4 rule add pref 5101 from 192.0.2.1 lookup 100
if bash "$1" ensure; then exit 1; fi
ip -4 rule show pref 5101 | grep -q 192.0.2.1
ip -4 rule del pref 5101
bash "$1" ensure
bash "$1" check
ip route get 1.1.1.1 from 10.9.1.2 | grep -q 'dev vps-psiphon'
test -z "$(ip -4 route show default)"
ip link set dev vps-psiphon alias foreign
if bash "$1" down 2>/dev/null; then exit 1; fi
if bash "$1" cleanup 2>/dev/null; then exit 1; fi
test -e /sys/class/net/vps-psiphon
ip link set dev vps-psiphon alias ''
bash "$1" cleanup
test "$(ip -4 rule show)" = "$before"
test ! -e /sys/class/net/vps-psiphon
bash "$1" up
ip link set dev vps-psiphon alias remna-node-setup-psiphon
bash "$1" down
bash "$1" down
test "$(ip -4 rule show)" = "$before"
test ! -e /sys/class/net/vps-psiphon
echo 'TUN namespace, conflicts, idempotency, rollback OK'
LAB
fi
