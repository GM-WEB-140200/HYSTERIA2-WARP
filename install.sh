#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "Запусти от root: curl -fsSL https://raw.githubusercontent.com/GM-WEB-140200/HYSTERIA2-WARP/main/install.sh | sudo bash" >&2
  exit 1
fi

RAW="https://raw.githubusercontent.com/GM-WEB-140200/HYSTERIA2-WARP/main"
EXPECTED_SHA256="26ab46a00b7d7231a1689ae8c81463efffa266949426c3e3108ed9bd6f4d4fdb"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

echo "[+] Загружаю Hysteria 2 + WARP manager"
curl -fsSL --retry 3 --connect-timeout 10 --max-time 180 "$RAW/hy2-warp-manager.sh" -o "$tmp/hy2-warp-manager.sh"

printf '%s  %s\n' "$EXPECTED_SHA256" "$tmp/hy2-warp-manager.sh" | sha256sum -c - >/dev/null || {
  echo "[ERROR] SHA-256 не совпал; файл не будет запущен." >&2
  exit 1
}

bash -n "$tmp/hy2-warp-manager.sh"
echo "[+] Контрольная сумма и синтаксис проверены"
exec bash "$tmp/hy2-warp-manager.sh" install
