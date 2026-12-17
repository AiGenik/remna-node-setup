#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=lib/common.sh
source "$PROJECT_DIR/lib/common.sh"
# shellcheck source=lib/node.sh
source "$PROJECT_DIR/lib/node.sh"

fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"' EXIT
NODE_DIR=$fixture/node
NODE_PORT=2222
mkdir -- "$NODE_DIR"

amd64=$(printf 'a%.0s' {1..64})
arm64=$(printf 'b%.0s' {1..64})
jq -n --arg amd64 "sha256:$amd64" --arg arm64 "sha256:$arm64" '{
    schemaVersion: 2,
    mediaType: "application/vnd.oci.image.index.v1+json",
    manifests: [
        {platform: {os: "linux", architecture: "amd64"},
         mediaType: "application/vnd.oci.image.manifest.v1+json", digest: $amd64},
        {platform: {os: "linux", architecture: "arm64"},
         mediaType: "application/vnd.oci.image.manifest.v1+json", digest: $arm64}
    ]
}' > "$fixture/complete.json"
jq 'del(.manifests[1])' "$fixture/complete.json" > "$fixture/amd64.json"

manifest=$fixture/complete.json
latest='{"draft":false,"prerelease":false,"tag_name":"v9.3.4"}'
bare_status=404
prefixed_status=200
bare_release='{"draft":false,"prerelease":false,"tag_name":"9.3.4"}'
prefixed_release=$latest
hash=$(sha256sum < "$manifest")
selected="remnawave/node:v9.3.4@sha256:${hash%% *}"

_node_metadata_get() {
    local output='' headers='' url='' auth='' sum
    while (( $# )); do
        case "$1" in
            --output) output=$2; shift ;;
            --dump-header) headers=$2; shift ;;
            --header) shift; if [[ $1 == @- ]]; then IFS= read -r auth; fi ;;
            --data-urlencode) shift ;;
            https://*) url=$1 ;;
        esac
        shift
    done
    printf '%s\n' "$url" >> "$fixture/requests"
    case "$url" in
        https://api.github.com/repos/remnawave/node/releases/latest)
            printf '%s\n' "$latest" ;;
        https://api.github.com/repos/remnawave/node/releases/tags/9.3.4)
            printf '%s\n' "$bare_release" > "$output"
            printf '%s' "$bare_status"
            ;;
        https://api.github.com/repos/remnawave/node/releases/tags/v9.3.4)
            printf '%s\n' "$prefixed_release" > "$output"
            printf '%s' "$prefixed_status"
            ;;
        https://auth.docker.io/token)
            printf '%s\n' '{"token":"registry-fixture"}' ;;
        https://registry-1.docker.io/v2/remnawave/node/manifests/9.3.4|\
        https://registry-1.docker.io/v2/remnawave/node/manifests/v9.3.4)
            [[ $auth == 'Authorization: Bearer registry-fixture' ]] || return 1
            [[ ${registry_down:-no} != yes ]] || return 22
            cp -- "$manifest" "$output"
            sum=$(sha256sum < "$manifest")
            printf 'docker-content-digest: sha256:%s\r\n' "${override_hash:-${sum%% *}}" > "$headers"
            ;;
        *) return 1 ;;
    esac
}

# Only semantic comparison needs a Linux command, which is stubbed on macOS.
dpkg() {
    [[ $1 == --compare-versions && $3 == ge ]] || return 2
    python3 - "$2" "$4" <<'PY'
import sys

def version(value):
    return tuple(map(int, value.split(".")))

sys.exit(version(sys.argv[1]) < version(sys.argv[2]))
PY
}

[[ $(node_release_image) == "$selected" ]]

[[ $(node_version_input latest) == '' ]]
[[ $(node_version_input v9.3.4) == 9.3.4 ]]
for invalid in 9.03.4 9.3 9.3.4-rc1 ../9.3.4 remnawave/node:9.3.4; do
    if node_release_image "$invalid" 2>/dev/null; then exit 1; fi
done

bare_endpoint=https://api.github.com/repos/remnawave/node/releases/tags/9.3.4
prefixed_endpoint=https://api.github.com/repos/remnawave/node/releases/tags/v9.3.4
: > "$fixture/requests"
[[ $(node_release_image 9.3.4) == "$selected" ]]
[[ $(head -n 2 "$fixture/requests") == "$bare_endpoint"$'\n'"$prefixed_endpoint" ]]
bare_status=200
: > "$fixture/requests"
[[ $(node_release_image v9.3.4) == "remnawave/node:9.3.4@sha256:${hash%% *}" ]]
[[ $(head -n 1 "$fixture/requests") == "$bare_endpoint" ]]
if grep -Fxq "$prefixed_endpoint" "$fixture/requests"; then exit 1; fi
for rejected in '{"draft":true,"prerelease":false,"tag_name":"9.3.4"}' \
                '{"draft":false,"prerelease":true,"tag_name":"9.3.4"}' \
                '{"draft":false,"prerelease":false,"tag_name":"9.4.0"}'; do
    : > "$fixture/requests"
    if bare_release="$rejected" node_release_image 9.3.4 2>/dev/null; then exit 1; fi
    [[ $(< "$fixture/requests") == "$bare_endpoint" ]]
done
: > "$fixture/requests"
if bare_status=429 node_release_image 9.3.4 2>/dev/null; then exit 1; fi
[[ $(< "$fixture/requests") == "$bare_endpoint" ]]
: > "$fixture/requests"
if bare_status=404 prefixed_status=404 node_release_image 9.3.4 2>/dev/null; then exit 1; fi
[[ $(< "$fixture/requests") == "$bare_endpoint"$'\n'"$prefixed_endpoint" ]]
bare_status=404

latest='{"draft":false,"prerelease":true,"tag_name":"v9.3.4"}'
if node_release_image 2>/dev/null; then exit 1; fi
latest='{"draft":false,"prerelease":false,"tag_name":"v9.3.4-rc1"}'
if node_release_image 2>/dev/null; then exit 1; fi
latest='{"draft":false,"prerelease":false,"tag_name":"v9.3.4"}'

registry_down=yes
if node_release_image 2>/dev/null; then exit 1; fi
unset registry_down
override_hash=$arm64
if node_release_image 2>/dev/null; then exit 1; fi
unset override_hash
manifest=$fixture/amd64.json
if node_release_image 2>/dev/null; then exit 1; fi
manifest=$fixture/complete.json

: > "$fixture/requests"
_node_render_compose "remnawave/node:9.4.0@sha256:$arm64"
if node_release_image 2>/dev/null; then exit 1; fi
[[ $(< "$fixture/requests") == https://api.github.com/repos/remnawave/node/releases/latest ]]
: > "$fixture/requests"
if node_release_image 9.3.4 2>/dev/null; then exit 1; fi
[[ ! -s $fixture/requests ]]
_node_render_compose "$selected"
[[ $(node_release_image 9.3.4) == "$selected" && ! -s $fixture/requests ]]

(
    # shellcheck source=lib/updates.sh
    source "$PROJECT_DIR/lib/updates.sh"
    CONFIG_DIR=$fixture
    STATE_DIR=$fixture
    ui_section() { :; }
    _updates_github_tag() { version_get version; }
    apt_installed_version() { return 1; }
    timedatectl() { printf 'yes\n'; }
    cat > "$CONFIG_DIR/node.json" <<'JSON'
{"schema":1,"node_domain":"","node_port":2222,"panel_ips":"192.0.2.1","ssh_port":22,"admin_ips":"192.0.2.2",
 "selfsteal":"no","bbr":"no","traffic_guard":"no","node_version":"9.3.4"}
JSON
    latest='{"draft":false,"prerelease":false,"tag_name":"v9.4.0"}'
    versions=$(show_versions)
    grep -Eq 'Remnawave Node / Xray[[:space:]]+9\.3\.4[[:space:]]+9\.4\.0[[:space:]]+Закреплена$' <<< "$versions"

    jq 'del(.node_version)' "$CONFIG_DIR/node.json" > "$fixture/legacy-node.json"
    mv -- "$fixture/legacy-node.json" "$CONFIG_DIR/node.json"
    latest=$prefixed_release
    versions=$(show_versions)
    grep -Eq 'Remnawave Node / Xray[[:space:]]+9\.3\.4[[:space:]]+9\.3\.4[[:space:]]+✓ актуален$' <<< "$versions"

    # An external node keeps its own version policy even if a stale pin exists.
    jq '.node_version = "9.3.4"' "$CONFIG_DIR/node.json" > "$fixture/pinned-node.json"
    mv -- "$fixture/pinned-node.json" "$CONFIG_DIR/node.json"
    _node_owned_config() { return 1; }
    _node_external_inspect() { _NODE_EXT_VERSION=latest; }
    versions=$(show_versions)
    grep -Eq 'Remnawave Node / Xray[[:space:]]+latest[[:space:]]+9\.3\.4[[:space:]]+внешний$' <<< "$versions"
)

# Existing distribution engines should gain their own Compose plugin without
# replacing Docker or mixing package repositories.
(
    # shellcheck disable=SC2317,SC2329 # command -v checks the Docker CLI.
    docker() { return 99; }
    _node_docker() {
        [[ $* == info ]] || { [[ $* == 'compose version' && -s $fixture/plugin ]]; }
    }
    apt_installed_version() { if [[ $1 == "$engine" ]]; then printf '1\n'; fi; }
    apt_install_current() { printf '%s\n' "$@" > "$fixture/plugin"; }
    release_host_platform() { printf '%s\n' "$platform_name"; }
    engine=docker.io
    platform_name='ubuntu noble'
    node_prepare_docker
    [[ $(< "$fixture/plugin") == docker-compose-v2 ]]
    rm -- "$fixture/plugin"
    platform_name='ubuntu resolute'
    node_prepare_docker
    [[ $(< "$fixture/plugin") == docker-compose-v2 ]]
    rm -- "$fixture/plugin"
    platform_name='debian trixie'
    node_prepare_docker
    [[ $(< "$fixture/plugin") == docker-compose ]]
    rm -- "$fixture/plugin"
    engine=docker-ce-cli
    node_prepare_docker
    [[ $(< "$fixture/plugin") == docker-compose-plugin ]]
)

(
    # A slow first boot reached the listening socket on the 58th check.
    attempts=0
    node_verify() { attempts=$((attempts + 1)); (( attempts == 58 )); }
    sleep() { SECONDS=$((SECONDS + 1)); }
    _node_wait_ready
    [[ $attempts == 58 ]]
    attempts=0
    node_verify() { attempts=$((attempts + 1)); return 1; }
    if _node_wait_ready 2>/dev/null; then exit 1; fi
    (( attempts > 100 && attempts <= 120 ))
)

previous="remnawave/node:9.2.0@sha256:$amd64"
_node_render_compose "$previous"
jq '.services.remnanode.volumes = ["node-data:/var/log/remna"] |
    .volumes = {"node-data":{}} | .services.metrics = {image:"example/metrics:1"}' \
    "$NODE_DIR/compose.yaml" > "$fixture/custom.json"
mv -- "$fixture/custom.json" "$NODE_DIR/compose.yaml"
node_preflight() { return 0; }
storage_guard() { [[ $1 == image ]]; }
node_prepare_docker() { return 0; }
_node_wait_ready() { return 0; }
_node_compose() { return 0; }
docker() { return 99; }
_node_docker() {
    if [[ $1 == image && $2 == inspect ]]; then return 1; fi
    if [[ $1 == pull && $# == 2 ]]; then printf '%s\n' "$2" >> "$fixture/pulls"; else return 1; fi
}

NODE_SELECTED_IMAGE=$(node_release_image)
: > "$fixture/requests"
node_prepare_image
node_apply ""
[[ ! -s $fixture/requests ]]
[[ $(< "$fixture/pulls") == "$selected" ]]
[[ $(jq -er '.services.remnanode.image' "$NODE_DIR/compose.yaml") == "$selected" ]]
jq -e '.services.remnanode.volumes == ["node-data:/var/log/remna"] and .volumes["node-data"] == {} and
    .services.metrics.image == "example/metrics:1"' "$NODE_DIR/compose.yaml" >/dev/null

_node_render_compose "$previous"
node_restore_runtime running
[[ $(tail -n 1 "$fixture/pulls") == "$previous" && ! -s $fixture/requests ]]

printf '%s\n' 'node-image-updates OK'
