#!/usr/bin/env bash
# Hysteria 2 + per-user Cloudflare WARP manager
# Target: fresh Ubuntu 24.04 VPS with systemd. No kernel WireGuard/TUN routing.
# This script intentionally refuses to overwrite an existing Hysteria config/service.
set -Eeuo pipefail
umask 077

APP="hy2-warp"
BASE="/opt/${APP}"
BIN="${BASE}/bin"
ETC="/etc/${APP}"
STATE="/var/lib/${APP}"
USERS="${STATE}/users.tsv"
PROFILE="${ETC}/warp-profile.json"
HY2_CONFIG="${ETC}/hysteria.yaml"
XRAY_CONFIG="${ETC}/xray.json"
HY2_UNIT="${APP}-hysteria.service"
XRAY_UNIT="${APP}-xray.service"
HY2_PORT="443"
SOCKS_PORT="10808"
DOMAIN=""
EMAIL=""

log()  { printf '\n[+] %s\n' "$*"; }
warn() { printf '\n[!] %s\n' "$*" >&2; }
err()  { printf '\n[ERROR] %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }

need_root() { [[ ${EUID:-$(id -u)} -eq 0 ]] || die "Запусти от root: sudo bash $0"; }

installed() { [[ -x "$BIN/hysteria" && -x "$BIN/xray" && -f "$HY2_CONFIG" ]]; }

check_platform() {
  [[ -r /etc/os-release ]] || die "Не удалось определить ОС."
  # shellcheck disable=SC1091
  . /etc/os-release
  [[ "${ID:-}" == "ubuntu" && "${VERSION_ID:-}" == "24.04" ]] || die "Этот вариант скрипта рассчитан на Ubuntu 24.04. Обнаружено: ${PRETTY_NAME:-unknown}."
  command -v systemctl >/dev/null 2>&1 || die "systemd не найден."
}

validate_domain() {
  local d="$1"
  [[ "$d" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]] || return 1
}

validate_user() {
  [[ "$1" =~ ^[a-zA-Z0-9._-]{1,32}$ ]]
}

install_packages() {
  log "Установка системных утилит"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends ca-certificates curl jq openssl wireguard-tools qrencode unzip coreutils iproute2
}

fetch_latest_asset() {
  # args: repo asset-name destination
  local repo="$1" asset="$2" destination="$3" release url digest expected actual
  release="$(curl -fsS --connect-timeout 10 --max-time 40 "https://api.github.com/repos/${repo}/releases/latest")" || return 1
  url="$(jq -er --arg n "$asset" '.assets[] | select(.name == $n) | .browser_download_url' <<<"$release" | head -n1)" || return 1
  digest="$(jq -r --arg n "$asset" '.assets[] | select(.name == $n) | .digest // empty' <<<"$release" | head -n1)"
  [[ -n "$url" && "$url" != "null" ]] || return 1
  curl -fL --connect-timeout 10 --max-time 180 "$url" -o "$destination" || return 1
  if [[ "$digest" == sha256:* ]]; then
    expected="${digest#sha256:}"
    actual="$(sha256sum "$destination" | awk '{print $1}')"
    [[ "$actual" == "$expected" ]] || { err "SHA-256 не совпал для ${asset}."; return 1; }
  else
    warn "GitHub API не предоставил SHA-256 для ${asset}; загрузка не будет принята без отдельной проверки."
    return 1
  fi
}

install_binaries() {
  local arch hy2_asset xray_asset tmp latest
  mkdir -p "$BIN"
  case "$(uname -m)" in
    x86_64) hy2_asset="hysteria-linux-amd64"; xray_asset="Xray-linux-64.zip" ;;
    aarch64|arm64) hy2_asset="hysteria-linux-arm64"; xray_asset="Xray-linux-arm64-v8a.zip" ;;
    *) die "Неподдерживаемая архитектура: $(uname -m). Поддерживаются x86_64 и aarch64." ;;
  esac
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN

  log "Загрузка официального Hysteria 2 с проверкой SHA-256"
  fetch_latest_asset HyNetworks/hysteria "$hy2_asset" "$tmp/hysteria" || die "Не удалось загрузить или проверить Hysteria 2."
  install -m 0755 "$tmp/hysteria" "$BIN/hysteria"
  "$BIN/hysteria" version || die "Hysteria не запускается."

  log "Загрузка официального Xray-core с проверкой SHA-256"
  fetch_latest_asset XTLS/Xray-core "$xray_asset" "$tmp/xray.zip" || die "Не удалось загрузить или проверить Xray-core."
  unzip -q "$tmp/xray.zip" xray -d "$tmp/xray"
  [[ -x "$tmp/xray/xray" ]] || die "В архиве Xray не найден исполняемый файл."
  install -m 0755 "$tmp/xray/xray" "$BIN/xray"
  "$BIN/xray" version | head -n2
  rm -rf "$tmp"
  trap - RETURN
}

port_free() {
  local proto="$1" port="$2"
  if [[ "$proto" == "udp" ]]; then
    ! ss -H -lun "sport = :${port}" | grep -q .
  else
    ! ss -H -ltn "sport = :${port}" | grep -q .
  fi
}

prompt_install_details() {
  local default_domain="" default_email=""
  read -r -p "Домен для Hysteria 2 (например vpn.example.com): " DOMAIN
  validate_domain "$DOMAIN" || die "Некорректное доменное имя. Нужен домен с DNS A/AAAA на IP этого VPS."
  read -r -p "Email для Let's Encrypt: " EMAIL
  [[ "$EMAIL" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || die "Некорректный email."
}

check_ports_before_install() {
  port_free udp 443 || die "UDP/443 уже занят. Скрипт не будет останавливать чужие службы."
  port_free tcp 80 || die "TCP/80 уже занят. Для автоматического сертификата Hysteria нужен свободный TCP/80. Скрипт не будет останавливать чужие службы."
}

create_initial_user() {
  local username password
  read -r -p "Имя первого пользователя [user1]: " username
  username="${username:-user1}"
  validate_user "$username" || die "Имя: 1–32 символа; разрешены латиница, цифры, точка, дефис и подчёркивание."
  password="$(openssl rand -hex 18)"
  printf '%s\t%s\t0\n' "$username" "$password" > "$USERS"
  chmod 600 "$USERS"
  printf '\nПервый пользователь: %s\nПароль: %s\n' "$username" "$password"
}

build_xray_config() {
  # args: profile-path destination-json socks-port
  local profile_path="$1" destination="$2" port="$3"
  local sk addr pub endpoint reserved
  [[ -s "$profile_path" ]] || return 1
  sk="$(jq -er '.private_key' "$profile_path")" || return 1
  pub="$(jq -er '.peer_public_key' "$profile_path")" || return 1
  endpoint="$(jq -er '.endpoint' "$profile_path")" || return 1
  reserved="$(jq -cer '.reserved' "$profile_path")" || return 1
  addr="$(jq -cer '.addresses' "$profile_path")" || return 1
  jq -n \
    --arg sk "$sk" \
    --arg pub "$pub" \
    --arg endpoint "$endpoint" \
    --argjson addr "$addr" \
    --argjson reserved "$reserved" \
    --argjson port "$port" \
    '{
      log: {loglevel: "warning"},
      inbounds: [{listen: "127.0.0.1", port: $port, protocol: "socks", settings: {auth: "noauth", udp: true}}],
      outbounds: [{
        protocol: "wireguard",
        settings: {
          secretKey: $sk,
          address: $addr,
          peers: [{publicKey: $pub, endpoint: $endpoint, keepAlive: 25, allowedIPs: ["0.0.0.0/0", "::/0"]}],
          mtu: 1280,
          reserved: $reserved,
          remoteDNS: ["1.1.1.1", "1.0.0.1"],
          noKernelTun: true
        }
      }]
    }' > "$destination" || return 1
  chmod 600 "$destination"
}

wait_for_port() {
  local port="$1" i
  for i in $(seq 1 12); do
    if ss -H -ltn "sport = :${port}" | grep -q .; then return 0; fi
    sleep 1
  done
  return 1
}

probe_warp_proxy() {
  local port="$1" trace errfile reason warp_line
  errfile="$STATE/warp-probe-${port}.err"
  : > "$errfile"
  chmod 600 "$errfile"
  if ! trace="$(curl -fsS --connect-timeout 5 --max-time 12 --socks5-hostname "127.0.0.1:${port}" "https://www.cloudflare.com/cdn-cgi/trace" 2>"$errfile")"; then
    reason="$(tr '\n' ' ' < "$errfile" | cut -c1-220)"
    warn "Проверка через SOCKS ${port} не прошла: ${reason:-curl не вернул подробностей}."
    return 1
  fi
  if ! grep -Eq '^warp=(on|plus)
  local profile_path="$1" port="10987" cfg="$STATE/test-xray.json" logf="$STATE/test-xray.log" pid=""
  build_xray_config "$profile_path" "$cfg" "$port" || return 1
  "$BIN/xray" run -test -c "$cfg" >/dev/null 2>&1 || return 1
  "$BIN/xray" run -c "$cfg" >"$logf" 2>&1 &
  pid=$!
  local ok=0
  if wait_for_port "$port"; then
    if probe_warp_proxy "$port"; then ok=1; fi
  fi
  kill "$pid" >/dev/null 2>&1 || true
  wait "$pid" >/dev/null 2>&1 || true
  rm -f "$cfg"
  [[ "$ok" -eq 1 ]]
}

make_warp_profile() {
  # args: destination path; registration response is read from stdin
  local destination="$1" response_file="$STATE/warp-response.json"
  cat > "$response_file" || return 1
  jq -e '.id and .token and .config.client_id and (.config.peers | length > 0) and .config.interface.addresses.v4' "$response_file" >/dev/null || {
    err "Cloudflare вернул неожиданный ответ регистрации. Существующий профиль не трогаем."
    return 1
  }
  python3 - "$response_file" "$destination" <<'PY'
import base64, json, sys
src, dst = sys.argv[1:]
with open(src, encoding="utf-8") as f:
    r=json.load(f)
cfg=r["config"]
client_id=cfg.get("client_id", "")
try:
    reserved=list(base64.b64decode(client_id, validate=True))
except Exception as e:
    raise SystemExit(f"Не удалось декодировать Cloudflare client_id: {e}")
if len(reserved) != 3:
    raise SystemExit(f"Cloudflare client_id декодировался в {len(reserved)} байт вместо 3.")
addresses=cfg["interface"]["addresses"]
addrs=[]
for key, suffix in (("v4","/32"),("v6","/128")):
    value=addresses.get(key)
    if value:
        value=str(value)
        if "/" not in value: value += suffix
        addrs.append(value)
if not addrs:
    raise SystemExit("Cloudflare не вернул адреса WARP.")
peers=cfg["peers"]
peer=peers[0]
endpoint=peer.get("endpoint", {})
if isinstance(endpoint, str):
    ep=endpoint
else:
    ep=endpoint.get("host")
    if not ep:
        v4=endpoint.get("v4")
        v6=endpoint.get("v6")
        if v4: ep=f"{v4}:2408"
        elif v6: ep=f"[{v6}]:2408"
if not ep:
    ep="engage.cloudflareclient.com:2408"
profile={
    "device_id": r["id"],
    "token": r["token"],
    "private_key": r.get("private_key"),
    "peer_public_key": peer.get("public_key"),
    "endpoint": ep,
    "addresses": addrs,
    "reserved": reserved,
}
if not profile["private_key"] or len(profile["private_key"]) < 40:
    raise SystemExit("В ответе регистрации нет корректного private_key.")
if not profile["peer_public_key"]:
    raise SystemExit("В ответе регистрации нет peer public key.")
with open(dst,"w",encoding="utf-8") as f:
    json.dump(profile,f,indent=2)
    f.write("\n")
PY
  local py_status=$?
  [[ "$py_status" -eq 0 ]] || return 1
  chmod 600 "$destination"
}

register_warp() {
  local mode="${1:-first}" old_present=0 tmp resp private public tos payload code
  [[ -s "$PROFILE" ]] && old_present=1
  if [[ "$mode" == "first" && "$old_present" -eq 1 ]]; then
    warn "WARP-профиль уже существует. Для замены используй пункт повторной регистрации."
    return 1
  fi
  tmp="$(mktemp -d "$STATE/warp-register.XXXXXX")"
  resp="$tmp/response.json"
  private="$(wg genkey)" || { rm -rf "$tmp"; return 1; }
  public="$(printf '%s' "$private" | wg pubkey)" || { rm -rf "$tmp"; return 1; }
  tos="$(date -u +'%Y-%m-%dT%H:%M:%S.000Z')"
  payload="$(jq -n --arg key "$public" --arg tos "$tos" '{key:$key,tos:$tos}')"

  log "Регистрация нового WARP-устройства в Cloudflare"
  warn "Cloudflare использует недокументированный клиентский API. Если он не ответит, текущий профиль останется нетронутым."
  code="$(curl -4 -sS --connect-timeout 10 --max-time 35 --tlsv1.3 \
    -H 'CF-Client-Version: a-7.21-0721' \
    -H 'Content-Type: application/json' \
    -H 'User-Agent: okhttp/3.12.1' \
    -o "$resp" -w '%{http_code}' \
    --data "$payload" 'https://api.cloudflareclient.com/v0a2158/reg' 2>"$tmp/curl.err" || true)"
  if [[ "$code" != 2* ]]; then
    err "Cloudflare API не завершил регистрацию (HTTP ${code:-нет ответа})."
    [[ -s "$tmp/curl.err" ]] && sed -n '1,3p' "$tmp/curl.err" >&2
    rm -rf "$tmp"
    return 1
  fi
  jq --arg pk "$private" '. + {private_key:$pk}' "$resp" > "$tmp/response-with-key.json" || { rm -rf "$tmp"; return 1; }
  if ! make_warp_profile "$tmp/profile.json" < "$tmp/response-with-key.json"; then
    rm -rf "$tmp"
    return 1
  fi

  log "Проверка нового профиля WARP до замены рабочего"
  if ! test_profile_on_temp_port "$tmp/profile.json"; then
    err "Новая регистрация получена, но проверка WARP не прошла."
    warn "Рабочий профиль не заменён. Диагностика: $STATE/test-xray.log"
    rm -rf "$tmp"
    return 1
  fi

  if [[ "$old_present" -eq 1 ]]; then
    cp -a "$PROFILE" "${PROFILE}.backup.$(date +%Y%m%d-%H%M%S)"
  fi
  cp "$tmp/profile.json" "$PROFILE"
  build_xray_config "$PROFILE" "$XRAY_CONFIG" "$SOCKS_PORT" || {
    err "Новый Xray config не собрался; выполняю откат."
    rollback_warp_profile "$old_present"
    rm -rf "$tmp"
    return 1
  }
  systemctl restart "$XRAY_UNIT" || true
  if ! systemctl is-active --quiet "$XRAY_UNIT" || ! wait_for_warp_proxy "$SOCKS_PORT"; then
    failed_profile="$STATE/warp-profile.failed.$(date +%Y%m%d-%H%M%S).json"
    cp "$tmp/profile.json" "$failed_profile"
    chmod 600 "$failed_profile"
    err "Постоянная служба не прошла проверку WARP; выполняю откат."
    warn "Проверочный профиль сохранён с правами root-only: $failed_profile"
    warn "Диагностика curl: $STATE/warp-probe-${SOCKS_PORT}.err; ответ Cloudflare (если был): $STATE/warp-probe-${SOCKS_PORT}.trace"
    rollback_warp_profile "$old_present"
    rm -rf "$tmp"
    return 1
  fi

  # Revoke the old registration only after the new profile is live and validated.
  if [[ "$old_present" -eq 1 ]]; then
    # Keep old registrations intact; revocation is deliberately left manual to avoid accidental account loss.
    log "Новый профиль активен. Старый сохранён в резервной копии; удаление старой регистрации не выполнялось."
  fi
  rm -rf "$tmp"
  log "WARP зарегистрирован и проверен. Пользователям WARP пока не назначен автоматически."
}

rollback_warp_profile() {
  local had_old="$1" latest_backup=""
  if [[ "$had_old" -eq 1 ]]; then
    latest_backup="$(find "$ETC" -maxdepth 1 -type f -name 'warp-profile.json.backup.*' -printf '%T@ %p\n' | sort -nr | head -n1 | cut -d' ' -f2-)"
    [[ -n "$latest_backup" && -f "$latest_backup" ]] || die "Не найден backup WARP для отката."
    cp "$latest_backup" "$PROFILE"
    build_xray_config "$PROFILE" "$XRAY_CONFIG" "$SOCKS_PORT" || die "Не удалось восстановить Xray config."
    systemctl restart "$XRAY_UNIT" || true
  else
    rm -f "$PROFILE" "$XRAY_CONFIG"
    systemctl disable --now "$XRAY_UNIT" >/dev/null 2>&1 || true
  fi
}

build_hysteria_config() {
  local output="$1" warp_users=() line username password warp first=1
  {
    cat <<EOF
listen: :${HY2_PORT}
acme:
  domains:
    - "${DOMAIN}"
  email: "${EMAIL}"
auth:
  type: userpass
  userpass:
EOF
    while IFS=$'\t' read -r username password warp; do
      [[ -n "$username" ]] || continue
      printf '    %s: "%s"\n' "$username" "$password"
      [[ "$warp" == "1" ]] && warp_users+=("$username")
    done < "$USERS"
    cat <<'EOF'
outbounds:
  - name: warp
    type: socks5
    socks5:
      addr: 127.0.0.1:10808
acl:
  rules:
EOF
    if ((${#warp_users[@]})); then
      printf '    - outbound: warp\n      match: auth.id in ['
      for username in "${warp_users[@]}"; do
        (( first )) || printf ', '
        printf '"%s"' "$username"
        first=0
      done
      printf ']\n'
    fi
    printf '    - outbound: direct\n'
  } > "$output"
  chmod 600 "$output"
}

restart_hysteria_with_rollback() {
  local tmp backup
  tmp="$(mktemp "$ETC/hysteria.yaml.tmp.XXXXXX")"
  backup="$ETC/hysteria.yaml.backup"
  build_hysteria_config "$tmp" || { rm -f "$tmp"; return 1; }
  [[ -f "$HY2_CONFIG" ]] && cp -a "$HY2_CONFIG" "$backup"
  mv "$tmp" "$HY2_CONFIG"
  systemctl restart "$HY2_UNIT" || true
  sleep 2
  if systemctl is-active --quiet "$HY2_UNIT"; then
    rm -f "$backup"
    return 0
  fi
  err "Hysteria не поднялась с новой конфигурацией. Откатываю изменения."
  if [[ -f "$backup" ]]; then
    cp "$backup" "$HY2_CONFIG"
    systemctl restart "$HY2_UNIT" || true
  fi
  rm -f "$backup"
  return 1
}

create_units() {
  cat > "/etc/systemd/system/${XRAY_UNIT}" <<EOF
[Unit]
Description=Private Xray WireGuard egress for Hysteria WARP users
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
ExecStart=${BIN}/xray run -c ${XRAY_CONFIG}
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
  cat > "/etc/systemd/system/${HY2_UNIT}" <<EOF
[Unit]
Description=Hysteria 2 server with per-user WARP routing
After=network-online.target ${XRAY_UNIT}
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=${ETC}
ExecStart=${BIN}/hysteria server -c ${HY2_CONFIG}
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
}

setup_firewall_if_ufw_active() {
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    ufw allow 443/udp >/dev/null
    ufw allow 80/tcp >/dev/null
    log "В UFW разрешены UDP/443 и TCP/80. Другие правила не менялись."
  else
    warn "UFW не активен или не установлен. Проверь firewall у VPS-провайдера: UDP/443 и TCP/80 должны быть доступны."
  fi
}

install_all() {
  need_root
  check_platform
  if installed; then
    log "HY2 + WARP уже установлены. Открываю меню."
    menu
    return
  fi
  if systemctl list-unit-files --type=service 2>/dev/null | grep -q '^hysteria-server\.service'; then
    die "Найден существующий hysteria-server.service. Для безопасности скрипт не будет его трогать."
  fi
  if [[ -e /etc/hysteria/config.yaml || -e /etc/systemd/system/hysteria-server.service ]]; then
    die "Найдена существующая установка Hysteria в /etc/hysteria. Скрипт не будет её изменять."
  fi
  mkdir -p "$BASE" "$BIN" "$ETC" "$STATE"
  chmod 700 "$ETC" "$STATE"
  install_packages
  check_ports_before_install
  prompt_install_details
  printf '%s\n' "$DOMAIN" > "$ETC/domain"
  printf '%s\n' "$EMAIL" > "$ETC/email"
  chmod 600 "$ETC/domain" "$ETC/email"
  create_initial_user
  install_binaries
  build_hysteria_config "$HY2_CONFIG"
  create_units
  setup_firewall_if_ufw_active
  systemctl enable --now "$HY2_UNIT" || { journalctl -u "$HY2_UNIT" -n 40 --no-pager || true; die "Не удалось запустить Hysteria 2."; }
  sleep 2
  systemctl is-active --quiet "$HY2_UNIT" || {
    journalctl -u "$HY2_UNIT" -n 40 --no-pager || true
    die "Hysteria не запустилась. Посмотри журнал выше."
  }
  install -m 0750 "${BASH_SOURCE[0]}" /usr/local/sbin/hy2-warp
  cat > "$ETC/installed" <<EOF
installed_at=$(date -Is)
domain=${DOMAIN}
EOF
  chmod 600 "$ETC/installed"
  log "Базовая установка завершена. WARP пока не зарегистрирован."
  warn "Проверь DNS A/AAAA домена и firewall у провайдера. Сертификат ACME появится после успешной проверки домена на TCP/80."
  menu
}

load_settings() {
  [[ -f "$ETC/domain" && -f "$ETC/email" ]] || die "Не найден файл установки. Выполни: hy2-warp install"
  DOMAIN="$(cat "$ETC/domain")"
  EMAIL="$(cat "$ETC/email")"
}

user_exists() { awk -F '\t' -v u="$1" '$1==u {found=1} END{exit !found}' "$USERS"; }

list_users() {
  local u p w
  printf '\n%-22s %s\n' 'ПОЛЬЗОВАТЕЛЬ' 'WARP'
  printf '%-22s %s\n' '----------------------' '------'
  while IFS=$'\t' read -r u p w; do
    [[ -n "$u" ]] || continue
    printf '%-22s %s\n' "$u" "$([[ "$w" == 1 ]] && echo ВКЛЮЧЁН || echo выключен)"
  done < "$USERS"
}

add_user() {
  local u p
  read -r -p "Имя нового пользователя: " u
  validate_user "$u" || { warn "Неверное имя пользователя."; return 1; }
  user_exists "$u" && { warn "Такой пользователь уже существует."; return 1; }
  p="$(openssl rand -hex 18)"
  printf '%s\t%s\t0\n' "$u" "$p" >> "$USERS"
  if restart_hysteria_with_rollback; then
    printf '\nПользователь: %s\nПароль: %s\n' "$u" "$p"
  else
    local rollback_tmp
    rollback_tmp="$(mktemp "$STATE/users.XXXXXX")"
    awk -F '\t' -v u="$u" '$1!=u {print $0}' "$USERS" > "$rollback_tmp"
    chmod 600 "$rollback_tmp"
    mv "$rollback_tmp" "$USERS"
    return 1
  fi
}

delete_user() {
  local u count tmp ans
  list_users
  read -r -p "Кого удалить: " u
  user_exists "$u" || { warn "Пользователь не найден."; return 1; }
  count="$(wc -l < "$USERS")"
  (( count > 1 )) || { warn "Нельзя удалить последнего пользователя. Сначала создай другого."; return 1; }
  read -r -p "Точно удалить ${u}? [y/N]: " ans
  [[ "${ans,,}" == "y" ]] || return 0
  tmp="$(mktemp "$STATE/users.XXXXXX")"
  awk -F '\t' -v u="$u" '$1!=u {print $0}' "$USERS" > "$tmp"
  chmod 600 "$tmp"
  cp "$USERS" "$USERS.backup"
  mv "$tmp" "$USERS"
  if restart_hysteria_with_rollback; then
    rm -f "$USERS.backup"
    log "Пользователь ${u} удалён."
  else
    cp "$USERS.backup" "$USERS"
    rm -f "$USERS.backup"
    return 1
  fi
}

set_user_warp() {
  local u flag tmp
  list_users
  read -r -p "Для какого пользователя изменить WARP: " u
  user_exists "$u" || { warn "Пользователь не найден."; return 1; }
  if [[ "$1" == "on" ]]; then
    [[ -s "$PROFILE" ]] || { warn "Сначала зарегистрируй WARP (пункт 7)."; return 1; }
    systemctl is-active --quiet "$XRAY_UNIT" || { warn "Служба WARP/Xray не запущена."; return 1; }
    probe_warp_proxy "$SOCKS_PORT" || { warn "Проверка WARP не прошла. Пользователь не будет переведён на прямой маршрут; сначала восстанови WARP."; return 1; }
    flag=1
  else
    flag=0
  fi
  tmp="$(mktemp "$STATE/users.XXXXXX")"
  awk -F '\t' -v OFS='\t' -v u="$u" -v f="$flag" '$1==u {$3=f} {print}' "$USERS" > "$tmp"
  chmod 600 "$tmp"
  cp "$USERS" "$USERS.backup"
  mv "$tmp" "$USERS"
  if restart_hysteria_with_rollback; then
    rm -f "$USERS.backup"
    log "WARP для ${u}: $([[ "$flag" == 1 ]] && echo ВКЛЮЧЁН || echo ВЫКЛЮЧЕН)."
  else
    cp "$USERS.backup" "$USERS"
    rm -f "$USERS.backup"
    return 1
  fi
}

show_link() {
  local u p link
  list_users
  read -r -p "Для какого пользователя показать ссылку: " u
  p="$(awk -F '\t' -v u="$u" '$1==u {print $2}' "$USERS")"
  [[ -n "$p" ]] || { warn "Пользователь не найден."; return 1; }
  link="hysteria2://${u}:${p}@${DOMAIN}:443/?sni=${DOMAIN}#${u}"
  printf '\n%s\n' "$link"
  if command -v qrencode >/dev/null 2>&1; then qrencode -t ansiutf8 "$link"; fi
}

warp_registration_check() {
  if [[ ! -s "$PROFILE" ]]; then
    warn "Профиль WARP не найден. Сначала нужна первичная регистрация."
    return 1
  fi
  jq -e '.private_key and .peer_public_key and .endpoint and (.reserved|length==3) and (.addresses|length>=1)' "$PROFILE" >/dev/null || {
    warn "Профиль WARP повреждён или неполный."
    return 1
  }
  printf '\nWARP-профиль найден.\n'
  printf 'Endpoint: %s\n' "$(jq -r '.endpoint' "$PROFILE")"
  printf 'Адреса: %s\n' "$(jq -r '.addresses | join(", ")' "$PROFILE")"
  printf 'Reserved: %s\n' "$(jq -r '.reserved | tostring' "$PROFILE")"
  printf 'Device ID: %s\n' "$(jq -r '.device_id' "$PROFILE")"
}

warp_live_check() {
  systemctl is-active --quiet "$XRAY_UNIT" || { warn "Служба WARP/Xray не активна."; return 1; }
  log "Проверка внешнего IP через WARP"
  probe_warp_proxy "$SOCKS_PORT" || { warn "WARP-туннель не прошёл контроль Cloudflare (warp=on/plus)."; return 1; }
  log "Проверка WARP пройдена."
}

restart_warp() {
  [[ -s "$PROFILE" ]] || { warn "WARP ещё не зарегистрирован."; return 1; }
  build_xray_config "$PROFILE" "$XRAY_CONFIG" "$SOCKS_PORT" || return 1
  systemctl restart "$XRAY_UNIT"
  sleep 2
  systemctl is-active --quiet "$XRAY_UNIT" && warp_live_check
}

show_status() {
  printf '\n--- Hysteria 2 ---\n'
  systemctl --no-pager --full status "$HY2_UNIT" 2>/dev/null | sed -n '1,8p' || true
  printf '\n--- WARP / Xray ---\n'
  systemctl --no-pager --full status "$XRAY_UNIT" 2>/dev/null | sed -n '1,8p' || true
  printf '\n--- Пользователи ---\n'
  list_users
  printf '\n--- Профиль WARP ---\n'
  [[ -s "$PROFILE" ]] && echo 'Есть' || echo 'Не зарегистрирован'
}

show_logs() {
  local unit="$1"
  journalctl -u "$unit" -n 60 --no-pager
}

menu() {
  need_root
  load_settings
  while true; do
    cat <<'EOF'

========== HYSTERIA 2 + WARP ==========

 1. Создать пользователя
 2. Удалить пользователя
 3. Список пользователей
 4. Включить WARP пользователю
 5. Выключить WARP пользователю
 6. Показать ссылку и QR-код

 7. Первичная регистрация WARP
 8. Повторная регистрация WARP
 9. Проверить регистрацию WARP
10. Проверить соединение WARP
11. Перезапустить WARP

12. Статус служб
13. Перезапустить Hysteria 2
14. Логи Hysteria 2
15. Логи WARP/Xray

 0. Выход
EOF
    read -r -p "Выбери пункт: " choice
    case "$choice" in
      1) add_user || true ;;
      2) delete_user || true ;;
      3) list_users ;;
      4) set_user_warp on || true ;;
      5) set_user_warp off || true ;;
      6) show_link || true ;;
      7) register_warp first || true ;;
      8) register_warp again || true ;;
      9) warp_registration_check || true ;;
      10) warp_live_check || true ;;
      11) restart_warp || true ;;
      12) show_status ;;
      13) systemctl restart "$HY2_UNIT" && systemctl --no-pager --full status "$HY2_UNIT" | sed -n '1,8p' || warn "Не удалось перезапустить Hysteria 2." ;;
      14) show_logs "$HY2_UNIT" ;;
      15) show_logs "$XRAY_UNIT" ;;
      0) exit 0 ;;
      *) warn "Нет такого пункта." ;;
    esac
    read -r -p $'\nEnter — вернуться в меню...' _ || true
  done
}

ensure_interactive_terminal() {
  # When install.sh is started with: curl ... | sudo bash,
  # stdin is the curl pipe, not the user's terminal. Prompts must read from /dev/tty.
  if [[ ! -t 0 ]]; then
    [[ -r /dev/tty ]] || die "Нужен интерактивный SSH-терминал: /dev/tty недоступен."
    exec </dev/tty
  fi
}

main() {
  ensure_interactive_terminal
  need_root
  case "${1:-}" in
    install) install_all ;;
    menu|"")
      if installed; then menu; else install_all; fi
      ;;
    status) load_settings; show_status ;;
    *) echo "Использование: $0 [install|menu|status]"; exit 2 ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi <<<"$trace"; then
    printf '%s\n' "$trace" > "$STATE/warp-probe-${port}.trace"
    warp_line="$(grep -E '^warp=' <<<"$trace" | tail -n1 || true)"
    warn "Cloudflare ответил, но не подтвердил WARP: ${warp_line:-строка warp отсутствует}."
    return 1
  fi
  printf '%s\n' "$trace" | grep -E '^(ip|loc|warp|gateway)=' || true
}

wait_for_warp_proxy() {
  local port="$1" attempt
  for attempt in 1 2 3; do
    if wait_for_port "$port"; then
      if probe_warp_proxy "$port"; then return 0; fi
    else
      warn "SOCKS-порт ${port} не открылся (попытка ${attempt}/3)."
    fi
    if (( attempt < 3 )); then sleep 3; fi
  done
  return 1
}

test_profile_on_temp_port() {
  local profile_path="$1" port="10987" cfg="$STATE/test-xray.json" logf="$STATE/test-xray.log" pid=""
  build_xray_config "$profile_path" "$cfg" "$port" || return 1
  "$BIN/xray" run -test -c "$cfg" >/dev/null 2>&1 || return 1
  "$BIN/xray" run -c "$cfg" >"$logf" 2>&1 &
  pid=$!
  local ok=0
  if wait_for_warp_proxy "$port"; then ok=1; fi
  kill "$pid" >/dev/null 2>&1 || true
  wait "$pid" >/dev/null 2>&1 || true
  rm -f "$cfg"
  [[ "$ok" -eq 1 ]]
}

make_warp_profile() {
  # args: destination path; registration response is read from stdin
  local destination="$1" response_file="$STATE/warp-response.json"
  cat > "$response_file" || return 1
  jq -e '.id and .token and .config.client_id and (.config.peers | length > 0) and .config.interface.addresses.v4' "$response_file" >/dev/null || {
    err "Cloudflare вернул неожиданный ответ регистрации. Существующий профиль не трогаем."
    return 1
  }
  python3 - "$response_file" "$destination" <<'PY'
import base64, json, sys
src, dst = sys.argv[1:]
with open(src, encoding="utf-8") as f:
    r=json.load(f)
cfg=r["config"]
client_id=cfg.get("client_id", "")
try:
    reserved=list(base64.b64decode(client_id, validate=True))
except Exception as e:
    raise SystemExit(f"Не удалось декодировать Cloudflare client_id: {e}")
if len(reserved) != 3:
    raise SystemExit(f"Cloudflare client_id декодировался в {len(reserved)} байт вместо 3.")
addresses=cfg["interface"]["addresses"]
addrs=[]
for key, suffix in (("v4","/32"),("v6","/128")):
    value=addresses.get(key)
    if value:
        value=str(value)
        if "/" not in value: value += suffix
        addrs.append(value)
if not addrs:
    raise SystemExit("Cloudflare не вернул адреса WARP.")
peers=cfg["peers"]
peer=peers[0]
endpoint=peer.get("endpoint", {})
if isinstance(endpoint, str):
    ep=endpoint
else:
    ep=endpoint.get("host")
    if not ep:
        v4=endpoint.get("v4")
        v6=endpoint.get("v6")
        if v4: ep=f"{v4}:2408"
        elif v6: ep=f"[{v6}]:2408"
if not ep:
    ep="engage.cloudflareclient.com:2408"
profile={
    "device_id": r["id"],
    "token": r["token"],
    "private_key": r.get("private_key"),
    "peer_public_key": peer.get("public_key"),
    "endpoint": ep,
    "addresses": addrs,
    "reserved": reserved,
}
if not profile["private_key"] or len(profile["private_key"]) < 40:
    raise SystemExit("В ответе регистрации нет корректного private_key.")
if not profile["peer_public_key"]:
    raise SystemExit("В ответе регистрации нет peer public key.")
with open(dst,"w",encoding="utf-8") as f:
    json.dump(profile,f,indent=2)
    f.write("\n")
PY
  local py_status=$?
  [[ "$py_status" -eq 0 ]] || return 1
  chmod 600 "$destination"
}

register_warp() {
  local mode="${1:-first}" old_present=0 tmp resp private public tos payload code
  [[ -s "$PROFILE" ]] && old_present=1
  if [[ "$mode" == "first" && "$old_present" -eq 1 ]]; then
    warn "WARP-профиль уже существует. Для замены используй пункт повторной регистрации."
    return 1
  fi
  tmp="$(mktemp -d "$STATE/warp-register.XXXXXX")"
  resp="$tmp/response.json"
  private="$(wg genkey)" || { rm -rf "$tmp"; return 1; }
  public="$(printf '%s' "$private" | wg pubkey)" || { rm -rf "$tmp"; return 1; }
  tos="$(date -u +'%Y-%m-%dT%H:%M:%S.000Z')"
  payload="$(jq -n --arg key "$public" --arg tos "$tos" '{key:$key,tos:$tos}')"

  log "Регистрация нового WARP-устройства в Cloudflare"
  warn "Cloudflare использует недокументированный клиентский API. Если он не ответит, текущий профиль останется нетронутым."
  code="$(curl -4 -sS --connect-timeout 10 --max-time 35 --tlsv1.3 \
    -H 'CF-Client-Version: a-7.21-0721' \
    -H 'Content-Type: application/json' \
    -H 'User-Agent: okhttp/3.12.1' \
    -o "$resp" -w '%{http_code}' \
    --data "$payload" 'https://api.cloudflareclient.com/v0a2158/reg' 2>"$tmp/curl.err" || true)"
  if [[ "$code" != 2* ]]; then
    err "Cloudflare API не завершил регистрацию (HTTP ${code:-нет ответа})."
    [[ -s "$tmp/curl.err" ]] && sed -n '1,3p' "$tmp/curl.err" >&2
    rm -rf "$tmp"
    return 1
  fi
  jq --arg pk "$private" '. + {private_key:$pk}' "$resp" > "$tmp/response-with-key.json" || { rm -rf "$tmp"; return 1; }
  if ! make_warp_profile "$tmp/profile.json" < "$tmp/response-with-key.json"; then
    rm -rf "$tmp"
    return 1
  fi

  log "Проверка нового профиля WARP до замены рабочего"
  if ! test_profile_on_temp_port "$tmp/profile.json"; then
    err "Новая регистрация получена, но проверка WARP не прошла."
    warn "Рабочий профиль не заменён. Диагностика: $STATE/test-xray.log"
    rm -rf "$tmp"
    return 1
  fi

  if [[ "$old_present" -eq 1 ]]; then
    cp -a "$PROFILE" "${PROFILE}.backup.$(date +%Y%m%d-%H%M%S)"
  fi
  cp "$tmp/profile.json" "$PROFILE"
  build_xray_config "$PROFILE" "$XRAY_CONFIG" "$SOCKS_PORT" || {
    err "Новый Xray config не собрался; выполняю откат."
    rollback_warp_profile "$old_present"
    rm -rf "$tmp"
    return 1
  }
  systemctl restart "$XRAY_UNIT" || true
  sleep 2
  if ! systemctl is-active --quiet "$XRAY_UNIT" || ! probe_warp_proxy "$SOCKS_PORT" >/dev/null; then
    err "Новая регистрация не прошла проверку через рабочую службу; выполняю откат."
    rollback_warp_profile "$old_present"
    rm -rf "$tmp"
    return 1
  fi

  # Revoke the old registration only after the new profile is live and validated.
  if [[ "$old_present" -eq 1 ]]; then
    # Keep old registrations intact; revocation is deliberately left manual to avoid accidental account loss.
    log "Новый профиль активен. Старый сохранён в резервной копии; удаление старой регистрации не выполнялось."
  fi
  rm -rf "$tmp"
  log "WARP зарегистрирован и проверен. Пользователям WARP пока не назначен автоматически."
}

rollback_warp_profile() {
  local had_old="$1" latest_backup=""
  if [[ "$had_old" -eq 1 ]]; then
    latest_backup="$(find "$ETC" -maxdepth 1 -type f -name 'warp-profile.json.backup.*' -printf '%T@ %p\n' | sort -nr | head -n1 | cut -d' ' -f2-)"
    [[ -n "$latest_backup" && -f "$latest_backup" ]] || die "Не найден backup WARP для отката."
    cp "$latest_backup" "$PROFILE"
    build_xray_config "$PROFILE" "$XRAY_CONFIG" "$SOCKS_PORT" || die "Не удалось восстановить Xray config."
    systemctl restart "$XRAY_UNIT" || true
  else
    rm -f "$PROFILE" "$XRAY_CONFIG"
    systemctl disable --now "$XRAY_UNIT" >/dev/null 2>&1 || true
  fi
}

build_hysteria_config() {
  local output="$1" warp_users=() line username password warp first=1
  {
    cat <<EOF
listen: :${HY2_PORT}
acme:
  domains:
    - "${DOMAIN}"
  email: "${EMAIL}"
auth:
  type: userpass
  userpass:
EOF
    while IFS=$'\t' read -r username password warp; do
      [[ -n "$username" ]] || continue
      printf '    %s: "%s"\n' "$username" "$password"
      [[ "$warp" == "1" ]] && warp_users+=("$username")
    done < "$USERS"
    cat <<'EOF'
outbounds:
  - name: warp
    type: socks5
    socks5:
      addr: 127.0.0.1:10808
acl:
  rules:
EOF
    if ((${#warp_users[@]})); then
      printf '    - outbound: warp\n      match: auth.id in ['
      for username in "${warp_users[@]}"; do
        (( first )) || printf ', '
        printf '"%s"' "$username"
        first=0
      done
      printf ']\n'
    fi
    printf '    - outbound: direct\n'
  } > "$output"
  chmod 600 "$output"
}

restart_hysteria_with_rollback() {
  local tmp backup
  tmp="$(mktemp "$ETC/hysteria.yaml.tmp.XXXXXX")"
  backup="$ETC/hysteria.yaml.backup"
  build_hysteria_config "$tmp" || { rm -f "$tmp"; return 1; }
  [[ -f "$HY2_CONFIG" ]] && cp -a "$HY2_CONFIG" "$backup"
  mv "$tmp" "$HY2_CONFIG"
  systemctl restart "$HY2_UNIT" || true
  sleep 2
  if systemctl is-active --quiet "$HY2_UNIT"; then
    rm -f "$backup"
    return 0
  fi
  err "Hysteria не поднялась с новой конфигурацией. Откатываю изменения."
  if [[ -f "$backup" ]]; then
    cp "$backup" "$HY2_CONFIG"
    systemctl restart "$HY2_UNIT" || true
  fi
  rm -f "$backup"
  return 1
}

create_units() {
  cat > "/etc/systemd/system/${XRAY_UNIT}" <<EOF
[Unit]
Description=Private Xray WireGuard egress for Hysteria WARP users
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
ExecStart=${BIN}/xray run -c ${XRAY_CONFIG}
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
  cat > "/etc/systemd/system/${HY2_UNIT}" <<EOF
[Unit]
Description=Hysteria 2 server with per-user WARP routing
After=network-online.target ${XRAY_UNIT}
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=${ETC}
ExecStart=${BIN}/hysteria server -c ${HY2_CONFIG}
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
}

setup_firewall_if_ufw_active() {
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    ufw allow 443/udp >/dev/null
    ufw allow 80/tcp >/dev/null
    log "В UFW разрешены UDP/443 и TCP/80. Другие правила не менялись."
  else
    warn "UFW не активен или не установлен. Проверь firewall у VPS-провайдера: UDP/443 и TCP/80 должны быть доступны."
  fi
}

install_all() {
  need_root
  check_platform
  if installed; then
    log "HY2 + WARP уже установлены. Открываю меню."
    menu
    return
  fi
  if systemctl list-unit-files --type=service 2>/dev/null | grep -q '^hysteria-server\.service'; then
    die "Найден существующий hysteria-server.service. Для безопасности скрипт не будет его трогать."
  fi
  if [[ -e /etc/hysteria/config.yaml || -e /etc/systemd/system/hysteria-server.service ]]; then
    die "Найдена существующая установка Hysteria в /etc/hysteria. Скрипт не будет её изменять."
  fi
  mkdir -p "$BASE" "$BIN" "$ETC" "$STATE"
  chmod 700 "$ETC" "$STATE"
  install_packages
  check_ports_before_install
  prompt_install_details
  printf '%s\n' "$DOMAIN" > "$ETC/domain"
  printf '%s\n' "$EMAIL" > "$ETC/email"
  chmod 600 "$ETC/domain" "$ETC/email"
  create_initial_user
  install_binaries
  build_hysteria_config "$HY2_CONFIG"
  create_units
  setup_firewall_if_ufw_active
  systemctl enable --now "$HY2_UNIT" || { journalctl -u "$HY2_UNIT" -n 40 --no-pager || true; die "Не удалось запустить Hysteria 2."; }
  sleep 2
  systemctl is-active --quiet "$HY2_UNIT" || {
    journalctl -u "$HY2_UNIT" -n 40 --no-pager || true
    die "Hysteria не запустилась. Посмотри журнал выше."
  }
  install -m 0750 "${BASH_SOURCE[0]}" /usr/local/sbin/hy2-warp
  cat > "$ETC/installed" <<EOF
installed_at=$(date -Is)
domain=${DOMAIN}
EOF
  chmod 600 "$ETC/installed"
  log "Базовая установка завершена. WARP пока не зарегистрирован."
  warn "Проверь DNS A/AAAA домена и firewall у провайдера. Сертификат ACME появится после успешной проверки домена на TCP/80."
  menu
}

load_settings() {
  [[ -f "$ETC/domain" && -f "$ETC/email" ]] || die "Не найден файл установки. Выполни: hy2-warp install"
  DOMAIN="$(cat "$ETC/domain")"
  EMAIL="$(cat "$ETC/email")"
}

user_exists() { awk -F '\t' -v u="$1" '$1==u {found=1} END{exit !found}' "$USERS"; }

list_users() {
  local u p w
  printf '\n%-22s %s\n' 'ПОЛЬЗОВАТЕЛЬ' 'WARP'
  printf '%-22s %s\n' '----------------------' '------'
  while IFS=$'\t' read -r u p w; do
    [[ -n "$u" ]] || continue
    printf '%-22s %s\n' "$u" "$([[ "$w" == 1 ]] && echo ВКЛЮЧЁН || echo выключен)"
  done < "$USERS"
}

add_user() {
  local u p
  read -r -p "Имя нового пользователя: " u
  validate_user "$u" || { warn "Неверное имя пользователя."; return 1; }
  user_exists "$u" && { warn "Такой пользователь уже существует."; return 1; }
  p="$(openssl rand -hex 18)"
  printf '%s\t%s\t0\n' "$u" "$p" >> "$USERS"
  if restart_hysteria_with_rollback; then
    printf '\nПользователь: %s\nПароль: %s\n' "$u" "$p"
  else
    local rollback_tmp
    rollback_tmp="$(mktemp "$STATE/users.XXXXXX")"
    awk -F '\t' -v u="$u" '$1!=u {print $0}' "$USERS" > "$rollback_tmp"
    chmod 600 "$rollback_tmp"
    mv "$rollback_tmp" "$USERS"
    return 1
  fi
}

delete_user() {
  local u count tmp ans
  list_users
  read -r -p "Кого удалить: " u
  user_exists "$u" || { warn "Пользователь не найден."; return 1; }
  count="$(wc -l < "$USERS")"
  (( count > 1 )) || { warn "Нельзя удалить последнего пользователя. Сначала создай другого."; return 1; }
  read -r -p "Точно удалить ${u}? [y/N]: " ans
  [[ "${ans,,}" == "y" ]] || return 0
  tmp="$(mktemp "$STATE/users.XXXXXX")"
  awk -F '\t' -v u="$u" '$1!=u {print $0}' "$USERS" > "$tmp"
  chmod 600 "$tmp"
  cp "$USERS" "$USERS.backup"
  mv "$tmp" "$USERS"
  if restart_hysteria_with_rollback; then
    rm -f "$USERS.backup"
    log "Пользователь ${u} удалён."
  else
    cp "$USERS.backup" "$USERS"
    rm -f "$USERS.backup"
    return 1
  fi
}

set_user_warp() {
  local u flag tmp
  list_users
  read -r -p "Для какого пользователя изменить WARP: " u
  user_exists "$u" || { warn "Пользователь не найден."; return 1; }
  if [[ "$1" == "on" ]]; then
    [[ -s "$PROFILE" ]] || { warn "Сначала зарегистрируй WARP (пункт 7)."; return 1; }
    systemctl is-active --quiet "$XRAY_UNIT" || { warn "Служба WARP/Xray не запущена."; return 1; }
    probe_warp_proxy "$SOCKS_PORT" || { warn "Проверка WARP не прошла. Пользователь не будет переведён на прямой маршрут; сначала восстанови WARP."; return 1; }
    flag=1
  else
    flag=0
  fi
  tmp="$(mktemp "$STATE/users.XXXXXX")"
  awk -F '\t' -v OFS='\t' -v u="$u" -v f="$flag" '$1==u {$3=f} {print}' "$USERS" > "$tmp"
  chmod 600 "$tmp"
  cp "$USERS" "$USERS.backup"
  mv "$tmp" "$USERS"
  if restart_hysteria_with_rollback; then
    rm -f "$USERS.backup"
    log "WARP для ${u}: $([[ "$flag" == 1 ]] && echo ВКЛЮЧЁН || echo ВЫКЛЮЧЕН)."
  else
    cp "$USERS.backup" "$USERS"
    rm -f "$USERS.backup"
    return 1
  fi
}

show_link() {
  local u p link
  list_users
  read -r -p "Для какого пользователя показать ссылку: " u
  p="$(awk -F '\t' -v u="$u" '$1==u {print $2}' "$USERS")"
  [[ -n "$p" ]] || { warn "Пользователь не найден."; return 1; }
  link="hysteria2://${u}:${p}@${DOMAIN}:443/?sni=${DOMAIN}#${u}"
  printf '\n%s\n' "$link"
  if command -v qrencode >/dev/null 2>&1; then qrencode -t ansiutf8 "$link"; fi
}

warp_registration_check() {
  if [[ ! -s "$PROFILE" ]]; then
    warn "Профиль WARP не найден. Сначала нужна первичная регистрация."
    return 1
  fi
  jq -e '.private_key and .peer_public_key and .endpoint and (.reserved|length==3) and (.addresses|length>=1)' "$PROFILE" >/dev/null || {
    warn "Профиль WARP повреждён или неполный."
    return 1
  }
  printf '\nWARP-профиль найден.\n'
  printf 'Endpoint: %s\n' "$(jq -r '.endpoint' "$PROFILE")"
  printf 'Адреса: %s\n' "$(jq -r '.addresses | join(", ")' "$PROFILE")"
  printf 'Reserved: %s\n' "$(jq -r '.reserved | tostring' "$PROFILE")"
  printf 'Device ID: %s\n' "$(jq -r '.device_id' "$PROFILE")"
}

warp_live_check() {
  systemctl is-active --quiet "$XRAY_UNIT" || { warn "Служба WARP/Xray не активна."; return 1; }
  log "Проверка внешнего IP через WARP"
  probe_warp_proxy "$SOCKS_PORT" || { warn "WARP-туннель не прошёл контроль Cloudflare (warp=on/plus)."; return 1; }
  log "Проверка WARP пройдена."
}

restart_warp() {
  [[ -s "$PROFILE" ]] || { warn "WARP ещё не зарегистрирован."; return 1; }
  build_xray_config "$PROFILE" "$XRAY_CONFIG" "$SOCKS_PORT" || return 1
  systemctl restart "$XRAY_UNIT"
  sleep 2
  systemctl is-active --quiet "$XRAY_UNIT" && warp_live_check
}

show_status() {
  printf '\n--- Hysteria 2 ---\n'
  systemctl --no-pager --full status "$HY2_UNIT" 2>/dev/null | sed -n '1,8p' || true
  printf '\n--- WARP / Xray ---\n'
  systemctl --no-pager --full status "$XRAY_UNIT" 2>/dev/null | sed -n '1,8p' || true
  printf '\n--- Пользователи ---\n'
  list_users
  printf '\n--- Профиль WARP ---\n'
  [[ -s "$PROFILE" ]] && echo 'Есть' || echo 'Не зарегистрирован'
}

show_logs() {
  local unit="$1"
  journalctl -u "$unit" -n 60 --no-pager
}

menu() {
  need_root
  load_settings
  while true; do
    cat <<'EOF'

========== HYSTERIA 2 + WARP ==========

 1. Создать пользователя
 2. Удалить пользователя
 3. Список пользователей
 4. Включить WARP пользователю
 5. Выключить WARP пользователю
 6. Показать ссылку и QR-код

 7. Первичная регистрация WARP
 8. Повторная регистрация WARP
 9. Проверить регистрацию WARP
10. Проверить соединение WARP
11. Перезапустить WARP

12. Статус служб
13. Перезапустить Hysteria 2
14. Логи Hysteria 2
15. Логи WARP/Xray

 0. Выход
EOF
    read -r -p "Выбери пункт: " choice
    case "$choice" in
      1) add_user || true ;;
      2) delete_user || true ;;
      3) list_users ;;
      4) set_user_warp on || true ;;
      5) set_user_warp off || true ;;
      6) show_link || true ;;
      7) register_warp first || true ;;
      8) register_warp again || true ;;
      9) warp_registration_check || true ;;
      10) warp_live_check || true ;;
      11) restart_warp || true ;;
      12) show_status ;;
      13) systemctl restart "$HY2_UNIT" && systemctl --no-pager --full status "$HY2_UNIT" | sed -n '1,8p' || warn "Не удалось перезапустить Hysteria 2." ;;
      14) show_logs "$HY2_UNIT" ;;
      15) show_logs "$XRAY_UNIT" ;;
      0) exit 0 ;;
      *) warn "Нет такого пункта." ;;
    esac
    read -r -p $'\nEnter — вернуться в меню...' _ || true
  done
}

ensure_interactive_terminal() {
  # When install.sh is started with: curl ... | sudo bash,
  # stdin is the curl pipe, not the user's terminal. Prompts must read from /dev/tty.
  if [[ ! -t 0 ]]; then
    [[ -r /dev/tty ]] || die "Нужен интерактивный SSH-терминал: /dev/tty недоступен."
    exec </dev/tty
  fi
}

main() {
  ensure_interactive_terminal
  need_root
  case "${1:-}" in
    install) install_all ;;
    menu|"")
      if installed; then menu; else install_all; fi
      ;;
    status) load_settings; show_status ;;
    *) echo "Использование: $0 [install|menu|status]"; exit 2 ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi