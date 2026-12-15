# shellcheck shell=bash
# Wildcard DNS-01: direct Cloudflare, delegated Cloudflare or interactive TXT.
# Only this node knows the method. Never put it or credentials in cert export.
WILDCARD_DIR="$CONF_DIR/wildcards"

_wildcard_method() {
  local f="$WILDCARD_DIR/$1"
  if [[ -f "$f" ]]; then cat "$f"; else printf cloudflare; fi
}

# Poll on demand: do not submit a challenge while the resolver still sees old data.
_require_dig() {
  have dig || pkg_install dnsutils || pkg_install bind-utils || pkg_install bind-tools || true
  have dig || die "Для проверки DNS установите dig (dnsutils или bind-utils)."
}

_wait_dns() {
  local type="$1" host="$2" records value missing answer
  shift 2
  while :; do
    records="$(dig +time=4 +tries=1 +short "$type" "$host." 2>/dev/null || true)"
    case "$type" in
      TXT) records="$(tr -d '"' <<<"$records")" ;;
      CNAME) records="$(lower "$records" | sed 's/\.$//')" ;;
    esac
    missing=0
    for value in "$@"; do
      grep -Fxq -- "$value" <<<"$records" || missing=1
    done
    (( missing )) || return 0
    warn "$host: пока видны не все ожидаемые записи $type."
    is_interactive || return 1
    read -r -p "Enter — проверить ещё раз, q — отменить: " answer || return 1
    [[ -z "$answer" ]] || return 1
  done
}

# acme.sh saves a pending manual order on --issue and resumes it on --renew.
# A fresh cert home keeps this two-step exchange out of cron, even on cancellation.
_manual_wildcard() (
  local zone="$1" name="$2" main="*.$1" tmp out rc=0 value
  local ack=--yes-I-know-dns-manual-mode-enough-go-ahead-please values=()
  is_interactive || die "Ручной TXT требует интерактивного терминала."
  _require_dig
  umask 077
  tmp="$(mktemp -d "$ACME_HOME/manual.XXXXXXXX")" || return 1
  trap 'rm -rf "$tmp"' EXIT
  info "Запрашиваю $main и $zone. Для продления понадобится новый TXT."
  out="$(ACME_NO_COLOR=1 acme --cert-home "$tmp" --issue --dns "$ack" -d "$main" -d "$zone" \
    --server "$ACME_SERVER" --keylength ec-384 2>&1)" || rc=$?
  # Some versions return 1 instead of 3 for a pending challenge. An already
  # authorized account can also finish immediately without any DNS changes.
  if (( rc != 0 )); then
    mapfile -t values < <(sed -nE "s/.*[Tt][Xx][Tt] value: '([A-Za-z0-9_-]+)'.*/\\1/p" <<<"$out")
    if (( ! ${#values[@]} || (rc != 1 && rc != 3) )); then
      tail -n 12 <<<"$out" >&2
      return 1
    fi
    printf '\nДобавьте все значения одновременно, каждое отдельной записью с одним именем:\n'
    for value in "${values[@]}"; do printf '  _acme-challenge.%s  TXT  %s\n' "$zone" "$value"; done
    _wait_dns TXT "_acme-challenge.$zone" "${values[@]}" || return 1
    info "Проверяю владение доменом через ACME..."
    out="$(acme --cert-home "$tmp" --renew --ecc -d "$main" "$ack" --server "$ACME_SERVER" 2>&1)" ||
      { tail -n 12 <<<"$out" >&2; return 1; }
    info "Проверка пройдена. Добавленные TXT можно удалить."
  fi
  acme --cert-home "$tmp" --install-cert --ecc -d "$main" \
    --fullchain-file "$tmp/fullchain.pem" --key-file "$tmp/privkey.pem" >/dev/null || return 1
  [[ -s "$tmp/fullchain.pem" && -s "$tmp/privkey.pem" ]] || return 1
  install -d -m 700 "$(store_dir "$name")" || return 1
  if store_renewed_here "$name"; then
    acme --remove -d "$main" --ecc >/dev/null || die "Не удалось отключить старое автопродление."
  fi
  install -m 644 "$tmp/fullchain.pem" "$(cert_path "$name")" &&
    install -m 600 "$tmp/privkey.pem" "$(cert_key_path "$name")"
)

# Method is "cloudflare", "manual" or the target suffix of the CNAME.
_wildcard_auto() (
  local zone="$1" name="$2" method="$3" token="$4" zid="$5" force="$6"
  umask 077
  local dns_zone="$zone" creds="$CF_DIR" out rc=0
  local args=(--issue --dns "${SSA_DNS_HOOK:-dns_cf}" -d "*.$zone" -d "$zone" --server "$ACME_SERVER" --keylength ec-384)
  if [[ "$method" != cloudflare ]]; then
    dns_zone="$(registrable_zone "$method")"
    [[ "$dns_zone" != "$(registrable_zone "$zone")" ]] || die "Для DNS Alias укажите имя в отдельной технической зоне."
    creds="$CF_DIR/aliases"
    _require_dig
    printf '\nОставьте эту запись для автопродления (в Cloudflare — DNS only):\n'
    printf '  _acme-challenge.%s  CNAME  _acme-challenge.%s.\n' "$zone" "$method"
    _wait_dns CNAME "_acme-challenge.$zone" "_acme-challenge.$method" || return 1
    info "Нужны права DNS только на техническую зону $dns_zone."
    args+=(--challenge-alias "$method")
  fi
  cf_credentials "$dns_zone" "$token" "$zid" "$creds"
  (( force )) && args+=(--force)
  # Local ACME test server options.
  local extra=()
  read -r -a extra <<<"${SSA_ACME_EXTRA:-}"
  args+=("${extra[@]}")
  # acme.sh writes the validation method before contacting the CA. Preserve the
  # working renewal profile (including its key) if the new order fails.
  local profile="$ACME_HOME/data/*.${zone}_ecc" backup
  backup="$(mktemp -d "$ACME_HOME/backup.XXXXXXXX")" || return 1
  trap 'rm -rf "$backup"' EXIT
  if [[ -d "$profile" ]]; then cp -a "$profile" "$backup/profile" || return 1; fi
  info "Выпускаю *.$zone + $zone через Cloudflare ($dns_zone)..."
  out="$(CF_Token="$CF_TOKEN" CF_Zone_ID="$CF_ZONE_ID" acme "${args[@]}" 2>&1)" || rc=$?
  if (( rc != 0 && rc != 2 )); then
    if [[ -d "$backup/profile" ]]; then
      cp -a "$backup/profile/." "$profile/" || die "Не удалось восстановить профиль ACME."
    else
      rm -f "$profile/*.$zone.conf"
    fi
    tail -n 15 <<<"$out" >&2
    warn "Проверьте права токена (Zone → DNS → Edit на $dns_zone) и Zone ID."
    return 1
  fi
  # With cached authorizations dns_cf_add never runs, so acme.sh may lack
  # the per-domain credentials needed on the next unattended renewal.
  local conf="$profile/*.$zone.conf"
  if [[ "${SSA_DNS_HOOK:-dns_cf}" == dns_cf && -f "$conf" ]]; then
    {
      sed -E '/^CF_(Token|Zone_ID)=/d' "$conf" &&
      printf "CF_Token='%s'\nCF_Zone_ID='%s'\n" "$CF_TOKEN" "$CF_ZONE_ID"
    } > "$backup/renew.conf" && mv "$backup/renew.conf" "$conf" || return 1
  fi
  _acme_install_cert "*.$zone" "$name" || { err "Не удалось установить сертификат в $(store_dir "$name")."; return 1; }
)

wildcard_issue() {
  local input="" token="" zid="" force=0 method="" zone name previous
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --cf-token|--cf-zone-id|--dns-alias)
        [[ -n "${2:-}" && "$2" != -* ]] || die "Нужно значение для $1."
        case "$1" in
          --cf-token) token="$2";;
          --cf-zone-id) zid="$2";;
          --dns-alias)
            [[ -z "$method" ]] || die "Выберите один способ проверки DNS."
            method="$(lower "${2%.}")"
            valid_domain "$method" || die "Укажите имя в технической зоне без _acme-challenge."
            ;;
        esac
        shift 2;;
      --manual-dns|--cloudflare)
        [[ -z "$method" ]] || die "Выберите один способ проверки DNS."
        if [[ "$1" == --manual-dns ]]; then method=manual; else method=cloudflare; fi
        shift;;
      --force) force=1; shift;;
      -*) die "Неизвестная опция: $1";;
      *) input="$1"; shift;;
    esac
  done
  [[ -n "$input" ]] || ask input "Домен или поддомен зоны (например example.com)"
  pick_zone zone "$input"
  name="$(wildcard_name "$zone")"
  previous="$(_wildcard_method "$zone")"
  method="${method:-$previous}"
  if [[ "$method" == manual ]]; then
    [[ -z "$token$zid" ]] || die "Ручная проверка не использует токен или Zone ID."
    is_interactive || die "Ручной TXT требует интерактивного терминала."
  elif [[ "$method" != cloudflare ]]; then
    valid_domain "$method" || die "Некорректный DNS Alias: $method"
  fi
  if store_has "$name" && (( ! force )); then
    if [[ "$previous" != "$method" ]]; then
      confirm "Сменить способ проверки для *.$zone и перевыпустить сертификат?" n || return 0
      force=1
    elif [[ "$method" == manual ]] || ! store_renewed_here "$name"; then
      warn "Wildcard для $zone уже есть: $(store_summary "$name")"
      confirm "Выпустить новый сертификат на этой ноде?" n || return 0
    fi
  fi
  ensure_acme
  install -d -m 700 "$WILDCARD_DIR" || return 1
  if [[ "$method" == manual ]]; then
    _manual_wildcard "$zone" "$name" || { err "Выпуск через ручной TXT не завершён."; return 1; }
  else
    _wildcard_auto "$zone" "$name" "$method" "$token" "$zid" "$force" || return 1
  fi
  printf '%s\n' "$method" > "$WILDCARD_DIR/$zone" || return 1
  log "Wildcard *.$zone готов: $(store_summary "$name")"
  _adopt_wildcard_for_zone "$zone"
}

# Shared by the certificate menu and the interactive domain wizard.
wildcard_menu() {
  local choice target
  is_installed || die "Не установлено."
  choose choice "Как подтвердить владение доменом?" 1 \
    "Cloudflare API — автопродление" \
    "Ручной TXT — любой провайдер, без автопродления" \
    "DNS Alias — CNAME на техническую зону Cloudflare, автопродление"
  case "$choice" in
    Cloudflare*) wildcard_issue "$@" --cloudflare ;;
    Ручной*) wildcard_issue "$@" --manual-dns ;;
    DNS*)
      ask target "Уникальное имя в технической зоне без _acme-challenge (например site1.validation.net)"
      wildcard_issue "$@" --dns-alias "$target" ;;
  esac
}
