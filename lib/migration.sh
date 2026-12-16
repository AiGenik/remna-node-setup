#!/usr/bin/env bash

_migration_run() {
    # shellcheck disable=SC2154 # _node_project is defined in lib/node.sh.
    python3 -B "$PROJECT_DIR/lib/migration.py" "$CONFIG_DIR" "$STATE_DIR" "$NODE_DIR" "$_node_project" "$@"
}

_migration_restore() {
    local image
    image=$(_migration_run restore) || return 1
    _node_external_wait "$image" || { fail 'Порт исходной ноды не подтверждён. Сохранён журнал переноса.'; return 1; }
    rm -- "$STATE_DIR/node-migration.json" || return 1
    info 'Восстановлен исходный контейнер. Проверьте подключение в панели.'
}

node_migrate() (
    local mode=${1:---plan} journal=$STATE_DIR/node-migration.json directory
    (( $# <= 1 )) || return 2
    case "$mode" in
        --plan|--apply) ;;
        --rollback) _migration_restore; return ;;
        *) return 2 ;;
    esac
    if _node_owned_config && load_config && node_verify; then
        info 'Нода уже под управлением Remna Node Setup. Перенос не требуется.'
        return 0
    fi
    if [[ -e $journal || -L $journal ]]; then
        fail 'Остался журнал переноса. Проверьте состояние ноды и выполните migrate-node --rollback.'
        return 1
    fi
    node_external_verify || { fail 'Работающая внешняя нода с собственным портом управления не найдена.'; return 1; }
    _standalone_load || return 1
    if [[ -n $NODE_PORT && $NODE_PORT != "$_NODE_EXT_PORT" ]]; then
        fail 'Порт в настройках сервера не совпадает с портом работающей ноды.'
        return 1
    fi
    if [[ $mode == --plan ]]; then
        _migration_run plan "$_NODE_EXT_PORT"
        return
    fi
    for directory in "$CONFIG_DIR" "$STATE_DIR" "$NODE_DIR"; do
        storage_guard backup "$directory" || return 1
    done

    # A recorded operation is recoverable even after a power cut.
    trap 'if [[ -f $journal ]]; then
        _migration_restore || fail "Автооткат не завершён. Повторите migrate-node --rollback."
    fi' EXIT
    trap 'exit 1' HUP TERM INT
    _migration_run prepare "$_NODE_EXT_PORT" || return 1
    if ! load_config || ! _node_compose config --quiet >/dev/null 2>&1; then
        fail 'Проверка подготовленной конфигурации не прошла.'
        return 1
    fi
    _migration_run switch || return 1
    _node_compose up --detach --no-deps --pull never --no-build remnanode >/dev/null 2>&1 ||
        { fail 'Не удалось запустить управляемую ноду.'; return 1; }
    _node_wait_ready && _migration_run verify || return 1
    trap - EXIT HUP TERM INT
    info 'Перенос выполнен. Проверьте ноду в панели и с моста до перехода к следующей.'
)
