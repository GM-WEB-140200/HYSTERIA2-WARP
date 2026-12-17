#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "Запусти от root через sudo." >&2
  exit 1
fi

API="https://api.github.com/repos/GM-WEB-140200/HYSTERIA2-WARP/contents"
MANAGER_BLOB="92ea2fe3cbaada12560810541ca8b99e6b7d9e91"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "[+] Получаю актуальный менеджер напрямую через GitHub API"
curl -4 -fsSL --retry 5 --retry-all-errors --retry-delay 3 \
  --retry-max-time 600 --connect-timeout 30 --max-time 180 \
  -H 'Accept: application/vnd.github.raw' \
  "$API/hy2-warp-manager.sh?ref=main" \
  -o "$TMP/hy2-warp-manager.sh"

size="$(wc -c < "$TMP/hy2-warp-manager.sh" | tr -d '[:space:]')"
actual="$({ printf 'blob %s\0' "$size"; cat "$TMP/hy2-warp-manager.sh"; } | sha1sum | awk '{print $1}')"

if [[ "$actual" != "$MANAGER_BLOB" ]]; then
  echo "[ERROR] GitHub API вернул не ту версию менеджера; запуск отменён." >&2
  echo "Ожидался Git Blob ID: $MANAGER_BLOB" >&2
  echo "Получен:             $actual" >&2
  exit 1
fi

bash -n "$TMP/hy2-warp-manager.sh"
echo "[+] Целостность и синтаксис проверены"
exec bash "$TMP/hy2-warp-manager.sh" install
