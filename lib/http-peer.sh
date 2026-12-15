# shellcheck shell=bash
# Explicitly trusted HTTP-01 peers per hostname, shared by all site ports.
# Never turn DNS answers into nginx upstreams automatically.
PEER_DIR="$CONF_DIR/http-peers"

_peer_ips() {
  local ip
  [[ -f "$PEER_DIR/$1" ]] || return 0
  while IFS= read -r ip || [[ -n "$ip" ]]; do
    valid_ipv4 "$ip" || return 1
    printf '%s\n' "$ip"
  done < "$PEER_DIR/$1"
}

http_peer_cmd() {
  local d="${1:-}" input="${*:2}" old ip peers=() addresses=()
  [[ -n "$d" ]] || { pick_domain d || return 0; }
  d="$(lower "$d")"
  valid_domain "$d" && domain_exists "$d" || die "Сначала добавьте домен: selfsteal-apps domain add $d --no-cert"
  old="$(_peer_ips "$d")" || die "Проверьте адреса в $PEER_DIR/$d."
  local current="${old//$'\n'/ }"
  if [[ -z "$input" ]]; then
    info "$d: соседние ноды HTTP-01 — ${current:-не заданы}."
    is_interactive || return 0
    info "Перечислите IPv4 всех доверенных нод через пробел. Свои адреса будут исключены."
    info "Эти серверы смогут подтверждать владение доменом."
    ask input "IPv4 через пробел, check — проверить, off — отключить" "$current"
    [[ -n "$input" ]] || return 0
  fi
  if [[ "$input" == check ]]; then
    [[ -n "$old" ]] || die "Для $d не заданы соседние ноды."
    check_dns "$d" || return 1
    _acme_selfcheck "$d" || die "Проверка HTTP-01 для $d не прошла."
    log "$d: все соседи отдали файл с этой ноды ($current)."
    return 0
  fi
  if [[ "$input" == off ]]; then
    rm -f "$PEER_DIR/$d" || return 1
  else
    [[ "$input" != *$'\n'* ]] || die "Укажите адреса в одну строку."
    read -r -a addresses <<<"${input//,/ }"
    for ip in "${addresses[@]}"; do
      valid_ipv4 "$ip" && [[ "$ip" != 127.* && "$ip" != 0.* ]] || die "Некорректный IPv4 ноды: $ip"
      is_server_ip "$ip" && continue
      [[ " ${peers[*]} " == *" $ip "* ]] || peers+=("$ip")
    done
    (( ${#peers[@]} )) || die "Укажите хотя бы один IPv4 другой ноды."
    install -d -m 700 "$PEER_DIR" || return 1
    printf '%s\n' "${peers[@]}" > "$PEER_DIR/$d" || return 1
  fi
  if ! apply_config; then
    if [[ -n "$old" ]]; then printf '%s\n' "$old" > "$PEER_DIR/$d"; else rm -f "$PEER_DIR/$d"; fi
    return 1
  fi
  if [[ "$input" == off ]]; then
    log "$d: соседние ноды HTTP-01 отключены."
  else
    log "$d: соседние ноды HTTP-01 — ${peers[*]}."
    info "После настройки всех нод проверьте на каждой: selfsteal-apps cert peer $d check"
    info "Если сертификата ещё нет: selfsteal-apps cert issue $d"
  fi
}

_http_challenge_upstream() {
  local ip
  [[ -n "$2" ]] || return 0
  printf 'upstream ssa_acme_%s {\n' "$1"
  while IFS= read -r ip; do
    printf '    server %s:80 max_fails=0;\n' "$ip"
  done <<<"$2"
  printf '}\n\n'
}

_http_challenge_location() {
  local fallback="=404"
  [[ -n "$2" ]] && fallback="@acme_peer"
  cat <<EOF_NGINX
    location ^~ /.well-known/acme-challenge/ {
        root /var/www/acme;
        default_type text/plain;
        try_files \$uri $fallback;
    }
EOF_NGINX
  [[ -n "$2" ]] || return 0
  # Only the receiving node searches its peers. A forwarded miss always ends in 404.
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
        proxy_connect_timeout 2s;
        proxy_read_timeout 3s;
        proxy_next_upstream error timeout invalid_header http_403 http_404 http_500 http_502 http_503 http_504;
        proxy_ignore_headers X-Accel-Redirect;
        proxy_pass http://ssa_acme_$1\$uri;
    }
EOF_NGINX
}
