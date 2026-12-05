#!/usr/bin/env bash
set -Eeuo pipefail

PROJECT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=lib/release.sh
source "$PROJECT_DIR/lib/release.sh"
fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"' EXIT

CONFIG_DIR="$fixture/etc"
RELEASE_ROOT="$fixture/opt"
RELEASE_COMMAND="$fixture/active-command"
RELEASE_LOCK="$fixture/lock"
mkdir -- "$CONFIG_DIR"
printf 'example/remna-node-setup\n' > "$CONFIG_DIR/release-repository"

fixture_payload() {
    local directory=$1 version=$2
    mkdir -p -- "$directory/lib"
    printf '{"version": "%s"}\n' "$version" > "$directory/versions.json"
    cp -- "$PROJECT_DIR/install.sh" "$directory/"
    cat > "$directory/remna-node-setup" <<'PAYLOAD'
#!/usr/bin/env bash
if [[ ${1:-} == --version ]]; then jq -r .version "$(dirname "$(realpath -- "$0")")/versions.json"; exit; fi
[[ "${1:-}" == --self-test ]] || exit 2
if [[ "${0##*/}" == active-command ]]; then
    test ! -e "$(dirname "$(realpath -- "$0")")/lib/invalid-active"
fi
PAYLOAD
    chmod 0755 "$directory/remna-node-setup"
}

fixture_archive() {
    local version=$1 digest
    local payload="$fixture/remote-$version"
    fixture_payload "$payload" "$version"
    if [[ "${2:-}" == broken ]]; then
        touch "$payload/lib/invalid-active"
    fi
    tar -czf "$fixture/$RELEASE_ARCHIVE" -C "$payload" remna-node-setup install.sh lib versions.json
    digest=$(sha256sum "$fixture/$RELEASE_ARCHIVE")
    jq -n --arg tag "v$version" --arg name "$RELEASE_ARCHIVE" --arg hash "sha256:${digest%% *}" '
        {draft:false, prerelease:false, tag_name:$tag, assets:[{name:$name,digest:$hash}]}
    ' > "$fixture/release.json"
}

# Подменяем только скачивание. Проверку SHA, распаковку, активацию и откат выполняет сам установщик.
release_curl() {
    if [[ "$1" == -H ]]; then
        cp -- "$fixture/release.json" "$4"
    else
        cp -- "$fixture/${3##*/}" "$2"
    fi
}

cp -- "$PROJECT_DIR/remna-ssh" "$fixture/remna-ssh"
(cd "$fixture" && sha256sum remna-ssh > remna-ssh.sha256)
release_install_client "$fixture/client/bin"
cmp -s "$PROJECT_DIR/remna-ssh" "$fixture/client/bin/remna-ssh"
[[ -x "$fixture/client/bin/remna-ssh" ]]
[[ "$fixture/client/bin/rns" -ef "$fixture/client/bin/remna-ssh" ]]
rm -- "$fixture/client/bin/rns"
printf 'manual command\n' > "$fixture/client/bin/rns"
release_install_client "$fixture/client/bin" | grep -Fq 'Имя'
[[ $(< "$fixture/client/bin/rns") == 'manual command' ]]
printf 'повреждение\n' >> "$fixture/remna-ssh"
if release_install_client "$fixture/client/bin" >/dev/null 2>&1; then
    printf 'Повреждённый помощник принят.\n' >&2
    exit 1
fi
cmp -s "$PROJECT_DIR/remna-ssh" "$fixture/client/bin/remna-ssh"

# Run the published shell bootstrap with redirected stdin and no controlling
# terminal. Its temporary installer must be removed after the child returns.
mkdir "$fixture/mocks" "$fixture/home" "$fixture/downloads"
cat > "$fixture/mocks/curl" <<'STUB'
#!/usr/bin/env bash
cat > "${!#}" <<'INSTALLER'
[[ $1 == --client ]] || exit 1
mkdir -p "$HOME/.local/bin"
printf '%s\n' '#!/usr/bin/env bash' '[[ $* == "--client root@test-vps" ]]' > "$HOME/.local/bin/remna-ssh"
chmod 0755 "$HOME/.local/bin/remna-ssh"
INSTALLER
STUB
chmod 0755 "$fixture/mocks/curl"
env HOME="$fixture/home" TMPDIR="$fixture/downloads" PATH="$fixture/mocks:$PATH" \
    setsid --wait bash "$PROJECT_DIR/i" --client root@test-vps </dev/null
[[ -z $(ls -A "$fixture/downloads") ]]

# A detached helper can keep the descriptor after its parent exits. Release an
# orderly operation; retain exclusion if an unjoined writer is still running.
# shellcheck disable=SC2317,SC2329 # The fixture callbacks run inside release_run_locked.
(
    RELEASE_LOCK=$fixture/worker-test.lock
    pid_file=$fixture/worker-test.pid
    trap 'if [[ -s $pid_file ]]; then kill "$(<"$pid_file")" 2>/dev/null || :; fi' EXIT
    launch_helper() {
        sleep 30 >/dev/null 2>&1 &
        printf '%s\n' "$!" > "$pid_file"
    }
    unfinished_worker() {
        release_worker_record start
        launch_helper
        return 1
    }
    (release_acquire_lock && release_run_locked launch_helper)
    kill -0 "$(<"$pid_file")"
    flock -n "$RELEASE_LOCK" true
    kill "$(<"$pid_file")"
    if (release_acquire_lock && release_run_locked unfinished_worker); then exit 1; fi
    if flock -n "$RELEASE_LOCK" true; then exit 1; fi
    kill "$(<"$pid_file")"
    flock -w 2 "$RELEASE_LOCK" true
    rm -f -- "$pid_file"
)

release_acquire_lock nowait
if (exec 9<&-; release_acquire_lock nowait) 2>/dev/null; then
    printf 'Параллельная команда смогла получить блокировку.\n' >&2
    exit 1
fi
umask 077
fixture_payload "$fixture/local" 0.1.0
stage=$(release_create_stage)
release_prepare_local "$fixture/local" "$stage"
release_activate "$stage" "$(<"$stage/version")"
local_target=$(readlink -- "$RELEASE_ROOT/current")
[[ $(stat -c %a "$stage") == 700 ]]
[[ $(stat -c %a "$local_target/remna-node-setup") == 755 ]]

ln -s -- "$RELEASE_ROOT/releases/0.0.9" "$RELEASE_ROOT/previous"
if release_rollback >/dev/null 2>&1; then exit 1; fi

fixture_archive 0.1.1
release_update v0.1.1
remote_target=$(readlink -- "$RELEASE_ROOT/current")
[[ "$remote_target" == "$RELEASE_ROOT/releases/0.1.1" ]]
[[ $(stat -c %a "$remote_target/remna-node-setup") == 755 ]]
[[ $(stat -c %a "$remote_target/lib") == 755 ]]
[[ $(stat -c %a "$remote_target/versions.json") == 644 ]]
# Already installed releases from an older update can have the same digest but
# private file modes. Fix them even when the version already matches.
chmod 700 "$remote_target/remna-node-setup" "$remote_target/lib"
chmod 600 "$remote_target/versions.json"
release_update
[[ $(stat -c %a "$remote_target/remna-node-setup") == 755 ]]
[[ $(stat -c %a "$remote_target/lib") == 755 ]]
[[ $(stat -c %a "$remote_target/versions.json") == 644 ]]
[[ "$(readlink -- "$RELEASE_ROOT/previous")" == "$local_target" ]]

# A relative, manually created link to the same manager is a valid entry point.
ln -sfn "opt/current/remna-node-setup" "$RELEASE_COMMAND"
ln -sfn "releases/0.1.1" "$RELEASE_ROOT/current"
release_update

# Reinstall the same verified release even when its manifest is missing. Keep
# the prior working rollback point and reuse the repaired copy on later runs.
rm "$remote_target/versions.json"
release_update
remote_target=$(readlink -- "$RELEASE_ROOT/current")
[[ $remote_target == "$RELEASE_ROOT/releases/0.1.1-repair."* ]]
[[ $(jq -r '.version' "$remote_target/versions.json") == 0.1.1 ]]
[[ "$(readlink -- "$RELEASE_ROOT/previous")" == "$local_target" ]]
release_update
[[ "$(readlink -- "$RELEASE_ROOT/current")" == "$remote_target" ]]

rm -- "$remote_target/.archive-digest"
release_update
remote_target=$(readlink -- "$RELEASE_ROOT/current")
[[ -s $remote_target/.archive-digest ]]
[[ "$(readlink -- "$RELEASE_ROOT/previous")" == "$local_target" ]]
fixture_archive 0.1.0
stage=$(release_create_stage)
release_fetch example/remna-node-setup '' "$stage" if-newer
[[ ! -e "$stage/$RELEASE_ARCHIVE" && ! -e "$stage/version" ]]
if release_update >/dev/null 2>&1; then
    printf 'Обновление latest понизило версию.\n' >&2
    exit 1
fi
[[ "$(readlink -- "$RELEASE_ROOT/current")" == "$remote_target" ]]

fixture_archive 0.1.1
stage=$(release_create_stage)
release_fetch example/remna-node-setup '' "$stage" if-newer
[[ ! -e "$stage/$RELEASE_ARCHIVE" && ! -e "$stage/version" ]]
printf 'повреждение\n' >> "$fixture/$RELEASE_ARCHIVE"
if release_update >/dev/null 2>&1; then
    printf 'Повреждённый архив принят.\n' >&2
    exit 1
fi
[[ "$(readlink -- "$RELEASE_ROOT/current")" == "$remote_target" ]]

fixture_archive 0.1.2 broken
if release_update v0.1.2 >/dev/null 2>&1; then
    printf 'Неисправный выпуск активирован.\n' >&2
    exit 1
fi
[[ "$(readlink -- "$RELEASE_ROOT/current")" == "$remote_target" ]]
[[ "$(readlink -- "$RELEASE_ROOT/previous")" == "$local_target" ]]

release_rollback
[[ "$(readlink -- "$RELEASE_ROOT/current")" == "$local_target" ]]
printf 'Проверки установки, обновления, блокировки и отката пройдены.\n'
