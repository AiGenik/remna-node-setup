#!/usr/bin/env bash

_node_project=remna-node-setup
_node_apt_key=/etc/apt/keyrings/remna-node-setup-docker.asc
_node_apt_source=/etc/apt/sources.list.d/remna-node-setup-docker.sources

_node_docker() {
    env -u DOCKER_HOST -u DOCKER_CONTEXT docker --host unix:///var/run/docker.sock "$@" 9<&-
}

_node_owned_config() {
    local file=${1:-$NODE_DIR/compose.yaml}
    [[ -f $file && ! -L $file ]] &&
        jq -e --arg name "$_node_project" '.name == $name and .services.remnanode.container_name == "remnanode"' \
            "$file" >/dev/null 2>&1
}

_node_owns_listeners() {
    local listeners=$1 pids
    [[ -n $listeners ]] || return 1
    pids=$(_node_docker top remnanode -eo pid 2>/dev/null) || return 1
    pids=${pids//$'\n'/ }
    awk -v pids="$pids" '
        BEGIN {
            split(pids, listed, /[[:space:]]+/)
            for (i in listed)
                if (listed[i] ~ /^[0-9]+$/) owned[listed[i]] = 1
        }
        {
            seen = 0
            while (match($0, /pid=[0-9]+,/)) {
                pid = substr($0, RSTART + 4, RLENGTH - 5)
                if (!(pid in owned)) foreign = 1
                $0 = substr($0, RSTART + RLENGTH)
                seen = 1
            }
            if (!seen) foreign = 1
        }
        END { exit (NR == 0 || foreign) }
    ' <<< "$listeners"
}

node_preflight() {
    local current_port owner listeners
    if [[ ${ADOPT_EXTERNAL_NODE:-no} != yes ]] && ! _node_owned_config && _node_compose_paths >/dev/null; then
        fail "Найдена сторонняя нода в /opt/remnanode. См. раздел о существующей ноде в документации."
        return 1
    fi
    if [[ -L $NODE_DIR ]]; then
        fail "Путь $NODE_DIR уже используется."
        return 1
    fi
    current_port=""
    if [[ -e $NODE_DIR/compose.yaml || -L $NODE_DIR/compose.yaml ]]; then
        _node_owned_config "$NODE_DIR/compose.yaml" || { fail "В $NODE_DIR найдена сторонняя конфигурация Compose."; return 1; }
        current_port=$(jq -er '.services.remnanode.environment.NODE_PORT' "$NODE_DIR/compose.yaml") || return 1
    elif [[ -d $NODE_DIR ]] && [[ -n $(find "$NODE_DIR" -mindepth 1 -maxdepth 1 -print -quit) ]]; then
        fail "Каталог $NODE_DIR занят. См. раздел о существующей ноде в документации."
        return 1
    fi
    if command -v docker >/dev/null; then
        if ! _node_docker info >/dev/null 2>&1; then
            fail "Docker уже установлен. Для продолжения нужен работающий локальный Docker Engine."
            return 1
        fi
        owner=$(_node_docker container inspect --format '{{index .Config.Labels "com.docker.compose.project"}}' remnanode 2>/dev/null) || owner=""
        if [[ ${ADOPT_EXTERNAL_NODE:-no} != yes ]] && { [[ -n $owner && $owner != "$_node_project" ]] ||
            { [[ -z $owner ]] && _node_docker container inspect remnanode >/dev/null 2>&1; }; }; then
            fail "Найден сторонний контейнер remnanode. См. раздел о существующей ноде в документации."
            return 1
        fi
    fi
    listeners=$(ss -H -ltnp "sport = :$NODE_PORT") || return 1
    if [[ -n $listeners ]] && { [[ $current_port != "$NODE_PORT" && ${ADOPT_EXTERNAL_NODE:-no} != yes ]] || ! _node_owns_listeners "$listeners"; }; then
        fail "Порт ноды $NODE_PORT уже занят."
        return 1
    fi
    return 0
}

# APT retains the engine and its repository if a later application step fails.
node_prepare_docker() {
    local architecture key_dir fingerprint package status platform distro suite
    if command -v docker >/dev/null; then
        _node_docker info >/dev/null 2>&1 || { fail "Запустите локальный Docker Engine."; return 1; }
        if _node_docker compose version >/dev/null 2>&1; then return 0; fi
        if [[ -n $(apt_installed_version docker-ce-cli) ]]; then
            package=docker-compose-plugin
        elif [[ -n $(apt_installed_version docker.io) || -n $(apt_installed_version docker-cli) ]]; then
            platform=$(release_host_platform /etc/os-release) || return
            case "$platform" in
                'ubuntu noble'|'ubuntu resolute') package=docker-compose-v2 ;;
                "debian trixie") package=docker-compose ;;
                *) fail "Для установленного Docker нужен плагин Compose v2."; return 1 ;;
            esac
        else
            fail "Для установленного Docker нужен плагин Compose v2."
            return 1
        fi
        apt_install_current "$package" && _node_docker compose version >/dev/null
        return
    fi
    architecture=$(dpkg --print-architecture) || return 1
    case $architecture in
        amd64|arm64) ;;
        *) fail "Образ ноды поддерживает amd64 и arm64."; return 1 ;;
    esac
    platform=$(release_host_platform /etc/os-release) || return 1
    read -r distro suite <<< "$platform"
    for package in docker.io containerd runc; do
        status=$(dpkg-query -W -f='${db:Status-Abbrev}' "$package" 2>/dev/null) || status=""
        if [[ $status == ii* ]]; then
            fail "Уже установлен пакет $package. Настрой совместимый Docker Engine вручную."
            return 1
        fi
    done
    apt_install_missing ca-certificates curl gpg || return 1
    install -d -m 0755 /etc/apt/keyrings || return 1
    key_dir=$(mktemp -d) || return 1
    if ! curl --fail --silent --show-error --location --max-time 30 \
        "https://download.docker.com/linux/$distro/gpg" -o "$key_dir/key.asc"; then
        rm -rf -- "$key_dir"
        return 1
    fi
    fingerprint=$(gpg --batch --homedir "$key_dir" --with-colons --show-keys "$key_dir/key.asc" 9<&- 2>/dev/null |
        awk -F: '$1 == "pub" { primary = 1; next } primary && $1 == "fpr" { print $10; primary = 0 }') ||
        fingerprint=""
    if command -v gpgconf >/dev/null 2>&1; then
        gpgconf --homedir "$key_dir" --kill all 9<&- >/dev/null 2>&1 || :
    fi
    if [[ $fingerprint != 9DC858229FC7DD38854AE2D88D81803C0EBFCD88 ]]; then
        rm -rf -- "$key_dir"
        fail "Отпечаток ключа репозитория Docker отличается от ожидаемого."
        return 1
    fi
    if ! install -m 0644 "$key_dir/key.asc" "$_node_apt_key"; then
        rm -rf -- "$key_dir"
        return 1
    fi
    rm -rf -- "$key_dir"
    cat >"$_node_apt_source" <<EOF_APT || return 1
Types: deb
URIs: https://download.docker.com/linux/$distro
Suites: $suite
Components: stable
Architectures: $architecture
Signed-By: $_node_apt_key
EOF_APT
    chmod 0644 "$_node_apt_source" || return 1
    apt_install_current docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin ||
        return 1
    systemctl enable --now docker.service || return 1
    _node_docker compose version >/dev/null
}

_node_compose() (
    local secret_file=$CONFIG_DIR/node.secret
    local REMNA_NODE_SECRET
    if [[ ! -s $secret_file || -L $secret_file ]] || [[ $(stat -c '%u %a' "$secret_file") != '0 600' ]]; then
        fail "Файл ключа ноды должен принадлежать root и иметь права 0600."
        return 1
    fi
    REMNA_NODE_SECRET=$(<"$secret_file")
    if [[ -z $REMNA_NODE_SECRET || $REMNA_NODE_SECRET == *$'\r'* || $REMNA_NODE_SECRET == *$'\n'* ]]; then
        fail "Ключ ноды должен быть одной непустой строкой."
        return 1
    fi
    export REMNA_NODE_SECRET
    _node_docker compose --project-name "$_node_project" --project-directory "$NODE_DIR" \
        --env-file /dev/null --file "$NODE_DIR/compose.yaml" "$@"
)

_node_render_compose() {
    local image=$1 stage
    stage=$(mktemp "$NODE_DIR/.compose.XXXXXX") || return 1
    if _node_owned_config; then
        if ! jq --arg image "$image" --arg port "$NODE_PORT" '
            .services.remnanode.image = $image |
            .services.remnanode.environment.NODE_PORT = $port |
            .services.remnanode.environment.SECRET_KEY = "${REMNA_NODE_SECRET:?missing node secret}"
        ' "$NODE_DIR/compose.yaml" > "$stage" || ! mv -f -- "$stage" "$NODE_DIR/compose.yaml"; then
            rm -f -- "$stage"
            return 1
        fi
        return 0
    fi
    if ! jq -n --arg name "$_node_project" --arg image "$image" --arg port "$NODE_PORT" '{
        name: $name,
        services: {
            remnanode: {
                image: $image,
                container_name: "remnanode",
                hostname: "remnanode",
                network_mode: "host",
                restart: "unless-stopped",
                environment: {
                    NODE_PORT: $port,
                    SECRET_KEY: "${REMNA_NODE_SECRET:?missing node secret}"
                },
                logging: {driver: "json-file", options: {"max-size": "10m", "max-file": "3"}}
            }
        }
    }' >"$stage" || ! mv -f -- "$stage" "$NODE_DIR/compose.yaml"; then
        rm -f -- "$stage"
        return 1
    fi
}

node_verify() {
    local port expected state listeners owner
    _node_owned_config || return 1
    port=$(jq -er '.services.remnanode.environment.NODE_PORT' "$NODE_DIR/compose.yaml") || return 1
    expected=$(jq -er '.services.remnanode.image' "$NODE_DIR/compose.yaml") || return 1
    read -r owner state < <(_node_docker container inspect \
        --format '{{index .Config.Labels "com.docker.compose.project"}} {{.State.Status}}' remnanode 2>/dev/null) || return 1
    [[ $owner == "$_node_project" && $state == running ]] || return 1
    [[ $(_node_docker container inspect --format '{{.Config.Image}}' remnanode 2>/dev/null) == "$expected" ]] || return 1
    listeners=$(ss -H -ltnp "sport = :$port") || return 1
    _node_owns_listeners "$listeners"
}

_node_wait_ready() {
    # First boot can take over a minute while Ubuntu updates packages.
    # Stop waiting as soon as the expected container owns the port.
    local deadline=$((SECONDS + 120))
    while (( SECONDS < deadline )); do
        if node_verify; then
            return 0
        fi
        sleep 1 || return 1
    done
    fail "Нода не открыла локальный порт вовремя. Проверьте пункт «Логи»."
}

_node_pinned_image_version() {
    local image=$1
    [[ $image =~ ^(docker\.io/)?remnawave/node:v?([0-9]+\.[0-9]+\.[0-9]+)@sha256:[a-f0-9]{64}$ ]] || return 1
    printf '%s\n' "${BASH_REMATCH[2]}"
}

_node_no_downgrade() {
    local candidate=$1 current_image current_version
    if _node_owned_config; then
        current_image=$(jq -er '.services.remnanode.image' "$NODE_DIR/compose.yaml") || return 1
        current_version=$(_node_pinned_image_version "$current_image") ||
            { fail 'Не удалось подтвердить версию установленной ноды по Compose.'; return 1; }
        if ! dpkg --compare-versions "$candidate" ge "$current_version"; then
            fail "Релиз $candidate старше установленной версии $current_version. Понижение пропущено."
            return 1
        fi
    fi
}

_node_metadata_get() {
    curl -q --proto '=https' --fail --silent --show-error --connect-timeout 8 \
        --max-time 25 --max-filesize 2097152 "$@"
}

_node_latest_tag() {
    local release
    release=$(_node_metadata_get --header 'Accept: application/vnd.github+json' \
        https://api.github.com/repos/remnawave/node/releases/latest) ||
        { fail 'Не удалось прочитать стабильный релиз Remnawave Node на GitHub.'; return 1; }
    jq -er '
        select(.draft == false and .prerelease == false)
        | .tag_name | strings | select(test("^v?(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)$"))
    ' <<< "$release" ||
        { fail 'GitHub не вернул стабильный тег Remnawave Node.'; return 1; }
}

node_version_input() {
    local version=${1,,}
    if [[ $version == latest ]]; then
        printf '\n'
        return 0
    fi
    version=${version#v}
    valid_node_version "$version" ||
        { fail 'Укажите стабильную версию Remnawave Node в формате X.Y.Z или latest.'; return 1; }
    printf '%s\n' "$version"
}

_node_release_tag_for_version() (
    local version=$1 tag status body
    body=$(mktemp) || return 1
    trap 'rm -f -- "$body"' EXIT

    for tag in "$version" "v$version"; do
        status=$(_node_metadata_get --no-fail --write-out '%{http_code}' --output "$body" \
            --header 'Accept: application/vnd.github+json' \
            "https://api.github.com/repos/remnawave/node/releases/tags/$tag") ||
            { fail "Не удалось проверить релиз Remnawave Node $version на GitHub."; return 1; }
        case "$status" in
            404) continue ;;
            200)
                jq -e --arg tag "$tag" '.draft == false and .prerelease == false and .tag_name == $tag' \
                    "$body" >/dev/null ||
                    { fail "GitHub не подтвердил стабильный релиз Remnawave Node $tag."; return 1; }
                printf '%s\n' "$tag"
                return 0
                ;;
            *) fail "GitHub вернул HTTP $status при проверке релиза Remnawave Node $tag."; return 1 ;;
        esac
    done
    fail "Стабильный релиз Remnawave Node $version не найден на GitHub."
)

_node_registry_digest() (
    local tag=$1 stage token declared computed
    stage=$(mktemp -d) || return 1
    trap 'rm -rf -- "$stage"' EXIT

    token=$(_node_metadata_get --get --data-urlencode 'service=registry.docker.io' \
        --data-urlencode 'scope=repository:remnawave/node:pull' https://auth.docker.io/token |
        jq -er '.token | strings | select(test("^[A-Za-z0-9._~+/=-]+$"))') ||
        { fail 'Не удалось получить открытый доступ к образу Remnawave Node в Docker Hub.'; return 1; }
    if ! printf 'Authorization: Bearer %s\n' "$token" |
        _node_metadata_get --header @- \
            --header 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
            --dump-header "$stage/headers" --output "$stage/manifest" \
            "https://registry-1.docker.io/v2/remnawave/node/manifests/$tag"; then
        fail "Образ стабильного релиза $tag недоступен в Docker Hub."
        return 1
    fi
    declared=$(awk 'tolower($1) == "docker-content-digest:" { sub(/\r$/, "", $2); print $2 }' "$stage/headers") ||
        return 1
    computed=$(sha256sum < "$stage/manifest") || return 1
    if [[ ! $declared =~ ^sha256:[a-f0-9]{64}$ || $declared != "sha256:${computed%% *}" ]]; then
        fail "Контрольная сумма манифеста образа $tag не совпала."
        return 1
    fi
    if ! jq -e '
        def has_linux($arch):
            any(.manifests[];
                .platform.os == "linux" and .platform.architecture == $arch and
                (.mediaType == "application/vnd.oci.image.manifest.v1+json" or
                 .mediaType == "application/vnd.docker.distribution.manifest.v2+json") and
                (.digest | strings | test("^sha256:[a-f0-9]{64}$")));
        .schemaVersion == 2 and
        (.mediaType == "application/vnd.oci.image.index.v1+json" or
         .mediaType == "application/vnd.docker.distribution.manifest.list.v2+json") and
        (.manifests | type == "array") and has_linux("amd64") and has_linux("arm64")
    ' "$stage/manifest" >/dev/null; then
        fail "Манифест образа $tag не подтверждает Linux amd64 и arm64."
        return 1
    fi
    printf '%s\n' "$declared"
)

node_release_image() {
    local requested tag digest installed
    requested=$(node_version_input "${1:-latest}") || return 1
    if [[ -z $requested ]]; then
        tag=$(_node_latest_tag) || return 1
        _node_no_downgrade "${tag#v}" || return 1
    else
        _node_no_downgrade "$requested" || return 1
        if _node_owned_config; then
            installed=$(jq -er '.services.remnanode.image' "$NODE_DIR/compose.yaml") || return 1
            if [[ $(_node_pinned_image_version "$installed") == "$requested" ]]; then
                printf '%s\n' "$installed"
                return 0
            fi
        fi
        tag=$(_node_release_tag_for_version "$requested") || return 1
    fi
    digest=$(_node_registry_digest "$tag") || return 1
    printf 'remnawave/node:%s@%s\n' "$tag" "$digest"
}

_node_ensure_image_cached() {
    local image=$1
    if ! _node_docker image inspect "$image" >/dev/null 2>&1; then
        storage_guard image || return 1
        _node_docker pull "$image" || return 1
    fi
}

node_prepare_image() {
    local image=${1:-${NODE_SELECTED_IMAGE:-}} version
    if [[ -z $image ]]; then image=$(node_release_image "${NODE_VERSION:-latest}") || return 1; fi
    version=$(_node_pinned_image_version "$image") ||
        { fail 'Требуется стабильный образ remnawave/node с закреплённым SHA-256.'; return 1; }
    _node_no_downgrade "$version" || return 1
    node_prepare_docker || return 1
    _node_ensure_image_cached "$image"
}

_node_adopted_backup_file() {
    printf '%s/adopted-node-backup.json\n' "$STATE_DIR"
}

_node_external_read_secret() {
    local secret=''
    command -v docker >/dev/null 2>&1 || return 1
    secret=$(_node_docker container inspect --format '{{range .Config.Env}}{{println .}}{{end}}' remnanode 2>/dev/null |
        awk -F= '$1 == "SECRET_KEY" { sub(/^[^=]*=/, ""); print; exit }') || return 1
    [[ -n $secret && $secret != *[[:space:]]* ]] || return 1
    printf '%s\n' "$secret"
}

_node_restore_adopted_backup() {
    local file id backup restart running current_name owner
    file=$(_node_adopted_backup_file)
    [[ -f $file && ! -L $file ]] || return 0
    command -v docker >/dev/null 2>&1 || return 1
    id=$(jq -er '.id | strings | select(test("^[a-f0-9]{12,64}$"))' "$file") || return 1
    backup=$(jq -er '.backup | strings | select(test("^remnanode-legacy-[a-f0-9]{12}$"))' "$file") || return 1
    restart=$(jq -er '.restart | strings | select(test("^(no|always|unless-stopped|on-failure(:[0-9]+)?)$"))' "$file") || return 1
    running=$(jq -er '.running | strings | select(. == "true" or . == "false")' "$file") || return 1
    owner=$(_node_docker container inspect --format '{{index .Config.Labels "com.docker.compose.project"}}' remnanode 2>/dev/null || :)
    if [[ $owner == "$_node_project" ]]; then
        _node_docker container rm --force remnanode >/dev/null || return 1
    fi
    if ! current_name=$(_node_docker container inspect --format '{{.Name}}' "$id" 2>/dev/null); then
        rm -f -- "$file"
        return 0
    fi
    if [[ $current_name == "/$backup" ]]; then
        _node_docker container rename "$id" remnanode >/dev/null || return 1
    elif [[ $current_name != /remnanode ]]; then
        return 1
    fi
    _node_docker container update --restart="$restart" "$id" >/dev/null || return 1
    if [[ $running == true ]] &&
       [[ $(_node_docker container inspect --format '{{.State.Running}}' "$id" 2>/dev/null) != true ]]; then
        _node_docker container start "$id" >/dev/null || return 1
    fi
    rm -f -- "$file"
    warn 'Восстановлен исходный внешний контейнер remnanode.'
}

_node_cleanup_adopted_backup() {
    local file id backup current_name
    file=$(_node_adopted_backup_file)
    [[ -f $file && ! -L $file ]] || return 0
    if command -v docker >/dev/null 2>&1 &&
       id=$(jq -er '.id | strings | select(test("^[a-f0-9]{12,64}$"))' "$file" 2>/dev/null) &&
       backup=$(jq -er '.backup | strings | select(test("^remnanode-legacy-[a-f0-9]{12}$"))' "$file" 2>/dev/null); then
        current_name=$(_node_docker container inspect --format '{{.Name}}' "$id" 2>/dev/null || :)
        if [[ $current_name == "/$backup" ]]; then
            _node_docker container rm --force "$id" >/dev/null 2>&1 ||
                warn "Не удалось удалить старый контейнер $backup."
        fi
    fi
    rm -f -- "$file"
}

_node_adopt_external_handover() {
    local ext_id ext_owner ext_restart ext_running ext_backup tmp file
    command -v docker >/dev/null 2>&1 || return 0
    ext_id=$(_node_docker container inspect --format '{{.Id}}' remnanode 2>/dev/null) || return 0
    [[ $ext_id =~ ^[a-f0-9]{12,64}$ ]] || return 0
    ext_owner=$(_node_docker container inspect --format '{{index .Config.Labels "com.docker.compose.project"}}' "$ext_id" 2>/dev/null) || ext_owner=''
    [[ $ext_owner != "$_node_project" ]] || return 0
    ext_restart=$(_node_docker container inspect --format \
        '{{.HostConfig.RestartPolicy.Name}}{{if and (eq .HostConfig.RestartPolicy.Name "on-failure") (gt .HostConfig.RestartPolicy.MaximumRetryCount 0)}}:{{.HostConfig.RestartPolicy.MaximumRetryCount}}{{end}}' \
        "$ext_id" 2>/dev/null) || ext_restart='no'
    ext_restart=${ext_restart:-no}
    ext_running=$(_node_docker container inspect --format '{{.State.Running}}' "$ext_id" 2>/dev/null) || ext_running='false'
    ext_backup="remnanode-legacy-${ext_id:0:12}"
    file=$(_node_adopted_backup_file)
    tmp=$(mktemp "$STATE_DIR/.adopted-node.XXXXXX") || return 1
    if ! jq -n --arg id "$ext_id" --arg backup "$ext_backup" --arg restart "$ext_restart" --arg running "$ext_running" \
        '{id:$id,backup:$backup,restart:$restart,running:$running}' > "$tmp" ||
        ! chmod 0600 "$tmp" || ! mv -f -- "$tmp" "$file"; then
        rm -f -- "$tmp"
        return 1
    fi
    if ! _node_docker container update --restart=no "$ext_id" >/dev/null ||
        { [[ $ext_running == true ]] && ! _node_docker container stop "$ext_id" >/dev/null; } ||
        ! _node_docker container rename "$ext_id" "$ext_backup" >/dev/null; then
        _node_restore_adopted_backup || warn 'Не удалось вернуть исходный контейнер remnanode после сбоя переноса.'
        return 1
    fi
}

node_apply() {
    local image=${1:-${NODE_SELECTED_IMAGE:-}} version adopted=no
    node_preflight || return 1
    if [[ -z $image ]]; then
        image=$(node_release_image "${NODE_VERSION:-latest}") || return 1
        node_prepare_image "$image" || return 1
    fi
    version=$(_node_pinned_image_version "$image") ||
        { fail 'Требуется стабильный образ remnawave/node с закреплённым SHA-256.'; return 1; }
    _node_no_downgrade "$version" || return 1
    install -d -m 0700 "$NODE_DIR" || return 1
    _node_render_compose "$image" || return 1
    _node_compose config --quiet || return 1
    if [[ ${ADOPT_EXTERNAL_NODE:-no} == yes ]]; then
        _node_adopt_external_handover || return 1
        if [[ -f $(_node_adopted_backup_file) ]]; then adopted=yes; fi
    fi
    if ! _node_compose up --detach --no-deps --pull never --no-build remnanode || ! _node_wait_ready; then
        if [[ $adopted == yes && ${REMNA_IN_TRANSACTION:-no} != yes ]]; then
            _node_restore_adopted_backup || warn 'Не удалось вернуть исходный контейнер remnanode.'
        fi
        return 1
    fi
    if [[ $adopted == yes ]]; then
        if [[ ${REMNA_IN_TRANSACTION:-no} != yes ]]; then
            _node_cleanup_adopted_backup
        fi
        info 'Внешний контейнер remnanode переведён под управление Remna Node Setup.'
    fi
    info "Служебный порт ноды $NODE_PORT слушает. Проверьте подключение в панели Remnawave."
}

node_runtime_state() {
    local inspection
    if ! command -v docker >/dev/null; then printf 'missing\n'; return 0; fi
    if ! inspection=$(_node_docker container inspect --format \
        '{{index .Config.Labels "com.docker.compose.project"}} {{.State.Running}}' remnanode 2>/dev/null); then
        _node_docker info >/dev/null 2>&1 || return 1
        printf 'missing\n'
        return 0
    fi
    case "$inspection" in
        "$_node_project true") printf 'running\n' ;;
        "$_node_project false") printf 'stopped\n' ;;
        *) printf 'missing\n' ;;
    esac
}

node_stop_for_network_restore() {
    local saved_compose=$1 saved_state=$2 state active_port saved_port=
    state=$(node_runtime_state) || return
    [[ $state == running ]] || return 0
    if [[ -r $saved_compose ]]; then
        saved_port=$(jq -er '.services.remnanode.environment.NODE_PORT | tostring' "$saved_compose") || saved_port=
    fi
    active_port=$(_node_docker container inspect --format '{{json .Config.Env}}' remnanode |
        jq -er 'map(select(startswith("NODE_PORT="))) | first // empty | ltrimstr("NODE_PORT=")') || active_port=
    if [[ $saved_state == running && -n $saved_port && $active_port == "$saved_port" ]]; then return 0; fi
    _node_docker container stop remnanode >/dev/null
}

node_restore_runtime() {
    local state=${1:-running} owner image
    if ! command -v docker >/dev/null; then
        [[ $state == missing ]] || { fail 'Для восстановления контейнера нужен Docker.'; return 1; }
        return 0
    fi
    if [[ $state != missing ]]; then
        [[ $state == running || $state == stopped ]] || { fail "Неизвестное состояние контейнера: $state."; return 1; }
        _node_owned_config || { fail 'В снимке не найден управляемый Compose ноды.'; return 1; }
        image=$(jq -er '.services.remnanode.image' "$NODE_DIR/compose.yaml") || return 1
        _node_pinned_image_version "$image" >/dev/null ||
            { fail 'В снимке отсутствует закреплённый образ Remnawave Node.'; return 1; }
        _node_ensure_image_cached "$image" || return 1
        if [[ $state == stopped ]]; then
            _node_compose stop remnanode || return
            _node_compose create --pull never --no-build remnanode
            return
        fi
        _node_compose up --detach --no-deps --pull never --no-build remnanode || return 1
        _node_wait_ready || return 1
        return 0
    fi
    if ! owner=$(_node_docker container inspect --format '{{index .Config.Labels "com.docker.compose.project"}}' remnanode 2>/dev/null); then
        _node_docker info >/dev/null 2>&1 || return 1
        return 0
    fi
    if [[ $owner == "$_node_project" ]]; then
        _node_docker container rm --force remnanode >/dev/null || return 1
    fi
    return 0
}

_node_compose_paths() {
    local candidate
    for candidate in /opt/remnanode/compose.yaml /opt/remnanode/compose.yml \
        /opt/remnanode/docker-compose.yml /opt/remnanode/docker-compose.yaml; do
        if [[ -f $candidate && ! -L $candidate ]]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

_node_external_compose_parse() {
    local compose_file=$1
    [[ -r $compose_file ]] || return 1
    python3 - "$compose_file" <<'PY'
import re
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8", errors="replace")
image = ""
port = ""

# Only inspect the Remnawave service. Other services can declare their own
# NODE_PORT, image, and host mappings in the same project.
service_blocks = []
in_services = False
service_indent = None
current = []
name = ""
for line in text.splitlines():
    if not line.strip() or line.lstrip().startswith("#"):
        continue
    indent = len(line) - len(line.lstrip(" "))
    if indent == 0:
        if current:
            service_blocks.append((name, "\n".join(current)))
        current = []
        service_indent = None
        in_services = bool(re.fullmatch(r"services:\s*(?:#.*)?", line))
        continue
    if not in_services:
        continue
    if service_indent is None:
        service_indent = indent
    if indent == service_indent:
        if current:
            service_blocks.append((name, "\n".join(current)))
        current = []
        name = line.strip().split(":", 1)[0].strip("'\"")
    elif indent > service_indent:
        current.append(line)
if current:
    service_blocks.append((name, "\n".join(current)))
text = next((body for name, body in service_blocks
             if name == "remnanode" or re.search(
                 r"""(?m)^\s*container_name:\s*['"]?remnanode['"]?\s*(?:#.*)?$""", body)), "")
if not text:
    sys.exit(1)
m_img = re.search(r"(?m)^[ \t]*image:[ \t]*['\"]?([^\s'\"#]+)", text)
if m_img:
    image = m_img.group(1).strip()

for pat in (
    r"(?m)^[ \t]*-?[ \t]*['\"]?NODE_PORT[ \t]*[=:][ \t]*['\"]?([0-9]{1,5})",
    r"(?m)^[ \t]*-[ \t]*['\"]?[0-9.:]*:([0-9]{1,5}):[0-9]{1,5}",
):
    m_port = re.search(pat, text)
    if m_port:
        port = m_port.group(1).strip()
        break

if not port:
    env_file = path.parent / ".env"
    if env_file.is_file():
        env_text = env_file.read_text(encoding="utf-8", errors="replace")
        m_env = re.search(r"(?m)^[ \t]*NODE_PORT=([0-9]{1,5})\b", env_text)
        if m_env:
            port = m_env.group(1).strip()

print(f"{image}\t{port}")
PY
}

_node_external_inspect() {
    _NODE_EXT_STATUS=
    _NODE_EXT_IMAGE=
    _NODE_EXT_VERSION=
    _NODE_EXT_PORT=
    _NODE_EXT_COMPOSE=
    _NODE_EXT_DIR=

    local meta status='' cfg_files='' image='' port='' parsed='' parsed_img='' parsed_port=''
    if command -v docker >/dev/null 2>&1; then
        meta=$(_node_docker container inspect --format \
            '{{.State.Status}}{{"\t"}}{{index .Config.Labels "com.docker.compose.project.config_files"}}{{"\t"}}{{.Config.Image}}{{"\n"}}{{range .Config.Env}}{{println .}}{{end}}' \
            remnanode 2>/dev/null) || meta=''
        if [[ -n $meta ]]; then
            local line
            line=${meta%%$'\n'*}
            status=${line%%$'\t'*}
            line=${line#*$'\t'}
            cfg_files=${line%%$'\t'*}
            image=${line#*$'\t'}
            port=$(awk -F= '$1 == "NODE_PORT" {print $2; exit}' <<< "$meta") || port=
            if [[ -n $image ]]; then
                _NODE_EXT_VERSION=$(_node_pinned_image_version "$image" 2>/dev/null || :)
                if [[ -z $_NODE_EXT_VERSION ]]; then
                    _NODE_EXT_VERSION=$(_node_docker image inspect --format \
                        '{{index .Config.Labels "org.opencontainers.image.version"}}' "$image" 2>/dev/null || :)
                    _NODE_EXT_VERSION=${_NODE_EXT_VERSION#v}
                    [[ $_NODE_EXT_VERSION != '<no value>' ]] || _NODE_EXT_VERSION=
                fi
                if [[ -z $_NODE_EXT_VERSION && $image == *:* ]]; then
                    local tag=${image##*:}
                    tag=${tag%%@*}
                    if [[ $tag != latest && -n $tag ]]; then _NODE_EXT_VERSION=${tag#v}; fi
                fi
            fi
        fi
    fi

    if [[ -n $cfg_files && -f ${cfg_files%%,*} ]]; then
        _NODE_EXT_COMPOSE=${cfg_files%%,*}
    else
        _NODE_EXT_COMPOSE=$(_node_compose_paths 2>/dev/null || :)
    fi
    if [[ -n $_NODE_EXT_COMPOSE ]]; then
        _NODE_EXT_DIR=${_NODE_EXT_COMPOSE%/*}
        if [[ -z $image || -z $port ]]; then
            parsed=$(_node_external_compose_parse "$_NODE_EXT_COMPOSE" 2>/dev/null || :)
            parsed_img=${parsed%%$'\t'*}
            parsed_port=${parsed#*$'\t'}
            [[ -n $image ]] || image=$parsed_img
            [[ -n $port ]] || port=$parsed_port
        fi
        if [[ -z $_NODE_EXT_VERSION && -n $image ]]; then
            _NODE_EXT_VERSION=$(_node_pinned_image_version "$image" 2>/dev/null || :)
            if [[ -z $_NODE_EXT_VERSION && $image == *:* ]]; then
                local ftag=${image##*:}
                ftag=${ftag%%@*}
                if [[ $ftag != latest && -n $ftag ]]; then _NODE_EXT_VERSION=${ftag#v}; fi
            fi
        fi
    fi

    _NODE_EXT_STATUS=$status
    _NODE_EXT_IMAGE=$image
    _NODE_EXT_PORT=$port
    [[ -n $status || -n $_NODE_EXT_COMPOSE ]]
}

node_external_verify() {
    local listeners
    _node_external_inspect || return 1
    [[ $_NODE_EXT_STATUS == running ]] && valid_port "${_NODE_EXT_PORT:-}" || return 1
    listeners=$(ss -H -ltnp "sport = :$_NODE_EXT_PORT" 2>/dev/null) || return 1
    _node_owns_listeners "$listeners"
}

# Only operate on the original project selected by Docker's labels. Compose
# loads .env from the working directory and resolves relative paths against it.
_node_trusted_project_path() {
    local path=$1 mode
    [[ $path == /* && $(realpath -e -- "$path") == "$path" ]] || return 1
    while [[ $path != / ]]; do
        mode=$(stat -c '%u %a' -- "$path") || return
        [[ ${mode%% *} == 0 ]] && (( (8#${mode#* } & 022) == 0 )) || return 1
        path=${path%/*}
        [[ -n $path ]] || break
    done
}

_node_external_wait() {
    local expected=$1 attempt
    for ((attempt=0; attempt<25; attempt++)); do
        if [[ $(_node_docker container inspect --format '{{.Image}}' remnanode 2>/dev/null) == "$expected" ]] &&
            node_external_verify; then return 0; fi
        sleep 1
    done
    fail 'Контейнер не открыл служебный порт после запуска.'
}

node_external_update() (
    local mode=$1 dir file files project service model image target old_id='' old_ref='' previous=''
    local original_id='' current_id='' env_files=''
    local rollback_file=$STATE_DIR/external-node-rollback.json
    local -a compose=(compose) paths=() env_paths=() start=(up --detach --no-deps --no-build --pull never)
    _node_external_inspect || return 1
    if [[ -z $_NODE_EXT_COMPOSE ]]; then
        fail 'У контейнера remnanode отсутствует доступный исходный Compose. Проверьте способ его запуска.'
        return 1
    fi
    node_prepare_docker || return 1
    if [[ -n $_NODE_EXT_STATUS ]]; then
        previous=$_NODE_EXT_STATUS
        case "$previous" in
            running|exited|created) ;;
            *) fail "Отложите обновление ноды в состоянии $previous."; return 1 ;;
        esac
        local labels
        labels=$(_node_docker container inspect --format '{{json .Config.Labels}}' remnanode) || return
        if ! project=$(jq -er '."com.docker.compose.project" | strings | select(test("^[a-z0-9][a-z0-9_-]*$"))' <<< "$labels") ||
            ! service=$(jq -er '."com.docker.compose.service" | strings | select(test("^[a-zA-Z0-9][a-zA-Z0-9_.-]*$"))' <<< "$labels") ||
            ! dir=$(jq -er '."com.docker.compose.project.working_dir" | strings' <<< "$labels") ||
            ! files=$(jq -er '."com.docker.compose.project.config_files" | strings' <<< "$labels"); then
            fail 'Не удалось определить исходный проект Compose по меткам remnanode.'
            return 1
        fi
        [[ $project != "$_node_project" ]] || { fail "Восстановите файл $NODE_DIR/compose.yaml из снимка."; return 1; }
        env_files=$(jq -er '."com.docker.compose.project.environment_file" // "" | strings' <<< "$labels") || return
        compose+=(--project-name "$project")
        IFS=, read -ra paths <<< "$files"
        original_id=$(_node_docker container inspect --format '{{.Id}}' remnanode) || return
        old_id=$(_node_docker container inspect --format '{{.Image}}' remnanode) || return
        old_ref=$(_node_docker image inspect --format '{{json .RepoDigests}}' "$old_id" |
            jq -er 'map(select(test("^(docker\\.io/)?remnawave/node@sha256:[a-f0-9]{64}$"))) | first // empty') ||
            { fail 'У текущего образа нет сохранённого digest remnawave/node для отката.'; return 1; }
    else
        dir=$_NODE_EXT_DIR
        paths=("$_NODE_EXT_COMPOSE")
    fi
    if ! _node_trusted_project_path "$dir" || ! cd -- "$dir"; then
        fail 'Для обслуживания нужен каталог Compose под управлением root.'
        info 'Переведите ноду под управление Remna Node Setup во вкладке «Старт» → [1] (или «Модули» → [1]).'
        return 1
    fi
    if [[ -n $env_files ]]; then
        IFS=, read -ra env_paths <<< "$env_files"
        for file in "${env_paths[@]}"; do
            if [[ ! -f $file ]] || ! _node_trusted_project_path "$file"; then
                fail "Проверьте расположение, владельца и права файла окружения $file."
                return 1
            fi
            compose+=(--env-file "$file")
        done
    elif [[ -e .env || -L .env ]]; then
        _node_trusted_project_path "$dir/.env" || { fail 'Проверьте владельца и права .env.'; return 1; }
    fi
    compose+=(--project-directory "$dir")
    [[ ${#paths[@]} -gt 0 && ${paths[0]} != "$rollback_file" ]] ||
        { fail 'Не найдены исходные файлы Compose.'; return 1; }
    for file in "${paths[@]}"; do
        [[ $file != "$rollback_file" ]] || continue
        if [[ ! -f $file ]] || ! _node_trusted_project_path "$file"; then
            fail "Исходный Compose недоступен или имеет небезопасные права: $file."
            return 1
        fi
        compose+=(-f "$file")
    done
    # Keep secrets in the pipe. Store only the resolved service name and image.
    model=$(_node_docker "${compose[@]}" config --format json |
        jq -er --arg service "${service:-}" --arg existing "$previous" --slurpfile runtime <(
            if [[ -n $previous ]]; then
                _node_docker container inspect --format '{{json .Config.Env}}' remnanode
            else
                printf '[]\n'
            fi
        ) '[.services | to_entries[] | select(
           (.key | test("^[a-zA-Z0-9][a-zA-Z0-9_.-]*$")) and
           ($service == "" or .key == $service) and .value.container_name == "remnanode" and
           .value.network_mode == "host" and .value.build == null and
           (.value.environment.NODE_PORT | strings | test("^[1-9][0-9]{0,4}$")) and
           (.value.environment.SECRET_KEY | strings | length > 0) and
           ($existing == "" or
             (.value.environment as $env | $runtime[0] |
               index("NODE_PORT=" + $env.NODE_PORT) != null and index("SECRET_KEY=" + $env.SECRET_KEY) != null)) and
           (.value.image | strings | test("^(docker\\.io/)?remnawave/node([:@]|$)")))]
           | select(length == 1) | .[0] | [.key,.value.image,.value.environment.NODE_PORT] | @tsv') ||
        { fail 'Исходный Compose должен задавать remnanode с образом remnawave/node, сетью host и теми же NODE_PORT и SECRET_KEY, что у контейнера.'; return 1; }
    local port
    IFS=$'\t' read -r service image port <<< "$model"
    valid_port "$port" || { fail 'Некорректный NODE_PORT в Compose.'; return 1; }
    storage_guard image || return 1
    _node_docker "${compose[@]}" pull "$service" || return
    target=$(_node_docker image inspect --format '{{.Id}}' "$image") || return
    [[ $target =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
    current_id=$(_node_docker container inspect --format '{{.Id}}' remnanode 2>/dev/null) || current_id=''
    [[ $original_id == "$current_id" ]] || { fail 'Контейнер изменился во время загрузки образа. Повторите операцию.'; return 1; }
    if [[ $mode != reinstall && $previous != running && -n $previous ]]; then
        if [[ $target != "$old_id" ]]; then
            start=(up --no-start --no-deps --no-build --pull never)
        else
            info "Остановленная внешняя нода уже использует актуальный образ для $image."
            return 0
        fi
    fi
    if [[ $mode != reinstall && $target == "$old_id" && $previous == running ]] && node_external_verify; then
        info "Внешняя нода уже использует актуальный образ для $image."
        return 0
    fi
    if [[ -n $old_ref ]]; then
        _node_ensure_image_cached "$old_ref" || return 1
        [[ $(_node_docker image inspect --format '{{.Id}}' "$old_ref") == "$old_id" ]] ||
            { fail 'Локальный образ для отката не совпадает с текущим контейнером.'; return 1; }
        local tmp
        tmp=$(mktemp "$STATE_DIR/.rollback-image.XXXXXX") || return
        if ! jq -n --arg svc "$service" --arg img "$old_ref" '{services:{($svc):{image:$img}}}' > "$tmp" ||
            ! mv -f -- "$tmp" "$rollback_file"; then rm -f -- "$tmp"; return 1; fi
    fi

    # shellcheck disable=SC2317,SC2329 # Called by the EXIT trap only on failure.
    _node_external_rollback() {
        if [[ -z $old_ref ]]; then
            _node_docker "${compose[@]}" rm --stop --force "$service" || warn 'Не удалось убрать новый контейнер после сбоя.'
        elif [[ $previous == running ]]; then
            if _node_docker "${compose[@]}" -f "$rollback_file" "${start[@]}" "$service" && _node_external_wait "$old_id"; then
                warn 'Восстановлен предыдущий образ внешней ноды.'
            else
                warn "Проверьте контейнер. Файл предыдущего образа сохранён: $rollback_file."
            fi
        elif ! _node_docker "${compose[@]}" -f "$rollback_file" up --no-start --no-deps --no-build --pull never --force-recreate "$service" ||
            [[ $(_node_docker container inspect --format '{{.Image}} {{.State.Running}}' remnanode) != "$old_id false" ]]; then
            warn "Не удалось восстановить остановленный контейнер. Файл предыдущего образа: $rollback_file."
        fi
    }
    trap '_node_external_rollback' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if [[ $mode == reinstall ]]; then start+=(--force-recreate); fi
    _node_docker "${compose[@]}" "${start[@]}" "$service" || return 1
    if [[ ${start[1]} == --no-start ]]; then
        [[ $(_node_docker container inspect --format '{{.Image}} {{.State.Running}}' remnanode) == "$target false" ]] || return 1
        info "Образ обновлён до $image. Внешняя нода остановлена."
    else
        _node_external_wait "$target" || return 1
        info "Внешняя нода работает на образе $image, порт $port/tcp."
    fi
    trap - EXIT INT TERM
    rm -f -- "$rollback_file"
)

node_any_verify() {
    if _node_owned_config; then
        node_verify
    else
        node_external_verify
    fi
}

node_status() {
    local image version port
    if ! _node_owned_config; then
        if _node_external_inspect; then
            local loc=${_NODE_EXT_DIR:-/opt/remnanode}
            if node_external_verify; then
                info "Нода (внешняя, $loc)${_NODE_EXT_VERSION:+ · $_NODE_EXT_VERSION}${_NODE_EXT_PORT:+ · TCP $_NODE_EXT_PORT} · работает."
                return 0
            fi
            warn "Нода (внешняя, $loc): контейнер ${_NODE_EXT_STATUS:-не запущен}${_NODE_EXT_PORT:+ или порт $_NODE_EXT_PORT недоступен}."
            return 1
        fi
        info "Управляемая нода не установлена."
        if [[ ${1-} == required ]]; then return 1; fi
        return 0
    fi
    image=$(jq -er '.services.remnanode.image' "$NODE_DIR/compose.yaml") || return 1
    version=$(_node_pinned_image_version "$image") || version='неизвестная версия'
    port=$(jq -er '.services.remnanode.environment.NODE_PORT' "$NODE_DIR/compose.yaml") || return 1
    if node_verify; then
        info "Нода $version · TCP $port · работает."
    else
        warn "Нода: контейнер или служебный порт $port недоступен."
        return 1
    fi
}

_node_filter_secret_stream() {
    local secret=${1:-}
    python3 -uc '
import sys

with open(3, encoding="utf-8") as secret_fd:
    secret = secret_fd.read().rstrip("\n")
for line in sys.stdin:
    sys.stdout.write(line.replace(secret, "[скрыто]") if secret else line)
' 3<<< "$secret"
}

node_logs() {
    local lines=${1:-100}
    if [[ ! $lines =~ ^[0-9]{1,4}$ ]]; then
        fail "Укажите число строк логов от 0 до 9999."
        return 1
    fi
    if _node_owned_config; then
        local secret=''
        if [[ -s $CONFIG_DIR/node.secret ]]; then
            secret=$(<"$CONFIG_DIR/node.secret") || secret=''
            secret=${secret%$'\r'}
            secret=${secret%$'\n'}
        fi
        _node_compose logs --no-color --tail "$lines" remnanode 2>&1 |
            _node_filter_secret_stream "$secret"
        return
    fi
    if command -v docker >/dev/null 2>&1 && _node_docker container inspect remnanode >/dev/null 2>&1; then
        local ext_secret=''
        ext_secret=$(_node_docker container inspect --format '{{range .Config.Env}}{{println .}}{{end}}' remnanode 2>/dev/null |
            awk -F= '$1 == "SECRET_KEY" { sub(/^[^=]*=/, ""); print }') || return 1
        [[ -n $ext_secret ]] || { fail 'Не удалось прочитать ключ для маскирования логов ноды.'; return 1; }
        _node_docker logs --tail "$lines" remnanode 2>&1 |
            _node_filter_secret_stream "$ext_secret"
        return
    fi
    fail "Управляемая нода не найдена."
    return 1
}
