#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"' EXIT
CONFIG_DIR="$fixture/config"
STATE_DIR="$fixture/state"
BACKUP_DIR="$fixture/backups"
NODE_DIR="$fixture/node"
NODE_SECRET="$CONFIG_DIR/secret"
mkdir -p -- "$STATE_DIR" "$BACKUP_DIR"

# shellcheck source=lib/common.sh
source "$PROJECT_DIR/lib/common.sh"
# shellcheck source=lib/security.sh
source "$PROJECT_DIR/lib/security.sh"
# shellcheck source=lib/node.sh
source "$PROJECT_DIR/lib/node.sh"
# shellcheck source=lib/transaction.sh
source "$PROJECT_DIR/lib/transaction.sh"

SNAPSHOT_NETWORK=()
expected_ufw_state=unknown
ufw() {
    case $expected_ufw_state in
        unknown) return 1 ;;
        malformed) printf '%s\n' 'unexpected status' ;;
        *) printf 'Status: %s\n' "$expected_ufw_state" ;;
    esac
}
active() { printf 'no\n'; }
enabled() { printf 'no\n'; }
traffic_guard_capture_runtime() { :; }
security_ufw_boot_state() { printf 'masked\n'; }
ssh_context() { printf '192.0.2.1 10100 198.51.100.1 2202\n'; }
disarm_rollback() { rm -f -- "$PENDING_FILE"; }

if capture_snapshot network; then exit 1; fi
expected_ufw_state=malformed
if capture_snapshot network; then exit 1; fi
[[ -z $(find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -print -quit) ]]
expected_ufw_state=active
id=$(capture_snapshot network)
[[ $(< "$BACKUP_DIR/$id/ufw.active") == yes ]]
[[ $(< "$BACKUP_DIR/$id/ufw.boot") == masked ]]
expected_ufw_state=inactive
inactive_id=$(capture_snapshot network)
[[ $(< "$BACKUP_DIR/$inactive_id/ufw.active") == no ]]

live="$fixture/policy"
mkdir -p -- "$fixture/restore/files$fixture" "$live"
printf 'live\n' > "$live/rule"
mkdir -- "$fixture/restore/files$live"
printf 'saved\n' > "$fixture/restore/files$live/rule"
cp() { return 1; }
if path_restore "$fixture/restore" "$live"; then exit 1; fi
[[ $(< "$live/rule") == live ]]
unset -f cp
path_restore "$fixture/restore" "$live"
[[ $(< "$live/rule") == saved ]]

# v0.1 snapshots had no host.json or VPN migration metadata.
mkdir -p "$CONFIG_DIR"
printf 'keep\n' > "$CONFIG_DIR/host.json"
path_restore "$fixture/restore" "$CONFIG_DIR/host.json"
[[ $(< "$CONFIG_DIR/host.json") == keep ]]

mkdir "$fixture/new-snapshot"
path_snapshot "$fixture/new-snapshot" "$live" "$CONFIG_DIR/vpn-port.json"
touch "$CONFIG_DIR/vpn-port.json"
path_restore "$fixture/new-snapshot" "$CONFIG_DIR/host.json" "$CONFIG_DIR/vpn-port.json"
[[ ! -e $CONFIG_DIR/vpn-port.json && -s $CONFIG_DIR/host.json ]]
rm -rf -- "$fixture/new-snapshot/files$live"
if path_restore "$fixture/new-snapshot" "$live"; then exit 1; fi
[[ $(< "$live/rule") == saved ]]
(
    path_snapshot() { return 1; }
    count=$(find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 | wc -l)
    if capture_snapshot config; then exit 1; fi
    [[ $(find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 | wc -l) == "$count" ]]
)

IFS= read -r boot < /proc/sys/kernel/random/boot_id
printf '%s 1000\n' "$boot" > "$BACKUP_DIR/$id/network-applied"
printf '%s\n' "$id" > "$PENDING_FILE"
ssh_context() { printf '192.0.2.1 10200 198.51.100.1 2202\n'; }
expected_transport=999
ssh_transport_start() { printf '%s\n' "$expected_transport"; }
if confirm_network; then exit 1; fi
[[ -s $PENDING_FILE ]]
expected_transport=1001
ticket=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
other_ticket=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
if confirm_network "$ticket"; then exit 1; fi
printf '%s\n' "$ticket" > "$BACKUP_DIR/$id/ssh-ticket"
if confirm_network "$other_ticket"; then exit 1; fi
expected_transport=999
if confirm_network "$ticket"; then exit 1; fi
expected_transport=
if confirm_network "$ticket"; then exit 1; fi
[[ -s $PENDING_FILE ]]
expected_transport=1001
confirm_network "$ticket"
[[ ! -e $PENDING_FILE ]]

printf '%s\n' "$id" > "$PENDING_FILE"
printf '\n' > "$BACKUP_DIR/$id/initiator-ssh"
ssh_context() { :; }
expected_transport=
if confirm_network; then exit 1; fi
[[ -s $PENDING_FILE ]]
expected_transport=1001
confirm_network
[[ ! -e $PENDING_FILE ]]

# A pre-install v0.1 snapshot can be restored on a host without Docker.
(
    old_id=20000101T010000Z-legacy
    mkdir -p "$BACKUP_DIR/$old_id/files"
    printf 'node\n' > "$BACKUP_DIR/$old_id/scopes"
    node_restore_runtime() { [[ $1 == missing ]]; }
    SNAPSHOT_NODE=("$NODE_DIR/compose.yaml")
    restore_snapshot "$old_id" node
)

# Old firewall must wait for the new node listener to stop.
restore_trace=$fixture/restore-trace
(
    mkdir -p "$NODE_DIR"
    printf 'live\n' > "$NODE_DIR/compose.yaml"
    printf 'stopped\n' > "$BACKUP_DIR/$id/node-runtime"
    if restore_snapshot "$id" 'node network'; then exit 1; fi
    [[ $(< "$NODE_DIR/compose.yaml") == live ]]
    mkdir -p "$BACKUP_DIR/$id/files$NODE_DIR"
    printf '%s\n' '{"name":"remna-node-setup","services":{"remnanode":{"container_name":"remnanode"}}}' > "$BACKUP_DIR/$id/files$NODE_DIR/compose.yaml"
    # shellcheck disable=SC2317,SC2329 # Called by restore_snapshot through restore_step.
    node_stop_for_network_restore() { printf 'stop %s\n' "$2" >> "$restore_trace"; }
    path_restore() { printf 'files\n' >> "$restore_trace"; }
    # shellcheck disable=SC2317,SC2329 # Called by restore_snapshot through restore_step.
    restore_network() { printf 'firewall\n' >> "$restore_trace"; }
    node_restore_runtime() { printf 'container %s\n' "$1" >> "$restore_trace"; }
    restore_snapshot "$id" 'node network'
)
diff -u <(printf '%s\n' 'stop stopped' files firewall 'container stopped') "$restore_trace"

arm_rollback() { printf '%s\n' "$1" > "$PENDING_FILE"; }
restore_snapshot() {
    if network_group_running "$(< "$fixture/worker")"; then
        printf '%s\n' 'Rollback started before mutating processes exited.' >&2
        return 1
    fi
    touch "$fixture/restored"
}
mutate() {
    printf '%s\n' "$BASHPID" > "$fixture/worker"
    (sleep 3; touch "$fixture/late-write") &
    wait
}
NETWORK_APPLY_LIMIT=1
NETWORK_RESTORE_LIMIT=5
result=0
run_change network mutate || result=$?
[[ $result == 124 && -e $fixture/restored && ! -e $fixture/late-write && ! -e $PENDING_FILE ]]

run_change network --verified-network true
[[ ! -e $PENDING_FILE ]]

(
    UI_INSTALL_CANCEL_FILE=$fixture/cancel
    ui_install_tick() {
        if [[ -e $fixture/phase-started ]]; then ui_install_input q || :; fi
        sleep .1
    }
    # shellcheck disable=SC2317,SC2329 # Called by run_change in the network worker.
    apply_installation() {
        printf '%s\n' "$BASHPID" > "$fixture/worker"
        touch "$fixture/phase-started"
        sleep .4
        [[ -s $UI_INSTALL_CANCEL_FILE ]] || return 1
        touch "$fixture/phase-completed"
    }
    rm -f -- "$fixture/restored"
    NETWORK_APPLY_LIMIT=5
    result=0
    run_change network apply_installation || result=$?
    [[ $result == 130 && -e $fixture/phase-completed && -e $fixture/restored && ! -e $PENDING_FILE ]]
)

printf '%s\n' 'Проверены таймер процесса, последовательность отката, состояние UFW и свежий транспорт SSH.'
