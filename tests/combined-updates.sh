#!/usr/bin/env bash
set -euo pipefail

project_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=lib/common.sh
source "$project_dir/lib/common.sh"
# shellcheck source=lib/updates.sh
source "$project_dir/lib/updates.sh"
# shellcheck source=lib/psiphon-profile.sh
source "$project_dir/lib/psiphon-profile.sh"
fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"' EXIT
CONFIG_DIR="$fixture/etc"
STATE_DIR="$fixture/state"
mkdir -p "$CONFIG_DIR" "$STATE_DIR/traffic-guard"
printf '%s\n' '{}' > "$CONFIG_DIR/node.json"
printf '%s\n' 0.0.5 > "$STATE_DIR/traffic-guard/version"

printf '%s\n' ':SCANNERS-BLOCK - [0:0]' '-A ufw-before-input -j SCANNERS-BLOCK' > "$fixture/before.rules"
printf '\n' >> "$fixture/before.rules"
sed '/^[[:space:]]*$/d' "$fixture/before.rules" > "$fixture/rewritten.rules"
[[ $(update_ufw_rules_fingerprint "$fixture/before.rules") == "$(update_ufw_rules_fingerprint "$fixture/rewritten.rules")" ]]
printf '%s\n' '-A ufw-before-input -p tcp --dport 22 -j DROP' >> "$fixture/rewritten.rules"
[[ $(update_ufw_rules_fingerprint "$fixture/before.rules") != "$(update_ufw_rules_fingerprint "$fixture/rewritten.rules")" ]]

trace="$fixture/trace"
simulate_dependency=no
guard_matches=no
fingerprint=before
load_config() {
    NODE_PORT=3000
    PANEL_IPS=${TEST_PANEL_IP-198.51.100.10}
    ENABLE_TRAFFIC_GUARD=yes
    ADMIN_IPS=192.0.2.7
}
get_admin_ip() { :; }
system_package_update_plan() { printf 'nginx\t1\t2\nufw\t1\t2\n'; }
apt_upgrade_installed_effects() {
    printf 'nginx\nnginx-common\n'
    if [[ $simulate_dependency == yes || $1 == *ufw* ]]; then printf 'ufw\n'; fi
}
ufw() { :; }
security_ufw_state() { printf 'active\n'; }
ui_run() { shift; "$@"; }
apply_system_package_updates() {
    if [[ $1 == *ufw* ]]; then
        printf 'packages-all\n' >> "$trace"
    else
        printf 'packages-safe\n' >> "$trace"
    fi
}
_node_owned_config() { [[ ${external_node:-no} == no ]]; }
_node_external_inspect() { [[ ${external_node:-no} == yes ]]; }
node_verify() { :; }
update_node() { printf 'node-%s\n' "$1" >> "$trace"; }
psiphon_is_managed() { :; }
psiphon_update() { printf 'psiphon\n' >> "$trace"; }
traffic_guard_prepare() { [[ -d $1 ]]; }
traffic_guard_verify() { [[ $guard_matches == yes ]]; }
traffic_guard_firewall_active() { :; }
traffic_guard_apply() { printf 'traffic-guard\n' >> "$trace"; }
update_firewall_fingerprint() { printf '%s\n' "$fingerprint"; }
run_change() {
    local scope=$1
    shift
    printf '%s\n' "$scope" >> "$trace"
    if [[ $1 == --verified-network ]]; then
        printf 'local-verification\n' >> "$trace"
        shift
    fi
    "$@"
}

traffic_guard_daily
diff -u <(printf '%s\n' network local-verification traffic-guard) "$trace"
: > "$trace"
if TEST_PANEL_IP='' traffic_guard_daily 2>/dev/null; then exit 1; fi
guard_matches=yes traffic_guard_daily >/dev/null
[[ ! -s $trace ]]
apply_combined_updates manual 0 >/dev/null
diff -u <(printf '%s\n' node-if-needed psiphon network packages-all traffic-guard) "$trace"
: > "$trace"
apply_combined_updates auto 0 >/dev/null
diff -u <(printf '%s\n' packages-safe node-if-needed psiphon network local-verification traffic-guard) "$trace"

: > "$trace"
simulate_dependency=yes guard_matches=yes apply_combined_updates auto 0 >/dev/null
diff -u <(printf '%s\n' node-if-needed psiphon) "$trace"
if fingerprint=changed update_guard_verified "$STATE_DIR" before >/dev/null 2>&1; then exit 1; fi
if guard_matches=yes apply_combined_updates manual 1 >/dev/null 2>&1; then exit 1; fi

# An old node.json may remain after the node was moved to a manual Compose project.
: > "$trace"
external_node=yes apply_combined_updates auto 0 >/dev/null
if grep -q '^node-' "$trace"; then exit 1; fi
: > "$trace"
external_node=yes apply_combined_updates manual 0 >/dev/null
grep -Fxq 'node-if-needed' "$trace"

# Exercise the real version policy and transaction with synthetic images.
# shellcheck disable=SC2317,SC2329 # The manager calls these fixtures from sourced modules.
test_node_version_policy() (
    # shellcheck source=lib/node.sh
    source "$project_dir/lib/node.sh"
    # shellcheck source=lib/manager.sh
    source "$project_dir/lib/manager.sh"
    NODE_DIR=$fixture/managed-node
    NODE_SECRET=$CONFIG_DIR/node.secret
    mkdir "$NODE_DIR"
    # shellcheck source=lib/transaction.sh
    source "$project_dir/lib/transaction.sh"
    image_file=$NODE_DIR/compose.yaml
    policy=$fixture/policy
    snapshot=$fixture/version-snapshot
    mkdir "$snapshot"
    printf '3.4.4\n' > "$policy"
    local policy_trace=$fixture/node-policy-trace
    : > "$policy_trace"
    write_image() { jq -n --arg image "$1" '{services:{remnanode:{image:$image}}}' > "$image_file"; }
    initial_image=$(printf 'remnawave/node:3.4.4@sha256:%064d' 1)
    write_image "$initial_image"
    load_config() { NODE_VERSION=$(<"$policy"); NODE_PORT=3000; ENABLE_SECURITY=no; ENABLE_TRAFFIC_GUARD=yes; }
    save_config() { printf '%s\n' "$NODE_VERSION" > "$policy" && [[ ${FAIL_SAVE:-no} == no ]]; }
    _node_owned_config() { return 0; }
    psiphon_update() { printf 'psiphon\n' >> "$policy_trace"; }
    node_verify() { printf 'verify\n' >> "$policy_trace"; }
    node_preflight() { printf 'preflight\n' >> "$policy_trace"; }
    node_release_image() {
        printf 'resolve %s\n' "${1:-latest}" >> "$policy_trace"
        printf 'remnawave/node:%s@sha256:%064d\n' "${1:-3.4.6}" 2
    }
    node_prepare_image() { printf 'prepare\n' >> "$policy_trace"; }
    node_apply() {
        printf 'apply\n' >> "$policy_trace"
        write_image "$1" && [[ ${FAIL_APPLY:-no} == no ]]
    }
    capture_snapshot() {
        [[ $1 == 'config node' || $1 == node ]] || return 1
        cp -- "$policy" "$image_file" "$snapshot"
        printf '%s\n' "$snapshot"
    }
    restore_snapshot() {
        cp -- "$snapshot/policy" "$policy"
        cp -- "$snapshot/compose.yaml" "$image_file"
        printf 'rollback\n' >> "$policy_trace"
    }
    system_package_update_plan() { :; }
    guard_matches=yes
    UI_INTERACTIVE=no
    apply_combined_updates auto 0 > "$fixture/pinned-notice"
    grep -Fq 'Версия ноды 3.4.4 закреплена' "$fixture/pinned-notice"
    apply_combined_updates manual 0 >/dev/null
    update_node force >/dev/null
    [[ $(<"$policy_trace") == $'psiphon\npsiphon' && $(<"$policy") == 3.4.4 ]]
    [[ $(jq -er '.services.remnanode.image' "$image_file") == "$initial_image" ]]

    UI_INTERACTIVE=yes
    for failure in FAIL_APPLY FAIL_SAVE; do
        if env_output=$(export "$failure=yes"; update_node force <<< '3.4.5' 2>&1); then exit 1; fi
        grep -Fq 'Восстанавливаю конфигурацию' <<< "$env_output"
        [[ $(<"$policy") == 3.4.4 ]]
        [[ $(jq -er '.services.remnanode.image' "$image_file") == "$initial_image" ]]
    done
    update_node force <<< 'v3.4.5' >/dev/null
    [[ $(<"$policy") == 3.4.5 && $(jq -er '.services.remnanode.image' "$image_file") == remnawave/node:3.4.5@* ]]
    update_node force <<< 'latest' >/dev/null
    [[ -z $(<"$policy") && $(jq -er '.services.remnanode.image' "$image_file") == remnawave/node:3.4.6@* ]]
    : > "$policy_trace"
    apply_combined_updates auto 0 >/dev/null
    grep -Fxq 'resolve latest' "$policy_trace"
    if grep -Fxq apply "$policy_trace"; then exit 1; fi
)
test_node_version_policy

# Standalone settings can contain a panel port without any installed node.
rm -- "$CONFIG_DIR/node.json"
touch "$CONFIG_DIR/host.json"
load_host_settings() { load_config; }
: > "$trace"
apply_combined_updates manual 0 >/dev/null
if grep -q '^node-' "$trace"; then exit 1; fi
: > "$trace"
external_node=yes apply_combined_updates manual 0 >/dev/null
grep -Fxq 'node-if-needed' "$trace"

psiphon_outbound() {
    printf '%s\n' '{"tag":"psiphon-out","protocol":"socks","settings":{"address":"127.0.0.1","port":1080}}'
}
psiphon_profile '192.0.2.8' | jq -e '
    .outbounds[1].settings == {address:"127.0.0.1",port:1080} and
    .routing.rules[0].ruleTag == "youtube-direct" and .routing.rules[0].outboundTag == "DIRECT" and
    .routing.rules[1].network == "udp" and .routing.rules[1].port == "443" and
    .routing.rules[2].outboundTag == "psiphon-out" and
    all(.routing.rules[1:][]; .localIP == ["192.0.2.8/32"] and
        (.domain | index("geosite:google-gemini")) and
        (.domain | index("domain:geminiweb-pa.clients6.google.com")) and
        (.domain | index("domain:antigravity.google")) and
        ((.domain | index("full:www.google.com")) == null))
' >/dev/null
psiphon_profile 'all' | jq -e '
    .routing.rules[0].ruleTag == "youtube-direct" and
    all(.routing.rules[1:][]; (has("localIP") | not) and (.domain | index("domain:antigravity.google")))
' >/dev/null
psiphon_profile '2001:db8::8' |
    jq -e 'all(.routing.rules[1:][]; .localIP == ["2001:db8::8/128"])' >/dev/null
if psiphon_profile '192.0.2.8 192.0.2.9' >/dev/null 2>&1; then exit 1; fi
original=$(psiphon_profile '192.0.2.8' | jq '.routing.rules += [{outboundTag:"direct"}]')
merged=$(psiphon_profile_merge '192.0.2.9' <<< "$original")
jq -e '(.outbounds | length) == 3 and .routing.rules[3].outboundTag == "direct" and
    all(.routing.rules[1:3][]; .localIP == ["192.0.2.8/32","192.0.2.9/32"])' <<< "$merged" >/dev/null
merged_all=$(psiphon_profile_merge 'all' <<< "$merged")
jq -e 'all(.routing.rules[1:3][]; has("localIP") | not)' <<< "$merged_all" >/dev/null
[[ $(psiphon_profile_merge '192.0.2.9' <<< "$merged") == "$merged" ]]
for tagged in true false; do
    blocked=$(jq --argjson tagged "$tagged" '
        .outbounds[0].tag = "direct"
        | .routing.rules |= (.[0:3] | .[0].outboundTag = "direct" |
            (if $tagged then . else .[1:] |= map(del(.ruleTag)) end) |
            [{ruleTag:"dns", port:"53", outboundTag:"direct"},
             {ruleTag:"default", network:"udp,tcp", outboundTag:"direct"}] + reverse +
            [{ruleTag:"other", outboundTag:"other"}])
    ' <<< "$original")
    reordered=$(psiphon_profile_merge '192.0.2.9' <<< "$blocked")
    jq -e '
        [.routing.rules[] | (.ruleTag // .outboundTag)] as $order |
        $order[0:2] == ["dns","youtube-direct"] and $order[4:] == ["default","other"] and
        [.routing.rules[2:4][].outboundTag] == ["psiphon-quic-block","psiphon-out"] and
        all(.routing.rules[2:4][]; .localIP == ["192.0.2.8/32","192.0.2.9/32"])
    ' <<< "$reordered" >/dev/null
    [[ $(psiphon_profile_merge '192.0.2.9' <<< "$reordered") == "$reordered" ]]
done
ru_merged=$(psiphon_profile_merge '192.0.2.9' --ru <<< "$original")
jq -e '
    [.routing.rules[] | select((.ruleTag // "") | startswith("ru-"))] as $ru |
    ($ru | length) == 4 and
    all($ru[]; .localIP == ["192.0.2.9/32"]) and
    any($ru[]; .domain == ["geosite:category-ru"] and .network == "tcp" and .outboundTag == "psiphon-out") and
    any($ru[]; .ip == ["geoip:ru"] and .network == "tcp" and .outboundTag == "psiphon-out") and
    ([ $ru[] | select(.network == "udp" and .port == "443" and .outboundTag == "psiphon-quic-block") ] | length) == 2 and
    .routing.rules[-1].outboundTag == "direct"
' <<< "$ru_merged" >/dev/null
[[ $(psiphon_profile_merge '192.0.2.9' --ru <<< "$ru_merged") == "$ru_merged" ]]
psiphon_profile_merge all --ru <<< "$ru_merged" | jq -e '
    all(.routing.rules[] | select((.ruleTag // "") | startswith("ru-")); has("localIP") | not)
' >/dev/null
ru_shadowed=$(psiphon_profile all --ru | jq '
    .routing.rules |= ([{type:"field",ruleTag:"dns",port:"53",outboundTag:"DIRECT"},
                       {type:"field",ruleTag:"default",network:"tcp,udp",outboundTag:"DIRECT"}]
        + map(if .ruleTag == "ru-psiphon-tcp-ip" then .domain = null else . end)
        + [{type:"field",ruleTag:"manual",port:"1234",outboundTag:"DIRECT"}])
')
ru_reordered=$(psiphon_profile_merge '192.0.2.9' --ru <<< "$ru_shadowed")
jq -e '
    [.routing.rules[].ruleTag] == ["dns", "youtube-direct", "gemini-psiphon-block-quic", "gemini-psiphon-tcp",
        "ru-psiphon-quic-domain", "ru-psiphon-tcp-domain", "ru-psiphon-quic-ip", "ru-psiphon-tcp-ip", "default", "manual"] and
    all(.routing.rules[] | select(.ruleTag | startswith("ru-")); (has("localIP") | not) and
        (if .ruleTag | endswith("-ip") then (has("domain") | not) and .ip == ["geoip:ru"]
         else (has("ip") | not) and .domain == ["geosite:category-ru"] end))
' <<< "$ru_reordered" >/dev/null
[[ $(psiphon_profile_merge '192.0.2.9' --ru <<< "$ru_reordered") == "$ru_reordered" ]]
ru_new=$(jq '.routing.rules |= map(select(.ruleTag | startswith("ru-") | not))' <<< "$ru_shadowed" |
    psiphon_profile_merge all --ru)
[[ $ru_new == "$ru_reordered" ]]
bad=$(jq '.outbounds[1].settings.port = 1081' <<< "$original")
if psiphon_profile_merge '192.0.2.9' <<< "$bad" >/dev/null 2>&1; then exit 1; fi
printf '%s\n' 'Проверены одно обновление сети, автоматический режим и шаблон Gemini.'
