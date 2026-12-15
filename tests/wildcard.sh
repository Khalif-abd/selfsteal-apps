#!/usr/bin/env bash
# Offline CLI tests. DNS, Cloudflare and ACME are fixtures, PEM files are real.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp_root="$(mktemp -d)"
trap 'rm -rf "$tmp_root"' EXIT
trap 'echo "Failed at line $LINENO" >&2' ERR
SSA_CONF_DIR="$tmp_root/conf" SSA_DATA_DIR="$tmp_root/data" LOG_FILE="$tmp_root/log"
SSA_ACME_HOME="$tmp_root/issuer" SSA_SKIP_CF_VERIFY=1
for f in common config certs wildcard commands; do source "lib/$f.sh"; done
mkdir -p "$ACME_HOME" "$NGINX_DIR"
touch "$ACME_BIN" "$NGINX_DIR/docker-compose.yml"
chmod +x "$ACME_BIN"
DOMAIN=host.example.org PORT=443 APP=stub PAGE=403 CERT_SOURCE=acme
save_config
save_site
NGINX_RELOAD_CMD=true
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:secp384r1 -nodes -days 90 \
  -subj '/CN=*.example.org' -addext 'subjectAltName=DNS:*.example.org,DNS:example.org' \
  -keyout "$tmp_root/key" -out "$tmp_root/cert" 2>/dev/null
apply_config() { return 0; }
is_interactive() { return 0; }
dig() {
  case "$4" in
    TXT) printf '"first"\n'; if [[ -z "${partial:-}" ]]; then printf '"second"\n'; fi ;;
    CNAME) echo "_acme-challenge.site1.validation.net." ;;
  esac
}
fixture_conf="$ACME_HOME/data/*.example.org_ecc/*.example.org.conf"
acme() {
  echo "$*" >> "$tmp_root/calls"
  if [[ "$1" == --cert-home ]]; then
    [[ "$2" == "$ACME_HOME"/manual.* ]] || exit 1
    shift 2
  fi
  case "$1" in
    --issue)
      if [[ "$3" == --yes-I-know-dns-manual-mode-enough-go-ahead-please ]]; then
        printf "TXT value: 'first'\nTXT value: 'second'\n"
        return 3
      fi
      mkdir -p "$(dirname "$fixture_conf")"
      echo "test=$CF_Zone_ID" > "$fixture_conf"
      [[ -z "${fail_issue:-}" ]] ;;
    --renew) [[ "$*" == *--yes-I-know-dns-manual-mode-enough-go-ahead-please* ]] ;;
    --remove) rm -f "$fixture_conf" ;;
    --install-cert)
      while (( $# )); do
        case "$1" in
          --fullchain-file) cp "$tmp_root/cert" "$2" ;;
          --key-file) cp "$tmp_root/key" "$2" ;;
        esac
        shift
      done ;;
    --cron) return 0 ;;
    *) exit 1 ;;
  esac
}

zone=example.org
name=star.example.org
if partial=1 cert_cmd wildcard "$zone" --manual-dns <<<q; then exit 1; fi
if grep -q -- --renew "$tmp_root/calls"; then exit 1; fi
cert_cmd wildcard "$zone" --manual-dns
[[ ! -e "$CF_DIR" && ! -e "$fixture_conf" && "$(domain_cert_name "$DOMAIN")" == "$name" ]]
cert_cmd reissue "$DOMAIN"
[[ "$(grep -c -- --renew "$tmp_root/calls")" == 2 ]]
cert_cmd renew
cert_cmd export "$name" "$tmp_root/test.tar.gz"
[[ "$(tar tzf "$tmp_root/test.tar.gz" | grep -vc '/$')" == 2 ]]
if cert_cmd wildcard "$zone" --dns-alias wrong.validation.net --force <<<q; then exit 1; fi
[[ ! -e "$CF_DIR" ]]
token="FAKE_TOKEN_123456789012345678901234"
id="0123456789abcdef0123456789abcdef"
cert_cmd wildcard "$zone" --dns-alias site1.validation.net --cf-token "$token" --cf-zone-id "$id" --force
[[ -s "$CF_DIR/aliases/validation.net.env" && ! -e "$CF_DIR/$zone.env" ]]
cert_cmd reissue "$DOMAIN"
[[ "$(grep -c -- '--challenge-alias site1.validation.net' "$tmp_root/calls")" == 2 ]]
cp "$fixture_conf" "$tmp_root/before"
if fail_issue=1 cert_cmd wildcard "$zone" --cloudflare --cf-token "$token" --cf-zone-id "$id" --force; then exit 1; fi
cmp "$fixture_conf" "$tmp_root/before"
[[ "$(_wildcard_method "$zone")" == site1.validation.net ]]
cert_cmd wildcard "$zone" --cloudflare --force
[[ "$(_wildcard_method "$zone")" == cloudflare ]]
cert_cmd wildcard "$zone" --manual-dns --force
[[ ! -e "$fixture_conf" && "$(_wildcard_method "$zone")" == manual ]]
cert_cmd import "$tmp_root/test.tar.gz"
[[ ! -f "$WILDCARD_DIR/$zone" ]]
if ( cert_cmd reissue "$DOMAIN" ); then exit 1; fi
echo 'Wildcard: OK'
