#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

if [[ "$EUID" -ne 0 ]]; then
  echo "Запусти от root: curl -fsSL https://raw.githubusercontent.com/GM-WEB-140200/HYSTERIA2-WARP/main/install.sh | sudo bash" >&2
  exit 1
fi

RAW="https://raw.githubusercontent.com/GM-WEB-140200/HYSTERIA2-WARP/main"
EXPECTED_SHA256="2a1adbbc7f0926cd3567578905b846cde857f5531d20307f8e3295649543c74e"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

echo "[+] Загружаю Hysteria 2 + WARP manager"
curl -fsSL --retry 3 --connect-timeout 10 --max-time 180 "$RAW/hy2-warp-manager.sh.gz" -o "$tmp/manager.sh.gz"

printf '%s  %s\n' "$EXPECTED_SHA256" "$tmp/manager.sh.gz" | sha256sum -c - >/dev/null || {
  echo "[ERROR] SHA-256 не совпал; файл не будет запущен." >&2
  exit 1
}

gzip -t "$tmp/manager.sh.gz"
gzip -dc "$tmp/manager.sh.gz" > "$tmp/hy2-warp-manager.sh"
bash -n "$tmp/hy2-warp-manager.sh"

echo "[+] Контрольная сумма и синтаксис проверены"
exec bash "$tmp/hy2-warp-manager.sh" install
