#!/usr/bin/env bash
# Two to four disposable nginx instances, no DNS/ACME requests. Run as a non-root user.
set -euo pipefail
cd "$(dirname "$0")/.."
NGINX_BIN="${NGINX_BIN:-nginx}"
tmp="$(mktemp -d)"
domain=shared.example.org
host=127.0.0.1
base=${TEST_PORT:-19880}
pids=()
count=${1:-4}
[[ "$count" =~ ^[234]$ ]]
nodes=() ips=() replacements=()
for ((i=1; i<=count; i++)); do
  nodes+=("$i")
  ips+=("192.0.2.$i")
  replacements+=(-e "s/192\.0\.2\.$i:80/$host:$((base+i))/")
done
resolve_fixture() {
  PUBLIC_IP="192.0.2.$n"
  is_server_ip() { [[ "$1" == "$PUBLIC_IP" ]]; }
  resolve_a() { printf '%s\n' "${fixtures[@]}"; }
}
fixtures=("${ips[@]}")
cleanup() {
  local pid
  for pid in "${pids[@]}"; do kill -QUIT "$pid" 2>/dev/null || true; done
  wait || true
  rm -rf "$tmp"
}
trap cleanup EXIT
trap 'echo "Failed at line $LINENO" >&2' ERR

node() (
  local n="$1" home="$tmp/$1"
  SSA_CONF_DIR="$home/config" SSA_DATA_DIR="$home/data" LOG_FILE="$home/log"
  for f in common config nginx certs wildcard http-peer commands; do source "lib/$f.sh"; done
  LISTEN_MODE=tcp TCP_PORT=$((base+10+n)) PROXY_PROTOCOL=0
  DOMAIN="$domain" APP=stub PAGE=403 PORT=443
  save_site
  mkdir -p "$home/logs" "$NGINX_SITES" "$ACME_WEBROOT/.well-known/acme-challenge" "$NGINX_SSL/$domain"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:secp384r1 -nodes -days "$((n*30))" \
    -subj "/CN=$domain" -addext "subjectAltName=DNS:$domain" \
    -keyout "$(cert_key_path "$domain")" -out "$(cert_path "$domain")" 2>/dev/null
  is_installed() { return 0; }
  resolve_fixture
  apply_config() { render_site "$domain"; }
  if ( cert_cmd peer "$domain" "192.0.2.999" ) >/dev/null 2>&1; then exit 1; fi
  if (( count == 2 )); then
    cert_cmd peer "$domain" "192.0.2.$((3-n))"
  else
    cert_cmd peer "$domain" "${ips[@]}" "${ips[0]}"
  fi
  [[ "$(grep -c 'max_fails=0' "$NGINX_SITES/$domain.conf")" == "$((count-1))" ]]
  if grep -Fq "server $PUBLIC_IP:80" "$NGINX_SITES/$domain.conf"; then exit 1; fi
  {
    echo 'events {} http {'
    sed -e "s/listen 80;/listen $host:$((base+n));/" \
        "${replacements[@]}" \
        -e "s|/var/www/acme|$ACME_WEBROOT|g" -e "s|/etc/nginx/ssl|$NGINX_SSL|g" "$NGINX_SITES/$domain.conf"
    echo '}'
  } > "$home/nginx.conf"
  "$NGINX_BIN" -t -p "$home/" -c nginx.conf
  echo "response-$n" > "$ACME_WEBROOT/.well-known/acme-challenge/token-$n"
)
check_peer() (
  local n="$1" home="$tmp/$1"
  SSA_CONF_DIR="$home/config" SSA_DATA_DIR="$home/data" LOG_FILE="$home/log"
  for f in common config nginx certs wildcard http-peer commands; do source "lib/$f.sh"; done
  is_installed() { return 0; }
  apply_config() { render_site "$domain"; }
  resolve_fixture
  # Only translate port 80 to our loopback ports. Exercise the real check and curl requests.
  curl() {
    local target="$n" url="${!#}"
    if [[ "$*" =~ :192\.0\.2\.([0-9]+) ]]; then target="${BASH_REMATCH[1]}"; fi
    command curl --noproxy '*' -fsS --max-time 3 -H "Host: $domain" "http://$host:$((base+target))/${url#http://$domain/}"
  }
  # An unconfigured DNS address must stop even forced issuance before contacting ACME.
  ensure_acme() { return 0; }
  container_running() { return 0; }
  acme() { touch "$home/unexpected-order"; return 1; }
  fixtures+=("192.0.2.99")
  if issue_cert "$domain" force >/dev/null 2>&1; then exit 1; fi
  [[ ! -e "$home/unexpected-order" ]]
  fixtures=("${ips[@]}")
  cert_cmd peer "$domain" check
  cert_cmd peer "$domain" off
  if grep -q '@acme_peer' "$NGINX_SITES/$domain.conf"; then exit 1; fi
)
for i in "${nodes[@]}"; do
  node "$i"
  "$NGINX_BIN" -p "$tmp/$i/" -c nginx.conf -g 'daemon off;' &
  pids+=("$!")
done
request() {
  curl --noproxy '*' -sS --max-time 3 -H "Host: $domain" "http://$host:$((base+$1))/$2" "${@:3}"
}
status() { request "$@" -o /dev/null -w '%{http_code}'; }
path=.well-known/acme-challenge
for i in "${nodes[@]}"; do
  for _ in {1..30}; do request "$i" "" &>/dev/null && break; sleep 0.1; done
  kill -0 "${pids[$((i-1))]}"
done
for i in "${nodes[@]}"; do
  check_peer "$i"
  for j in "${nodes[@]}"; do
    [[ "$(request "$i" "$path/token-$j")" == "response-$j" ]]
  done
  [[ "$(status "$i" "$path/missing")" == 404 ]]
  [[ "$(status "$i" "$path/token-$((i%count+1))" -H 'X-SSA-ACME-Hop: 1')" == 404 ]]
  [[ "$(status "$i" "$path/token-$((i%count+1))" -X POST)" == 405 ]]
  [[ "$(status "$i" anything)" == 301 ]]
  openssl s_client -connect "$host:$((base+10+i))" -servername "$domain" </dev/null 2>/dev/null |
    openssl x509 -noout -fingerprint > "$tmp/$i/live"
  openssl x509 -in "$tmp/$i/data/nginx/ssl/$domain/fullchain.pem" -noout -fingerprint | cmp - "$tmp/$i/live"
done
if cmp -s "$tmp/1/live" "$tmp/2/live"; then exit 1; fi
# Rotate only A. Its peer must keep serving its original leaf.
dir="$tmp/1/data/nginx/ssl/$domain"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:secp384r1 -nodes -days 90 \
  -subj "/CN=$domain" -addext "subjectAltName=DNS:$domain" \
  -keyout "$dir/next.key" -out "$dir/next.pem" 2>/dev/null
# nginx can reuse TLS objects if inode and mtime match within the same second.
mv "$dir/next.key" "$dir/privkey.pem"
mv "$dir/next.pem" "$dir/fullchain.pem"
kill -HUP "${pids[0]}"
for _ in {1..30}; do
  sleep 0.1
  openssl s_client -connect "$host:$((base+11))" -servername "$domain" </dev/null 2>/dev/null |
    openssl x509 -noout -fingerprint > "$tmp/updated"
  cmp -s "$tmp/1/live" "$tmp/updated" || break
done
openssl x509 -in "$dir/fullchain.pem" -noout -fingerprint | cmp - "$tmp/updated"
openssl s_client -connect "$host:$((base+12))" -servername "$domain" </dev/null 2>/dev/null |
  openssl x509 -noout -fingerprint | cmp - "$tmp/2/live"
echo "HTTP-01: $count nodes OK"
