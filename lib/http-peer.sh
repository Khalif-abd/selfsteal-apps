# shellcheck shell=bash
# One explicit, trusted HTTP-01 peer per hostname, shared by all site ports.
# Never turn DNS answers into nginx upstreams automatically.
PEER_DIR="$CONF_DIR/http-peers"

_peer_ip() {
  local ip
  [[ -f "$PEER_DIR/$1" ]] || return 0
  ip="$(cat "$PEER_DIR/$1")"
  valid_ipv4 "$ip" || return 1
  printf '%s' "$ip"
}

http_peer_cmd() {
  local d="${1:-}" ip="${2:-}" old
  [[ -n "$d" ]] || { pick_domain d || return 0; }
  d="$(lower "$d")"
  valid_domain "$d" && domain_exists "$d" || die "Сначала добавьте домен: selfsteal-apps domain add $d --no-cert"
  old="$(_peer_ip "$d" || true)"
  if [[ -z "$ip" ]]; then
    info "$d: вторая нода HTTP-01 — ${old:-не задана}."
    is_interactive || return 0
    info "На обеих нодах укажите IPv4 друг друга. Доверяйте только своим серверам: они смогут подтверждать владение доменом."
    ask ip "IPv4 второй ноды, check — проверить, off — отключить" "$old"
    [[ -n "$ip" ]] || return 0
  fi
  if [[ "$ip" == check ]]; then
    [[ -n "$old" ]] || die "Для $d не задана вторая нода."
    _acme_selfcheck "$d" || die "Проверка HTTP-01 для $d не прошла."
    log "$d: вторая нода $old отдала файл с этой ноды."
    return 0
  fi
  if [[ "$ip" == off ]]; then
    rm -f "$PEER_DIR/$d" || return 1
  else
    valid_ipv4 "$ip" && [[ "$ip" != 127.* && "$ip" != 0.* ]] || die "Укажите IPv4 второй ноды или off."
    if is_server_ip "$ip"; then die "$ip принадлежит этой ноде. Укажите адрес второй."; fi
    install -d -m 700 "$PEER_DIR" || return 1
    printf '%s\n' "$ip" > "$PEER_DIR/$d" || return 1
  fi
  if ! apply_config; then
    if [[ -n "$old" ]]; then printf '%s\n' "$old" > "$PEER_DIR/$d"; else rm -f "$PEER_DIR/$d"; fi
    return 1
  fi
  if [[ "$ip" == off ]]; then
    log "$d: вторая нода HTTP-01 отключена."
  else
    log "$d: вторая нода HTTP-01 — $ip."
    info "После взаимной настройки проверьте на обеих нодах: selfsteal-apps cert peer $d check"
    info "Если сертификата ещё нет: selfsteal-apps cert issue $d"
  fi
}

_http_challenge_location() {
  local peer fallback="=404"
  peer="$(_peer_ip "$1")" || die "Некорректная настройка HTTP-01 для $1."
  [[ -n "$peer" ]] && fallback="@acme_peer"
  cat <<EOF_NGINX
    location ^~ /.well-known/acme-challenge/ {
        root /var/www/acme;
        default_type text/plain;
        try_files \$uri $fallback;
    }
EOF_NGINX
  [[ -n "$peer" ]] || return 0
  # Only forward a missing token, once. No original query, cookies, headers or body.
  cat <<EOF_NGINX

    location @acme_peer {
        if (\$http_x_ssa_acme_hop != "") { return 404; }
        if (\$request_method !~ ^(GET|HEAD)\$) { return 405; }
        if (\$uri !~ "^/\\.well-known/acme-challenge/[A-Za-z0-9_-]+\$") { return 404; }
        proxy_pass_request_headers off;
        proxy_pass_request_body off;
        proxy_set_header Content-Length "";
        proxy_set_header Host $1;
        proxy_set_header X-SSA-ACME-Hop 1;
        proxy_connect_timeout 3s;
        proxy_read_timeout 5s;
        proxy_ignore_headers X-Accel-Redirect;
        proxy_pass http://$peer:80\$uri;
    }
EOF_NGINX
}
