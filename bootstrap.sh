#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "Запусти от root через sudo." >&2
  exit 1
fi

API="https://api.github.com/repos/GM-WEB-140200/HYSTERIA2-WARP/contents"
MANAGER_BLOB="d6278144d6100012d8a30c5ce3ff15e967a8f5fe"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "[+] Получаю актуальный менеджер напрямую через GitHub API"
curl -fsSL --retry 3 --retry-all-errors --connect-timeout 10 --max-time 180 \
  -H 'Accept: application/vnd.github.raw' \
  "$API/hy2-warp-manager.sh?ref=main" \
  -o "$TMP/hy2-warp-manager.sh"

size="$(wc -c < "$TMP/hy2-warp-manager.sh" | tr -d '[:space:]')"
actual="$({ printf 'blob %s\\0' "$size"; cat "$TMP/hy2-warp-manager.sh"; } | sha1sum | awk '{print $1}')"

if [[ "$actual" != "$MANAGER_BLOB" ]]; then
  echo "[ERROR] GitHub API вернул не ту версию менеджера; запуск отменён." >&2
  echo "Ожидался Git Blob ID: $MANAGER_BLOB" >&2
  echo "Получен:             $actual" >&2
  exit 1
fi

bash -n "$TMP/hy2-warp-manager.sh"
echo "[+] Целостность и синтаксис проверены"
exec bash "$TMP/hy2-warp-manager.sh" install
