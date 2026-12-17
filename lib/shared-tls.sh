#!/usr/bin/env bash
# shellcheck disable=SC2154,SC2034 # Shared settings are read by the Nginx and transaction modules.

_shared_tls() {
    python3 -I "$PROJECT_DIR/lib/shared-tls.py" "$@"
}

_shared_tls_apply() {
    local stage=$1 fingerprint=$2 action=$3 dir=$STATE_DIR/shared-tls actual
    if [[ $action == join ]]; then
        if _selfsteal_caddy_owned_config; then _selfsteal_disable_unit caddy.service || return; fi
        _selfsteal_disable_unit "$_nginx_selfsteal_renewal.timer" || return
        if systemctl is-active --quiet "$_nginx_selfsteal_renewal.service"; then
            fail 'Дождитесь окончания продления сертификата.'
            return 1
        fi
        apt_install_current nginx || return
        install -d -m 0755 /etc/nginx/conf.d || return
        _selfsteal_install_site_files || return
    fi
    # Prepare the pair in one directory and atomically replace the relative link.
    install -d -m 0700 "$dir" || return
    local next previous=''
    next=$(mktemp -d "$dir/pair.XXXXXXXX") || return
    install -d -m 0700 "$next/$NODE_DOMAIN" || return
    install -m 0600 "$stage/fullchain.pem" "$stage/privkey.pem" "$next/$NODE_DOMAIN/" || return
    if [[ -L $dir/live ]]; then previous=$(readlink "$dir/live") || return; fi
    ln -s "${next##*/}" "$stage/live" && mv -Tf "$stage/live" "$dir/live" || return
    install -m 0600 "$stage/source" "$dir/source" || return
    if [[ $action == join ]]; then
        if [[ -e $CONFIG_DIR/node.json ]]; then save_config || return; else _standalone_save || return; fi
        _nginx_selfsteal_activate_config tls || return
        _nginx_selfsteal_enable_renewal || return
    else
        nginx -t && systemctl reload nginx.service || return
    fi
    for _ in 1 2 3 4 5; do
        if actual=$(_shared_tls verify "$NODE_DOMAIN" "$dir/live/$NODE_DOMAIN" 2>/dev/null) &&
           [[ $actual == "$fingerprint" ]] && nginx_selfsteal_verify; then
            if [[ $previous =~ ^pair\.[a-zA-Z0-9]{8}$ ]]; then rm -rf -- "${dir:?}/$previous" || return; fi
            info "Общий сертификат $NODE_DOMAIN подтверждён. SHA-256 $actual"
            return 0
        fi
        sleep 1
    done
    fail 'Nginx не отдал ожидаемый сертификат. Возвращаю прежнюю конфигурацию.'
}

shared_tls() (
    local action=${1-} value=${2-} port
    if [[ -z $action && ${UI_INTERACTIVE:-no} == yes ]]; then
        info 'Главный сервер · настройте обычный Nginx для одного выделенного домена.'
        info '1  Дополнительный сервер · получить открытый ключ'
        info '2  Главный сервер · разрешить этому ключу получение сертификата'
        info '3  Дополнительный сервер · подключиться к главному'
        info '4  Сверить и обновить сертификат сейчас'
        info '5  Главный сервер · отозвать доступ по открытому ключу'
        info '6  Вернуть отдельный сертификат на этом сервере'
        case $(prompt 'Действие →' '') in
            1) action=key ;; 2) action=allow ;; 3) action='join' ;;
            4) action=sync ;; 5) action=revoke ;; 6) action=local ;; *) return 0 ;;
        esac
    fi
    case $action in
        key)
            apt_install_missing openssh-client python3 || return
            info 'Передайте этот открытый ключ главному серверу'
            _shared_tls key
            return ;;
        allow|revoke)
            if [[ -z $value ]]; then value=$(prompt 'Открытый ключ дополнительного сервера →' '') || return; fi
            if [[ $action == revoke ]]; then
                _shared_tls revoke "$value" && info 'Доступ отозван. Уже переданный ключ сертификата остаётся на сервере.'
                return
            fi ;;
        join)
            if [[ -z $value ]]; then value=$(prompt 'Строка подключения с главного сервера →' '') || return; fi ;;
        sync|local) ;;
        *) fail 'Выберите tls key, allow, join, sync, revoke или local.'; return 2 ;;
    esac
    if [[ -e $CONFIG_DIR/node.json ]]; then require_config || return; else _standalone_load || return; fi
    case $action in
        allow)
            if [[ -f $STATE_DIR/shared-tls/source || $ENABLE_SELFSTEAL != yes || $SELFSTEAL_SERVER != nginx ]] ||
               ! nginx_selfsteal_verify || ! nginx_selfsteal_renewal_active; then
                fail 'Сначала настройте Nginx с отдельным сертификатом через self-steal на главном сервере.'
                return 1
            fi
            get_admin_ip || return
            port=$(detect_ssh_port "$SSH_PORT") || return
            valid_port "$port" || { fail 'Не определён SSH-порт главного сервера.'; return 1; }
            if [[ ${UI_INTERACTIVE:-no} == yes ]]; then
                warn "Этот ключ сможет получать сертификат $NODE_DOMAIN и его закрытый ключ по SSH."
                [[ $(yes_no 'Разрешить доступ только для получения этой пары?' n) == yes ]] || return 1
            fi
            info 'Строка подключения для дополнительного сервера'
            _shared_tls allow "$NODE_DOMAIN" "$port" "$value" ;;
        join)
            if [[ ${UI_INTERACTIVE:-no} == yes ]]; then
                [[ $(yes_no 'Перевести self-steal этого сервера на общий сертификат Nginx?' n) == yes ]] || return 1
            fi
            _shared_tls_sync join "$value" ;;
        sync)
            [[ -f $STATE_DIR/shared-tls/source ]] || { fail 'Общий сертификат не подключён.'; return 1; }
            local TLS_SYNC_WORKER=yes
            _shared_tls_sync sync "$(< "$STATE_DIR/shared-tls/source")" ;;
        local)
            [[ -f $STATE_DIR/shared-tls/source ]] || return 0
            local TLS_LOCAL
            TLS_LOCAL=$(wizard_input 'Собственный домен этого сервера' '' check_node_domain) || return
            if [[ -e $CONFIG_DIR/node.json ]]; then add_selfsteal nginx; else standalone_selfsteal nginx; fi ;;
    esac
)

_shared_tls_sync() (
    local action=$1 source=$2 dir=$STATE_DIR/shared-tls stage fingerprint actual
    local domain port pub extra
    read -r domain port pub extra <<< "$source"
    if ! valid_domain "$domain" || ! valid_port "$port" || [[ -z $pub || -n $extra ]]; then
        fail 'Вставьте строку подключения с главного сервера.'
        return 1
    fi
    if [[ $action == join ]]; then
        local NODE_DOMAIN=$domain SELFSTEAL_SERVER=nginx ENABLE_SELFSTEAL=yes
        release_wait_for_apt && apt_install_missing openssh-client openssl ca-certificates curl iproute2 || return
        selfsteal_preflight replica || return
    else
        [[ $NODE_DOMAIN == "$domain" && $SELFSTEAL_SERVER == nginx && $ENABLE_SELFSTEAL == yes ]] &&
            _selfsteal_nginx_owned_config || return 1
    fi
    stage=$(mktemp -d "$STATE_DIR/.tls.XXXXXXXX") || return
    trap 'rm -rf -- "$stage"' EXIT
    printf '%s %s %s\n' "$domain" "$port" "$pub" > "$stage/source" || return
    fingerprint=$(_shared_tls fetch "$stage") || return
    [[ $fingerprint =~ ^[0-9a-f]{64}$ ]] || return 1
    if [[ $action == sync ]] && cmp -s "$stage/fullchain.pem" "$dir/live/$domain/fullchain.pem" &&
        cmp -s "$stage/privkey.pem" "$dir/live/$domain/privkey.pem" &&
        actual=$(_shared_tls verify "$domain" "$dir/live/$domain" 2>/dev/null) && [[ $actual == "$fingerprint" ]]; then
        info "Сертификат совпадает с главным сервером. SHA-256 $actual"
        return 0
    fi
    run_change 'config selfsteal' _shared_tls_apply "$stage" "$fingerprint" "$action"
)
