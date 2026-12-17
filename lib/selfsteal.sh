#!/usr/bin/env bash

_selfsteal_caddyfile=/etc/caddy/Caddyfile
_selfsteal_site=/var/www/remna-node-setup
_selfsteal_marker='# Managed by remna-node-setup'
_selfsteal_endpoint=127.0.0.1:8443

_selfsteal_legacy_index_sha256=d0ed18da9879637dfd2fe39b88442cf7c76e46fb45bb5f76f536a1b21e9d2f74

_selfsteal_ipv6_enabled() {
    local flag=/proc/sys/net/ipv6/conf/all/disable_ipv6
    if [[ ${DISABLE_IPV6:-no} == yes ]]; then return 1; fi
    if [[ -r $flag && $(<"$flag") != 0 ]]; then return 1; fi
    return 0
}

_selfsteal_file_sha256() {
    local file=$1 sum
    if command -v sha256sum >/dev/null 2>&1; then
        sum=$(sha256sum -- "$file") || return 1
    else
        sum=$(shasum -a 256 -- "$file") || return 1
    fi
    printf '%s\n' "${sum%% *}"
}

_selfsteal_install_site_files() {
    local asset
    install -d -m 0755 "$_selfsteal_site" || return 1
    if [[ ! -f $_selfsteal_site/index.html ]] ||
        [[ $(_selfsteal_file_sha256 "$_selfsteal_site/index.html" 2>/dev/null) == "$_selfsteal_legacy_index_sha256" ]]; then
        install -m 0644 "$PROJECT_DIR/templates/index.html" "$_selfsteal_site/index.html" || return 1
    fi
    for asset in robots.txt favicon.svg; do
        if [[ -r $PROJECT_DIR/templates/$asset && ! -e $_selfsteal_site/$asset && ! -L $_selfsteal_site/$asset ]]; then
            install -m 0644 "$PROJECT_DIR/templates/$asset" "$_selfsteal_site/$asset" || return 1
        fi
    done
}

_selfsteal_caddy_owned_config() {
    [[ -f $_selfsteal_caddyfile && ! -L $_selfsteal_caddyfile ]] &&
        grep -Fxq "$_selfsteal_marker" "$_selfsteal_caddyfile"
}

_selfsteal_validate_domain() {
    local domain=${NODE_DOMAIN%.} result=0
    domain=${domain,,}
    if ! valid_domain "$domain"; then
        fail 'Введите имя домена, например node.example.com.'
        return 1
    fi
    timeout 12s python3 "$PROJECT_DIR/lib/selfsteal-dns.py" "$domain" "${1:-quiet}" || result=$?
    if (( result == 124 )); then
        fail "DNS для $domain не ответил за 12 секунд. Проверьте резолвер VPS."
        return 1
    fi
    return "$result"
}

_selfsteal_stock_file() {
    local package=$1 path=$2 expected actual
    [[ -f $path && ! -L $path ]] || return 1
    expected=$(dpkg-query -W -f='${Conffiles}' "$package" 2>/dev/null |
        awk -v path="$path" '$1 == path { print $2 }') || return 1
    [[ $expected =~ ^[0-9a-f]{32}$ ]] || return 1
    actual=$(md5sum -- "$path") || return 1
    [[ ${actual%% *} == "$expected" ]]
}

_selfsteal_caddy_preflight() {
    if [[ -e $_selfsteal_caddyfile || -L $_selfsteal_caddyfile ]] && ! _selfsteal_caddy_owned_config &&
        ! _selfsteal_stock_file caddy "$_selfsteal_caddyfile"; then
        fail "Найдена сторонняя конфигурация Caddy. Для self-steal нужен отдельный VPS."
        return 1
    fi
}

selfsteal_preflight() {
    local port listening service pid stock_pid='' allowed
    local -a ports=(80 8443) owned_units=() own_listeners=()
    if [[ ${1:-} == replica ]]; then
        valid_domain "$NODE_DOMAIN" && [[ $SELFSTEAL_SERVER == nginx ]] || return 1
        ports=(8443)
    else
        if [[ -f $STATE_DIR/shared-tls/source && -z ${TLS_LOCAL:-} ]]; then
            fail 'Используется общий сертификат. Для смены режима выберите [1] → [3] → [8].'
            return 1
        fi
        _selfsteal_validate_domain quiet || return 1
        if [[ ${1:-} != managed ]] && _selfsteal_external_matches; then return 0; fi
    fi
    if [[ $SELFSTEAL_SERVER == caddy ]]; then
        _selfsteal_caddy_preflight || return 1
        ports+=(2019)
    fi
    if [[ $SELFSTEAL_SERVER == nginx ]] || _selfsteal_nginx_owned_config; then
        nginx_selfsteal_preflight || return 1
    fi
    if _selfsteal_caddy_owned_config; then owned_units+=(caddy.service); fi
    if _selfsteal_nginx_owned_config; then owned_units+=(nginx.service); fi
    if [[ -L $_selfsteal_site || -L $_selfsteal_site/index.html ||
        -L $_selfsteal_site/robots.txt || -L $_selfsteal_site/favicon.svg ||
        ( -e $_selfsteal_site/index.html && ${#owned_units[@]} == 0 ) ]]; then
        fail "Каталог страницы $_selfsteal_site уже используется."
        return 1
    fi
    for service in "${owned_units[@]}"; do
        systemctl is-active --quiet "$service" || continue
        pid=$(systemctl show -p MainPID --value "$service") || return 1
        if [[ $pid =~ ^[1-9][0-9]*$ ]]; then own_listeners+=(-e "pid=$pid,"); fi
    done
    # A stock package may already serve its welcome page. Only its normal
    # listeners may be reused, and only for the selected server.
    if { [[ $SELFSTEAL_SERVER == nginx ]] && _selfsteal_stock_file nginx-common /etc/nginx/nginx.conf; } ||
        { [[ $SELFSTEAL_SERVER == caddy ]] && _selfsteal_stock_file caddy "$_selfsteal_caddyfile"; }; then
        stock_pid=$(systemctl show -p MainPID --value "$SELFSTEAL_SERVER.service") || return 1
    fi
    for port in "${ports[@]}"; do
        listening=$(ss -H -ltnp "sport = :$port") || return 1
        [[ -n $listening ]] || continue
        allowed=$listening
        if (( ${#own_listeners[@]} )); then
            allowed=$(grep -Fv "${own_listeners[@]}" <<< "$allowed" || :)
        fi
        if [[ -n $allowed && $port != 8443 && $stock_pid =~ ^[1-9][0-9]*$ ]]; then
            allowed=$(grep -Fv "pid=$stock_pid," <<< "$allowed" || :)
        fi
        if [[ -n $allowed ]]; then
            fail "TCP-порт $port для self-steal уже занят другим сервисом."
            return 1
        fi
    done
    return 0
}

selfsteal_public_port() {
    local entry
    for entry in ${VPN_PORTS-}; do
        if [[ $entry == */tcp ]] && valid_port "${entry%/*}"; then
            printf '%s\n' "${entry%/*}"
            return
        fi
    done
    printf '443\n'
}

selfsteal_redirect_host() {
    local port
    port=$(selfsteal_public_port) || return
    printf '%s' "${NODE_DOMAIN%.}"
    if [[ $port != 443 ]]; then printf ':%s' "$port"; fi
}

_selfsteal_render_config() {
    local target=$1 domain=${NODE_DOMAIN%.} redirect_host
    redirect_host=$(selfsteal_redirect_host) || return
    cat >"$target" <<EOF_CADDY
$_selfsteal_marker
{
	auto_https disable_redirects
	servers {
		protocols h1 h2
	}
}

http://$domain {
	header -Server
	redir https://${redirect_host}{uri} 308
}

https://$domain:8443 {
	bind 127.0.0.1
	tls {
		issuer acme {
			disable_tlsalpn_challenge
		}
	}
	header {
		-Server
		X-Frame-Options "SAMEORIGIN"
		X-Content-Type-Options "nosniff"
		Referrer-Policy "strict-origin-when-cross-origin"
	}
	root * $_selfsteal_site
	file_server
}
EOF_CADDY
}

_selfsteal_external_detect() {
    _SELFSTEAL_EXT_SERVER=
    _SELFSTEAL_EXT_CONFIG=
    _SELFSTEAL_EXT_DOMAIN=

    local parsed=''
    parsed=$(python3 - "${_nginx_selfsteal_config:-/etc/nginx/conf.d/remna-node-setup.conf}" "$_selfsteal_caddyfile" \
        "${SELFSTEAL_NGINX_CONF_DIR:-/etc/nginx/conf.d}" "${SELFSTEAL_NGINX_SITES_DIR:-/etc/nginx/sites-enabled}" \
        "${1:-}" "${2:-}" <<'PY'
import glob
import os
import re
import sys
from pathlib import Path

managed_nginx, caddyfile, conf_dir, sites_dir, server, domain = sys.argv[1:]
domain = domain.lower().rstrip(".")
candidates = sorted(glob.glob(os.path.join(conf_dir, "*.conf")) + glob.glob(os.path.join(sites_dir, "*")))
for raw_path in candidates:
    if server and server != "nginx":
        continue
    path = Path(raw_path)
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        continue
    if raw_path == managed_nginx and "# Managed by remna-node-setup" in text.splitlines():
        continue
    text = re.sub(r"(?m)#.*$", "", text)
    if "8443" not in text:
        continue
    for block in re.split(r"(?m)(?=^\s*server\s*\{)", text):
        if not re.search(r"listen\s+[^;]*:8443\b[^;]*ssl", block):
            continue
        m_name = re.search(r"server_name\s+([^;]+);", block)
        if not m_name:
            continue
        for tok in m_name.group(1).split():
            tok = tok.strip().lower().rstrip(".")
            if (not domain or tok == domain) and tok and tok != "_" and tok != "localhost" and "." in tok:
                print(f"nginx\t{raw_path}\t{tok}")
                sys.exit(0)

cpath = Path(caddyfile)
if cpath.is_file() and server in ("", "caddy"):
    try:
        ctext = cpath.read_text(encoding="utf-8", errors="replace")
        for m_cad in re.finditer(r"(?m)^\s*(?:https://)?([a-z0-9][a-z0-9.-]*\.[a-z][a-z0-9-]*):8443\b", ctext, re.I):
            if not domain or domain == m_cad.group(1).lower():
                print(f"caddy\t{caddyfile}\t{m_cad.group(1).lower()}")
                sys.exit(0)
    except OSError:
        pass
sys.exit(1)
PY
    ) || return 1
    IFS=$'\t' read -r _SELFSTEAL_EXT_SERVER _SELFSTEAL_EXT_CONFIG _SELFSTEAL_EXT_DOMAIN <<< "$parsed"
    [[ -n $_SELFSTEAL_EXT_SERVER && -n $_SELFSTEAL_EXT_DOMAIN ]]
}

_selfsteal_external_matches() {
    local sockets
    ! _selfsteal_caddy_owned_config && ! _selfsteal_nginx_owned_config &&
        _selfsteal_external_detect "$SELFSTEAL_SERVER" "$NODE_DOMAIN" &&
        systemctl is-active --quiet "$SELFSTEAL_SERVER.service" || return 1
    sockets=$(ss -H -ltn 'sport = :8443') || return 1
    [[ -n $sockets ]] && awk '$4 != "127.0.0.1:8443" && $4 != "[::1]:8443" {exit 1}' <<< "$sockets" &&
        _selfsteal_verify_https "$NODE_DOMAIN"
}

_selfsteal_external_renewal_active() {
    local renewal_dir=${SELFSTEAL_RENEWAL_DIR:-/etc/letsencrypt/renewal}
    if systemctl is-enabled --quiet certbot.timer 2>/dev/null && systemctl is-active --quiet certbot.timer 2>/dev/null; then
        return 0
    fi
    if [[ -s /etc/cron.d/certbot ]]; then
        return 0
    fi
    if [[ -d $renewal_dir ]] && find "$renewal_dir" -maxdepth 1 -name '*.conf' -print -quit | grep -q .; then
        return 1
    fi
    return 0
}

_selfsteal_verify_https() {
    local domain=${1:-${NODE_DOMAIN:-}}
    domain=${domain%.}
    curl --fail --silent --noproxy '*' --max-time 3 \
        --resolve "$domain:8443:127.0.0.1" "https://$domain:8443/" >/dev/null
}

_selfsteal_caddy_verify() {
    _selfsteal_caddy_owned_config && systemctl is-active --quiet caddy.service && _selfsteal_verify_https
}

_selfsteal_caddy_activate_config() {
    local stage
    stage=$(mktemp /etc/caddy/.remna-setup.XXXXXX) || return 1
    if ! _selfsteal_render_config "$stage" ||
        ! caddy validate --adapter caddyfile --config "$stage" ||
        ! chmod 0644 "$stage" ||
        ! mv -f -- "$stage" "$_selfsteal_caddyfile"; then
        rm -f -- "$stage"
        return 1
    fi
    systemctl enable --now caddy.service || return 1
    systemctl reload caddy.service
}

_selfsteal_caddy_apply() {
    local attempt
    apt_install_current caddy || return 1
    install -d -m 0755 /etc/caddy || return 1
    _selfsteal_install_site_files || return 1
    _selfsteal_caddy_activate_config || return 1
    info "Caddy получает сертификат для $NODE_DOMAIN через порт 80."
    for ((attempt = 0; attempt < 35; attempt++)); do
        if _selfsteal_caddy_verify; then
            info "Self-steal: локальная HTTPS-страница отвечает с доверенным сертификатом."
            return 0
        fi
        sleep 2
    done
    fail "Сертификат Caddy не готов. Проверьте DNS, доступность TCP 80 и журнал caddy.service."
}

_selfsteal_disable_unit() {
    local state result=0
    state=$(systemctl show -p LoadState --value "$1") || result=$?
    [[ $state != not-found ]] || return 0
    (( result == 0 )) && systemctl disable --now "$1"
}

selfsteal_apply() {
    if [[ -n ${TLS_LOCAL:-} && -f $STATE_DIR/shared-tls/source ]]; then
        _selfsteal_disable_unit remna-node-setup-certbot.timer || return
        rm -rf -- "$STATE_DIR/shared-tls" || return
    fi
    if _selfsteal_external_matches; then
        _selfsteal_validate_domain quiet || return 1
        info "Используется действующий HTTPS для $NODE_DOMAIN из $_SELFSTEAL_EXT_CONFIG."
        return 0
    fi
    selfsteal_preflight managed || return 1
    case "$SELFSTEAL_SERVER" in
        caddy)
            if _selfsteal_nginx_owned_config; then nginx_selfsteal_stop || return; fi
            _selfsteal_caddy_apply
            ;;
        nginx)
            if _selfsteal_caddy_owned_config; then _selfsteal_disable_unit caddy.service || return; fi
            nginx_selfsteal_apply
            ;;
        *) fail 'Выберите Caddy или Nginx.' ;;
    esac
}

selfsteal_verify() {
    if _selfsteal_external_matches; then return 0; fi
    case "$SELFSTEAL_SERVER" in
        caddy) _selfsteal_caddy_verify ;;
        nginx) nginx_selfsteal_verify ;;
        *) return 1 ;;
    esac
}

selfsteal_refresh_redirect() {
    local domain=${NODE_DOMAIN%.} cert_dir
    cert_dir=$STATE_DIR/nginx-certbot/config/live/$domain
    if [[ -f $STATE_DIR/shared-tls/source ]]; then cert_dir=$STATE_DIR/shared-tls/live/$domain; fi
    if _selfsteal_external_matches; then
        warn "Проверьте HTTPS-перенаправление на $(selfsteal_redirect_host) во внешнем $_SELFSTEAL_EXT_CONFIG."
        return 0
    fi
    case "$SELFSTEAL_SERVER" in
        caddy) _selfsteal_caddy_owned_config && _selfsteal_caddy_activate_config ;;
        nginx)
            if _selfsteal_nginx_owned_config; then
                if [[ -s $cert_dir/fullchain.pem && -s $cert_dir/privkey.pem ]]; then
                    _nginx_selfsteal_activate_config tls
                else
                    _nginx_selfsteal_activate_config http
                fi
            fi
            ;;
    esac
}

selfsteal_status() {
    local name=Caddy
    if [[ ${SELFSTEAL_SERVER:-} == nginx ]]; then name=Nginx; fi
    if ! _selfsteal_caddy_owned_config && ! _selfsteal_nginx_owned_config; then
        local wanted_server='' wanted_domain=''
        if [[ ${ENABLE_SELFSTEAL:-no} == yes ]]; then
            wanted_server=${SELFSTEAL_SERVER:-}
            wanted_domain=${NODE_DOMAIN:-}
        fi
        if _selfsteal_external_detect "$wanted_server" "$wanted_domain"; then
            local ext_name=Caddy
            if [[ $_SELFSTEAL_EXT_SERVER == nginx ]]; then ext_name=Nginx; fi
            if systemctl is-active --quiet "${_SELFSTEAL_EXT_SERVER}.service" 2>/dev/null &&
                _selfsteal_verify_https "$_SELFSTEAL_EXT_DOMAIN"; then
                info "Self-steal (внешний, $_SELFSTEAL_EXT_CONFIG): $ext_name отвечает на $_selfsteal_endpoint по HTTPS ($_SELFSTEAL_EXT_DOMAIN)."
            else
                warn "Self-steal (внешний, $_SELFSTEAL_EXT_CONFIG): $ext_name или сертификат для $_SELFSTEAL_EXT_DOMAIN недоступен."
                return 1
            fi
            if [[ $_SELFSTEAL_EXT_SERVER == nginx ]] && ! _selfsteal_external_renewal_active; then
                warn 'Автопродление сертификата Certbot (certbot.timer / cron) не подтверждено.'
                return 1
            fi
            return 0
        fi
        fail 'Отсутствует управляемый конфиг self-steal.'
        return 1
    fi
    if selfsteal_verify; then
        info "Self-steal: $name отвечает на $_selfsteal_endpoint по HTTPS."
    else
        warn "Self-steal: $name или доверенный сертификат для ${NODE_DOMAIN:-домена} недоступен."
        return 1
    fi
    if [[ -f $STATE_DIR/shared-tls/source ]]; then
        info 'Общий сертификат Nginx. Сверка с главным сервером каждые 15 минут.'
        _shared_tls verify "$NODE_DOMAIN" "$STATE_DIR/shared-tls/live/$NODE_DOMAIN" || return
    fi
    if [[ ${SELFSTEAL_SERVER:-} == nginx ]] && ! nginx_selfsteal_renewal_active; then
        fail 'Таймер продления сертификата Nginx не работает.'
        return 1
    fi
}

selfsteal_panel_help() {
    local port
    port=$(selfsteal_public_port) || return
    cat <<EOF_PANEL
  VLESS REALITY и Host · $port/tcp
  realitySettings · target $_selfsteal_endpoint · serverNames ["${NODE_DOMAIN%.}"] · xver 0
EOF_PANEL
}
