#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "Запусти от root через sudo." >&2
  exit 1
fi

API="https://api.github.com/repos/GM-WEB-140200/HYSTERIA2-WARP/contents"
MANAGER_BLOB="26a4bca25622ab1435998e54cf821f09a8205cbe"
R2_BASE="${HY2_WARP_R2_PUBLIC_BASE_URL:-}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

verify_manager() {
  local file="$1" size actual
  [[ -s "$file" ]] || return 1
  size="$(wc -c < "$file" | tr -d '[:space:]')"
  actual="$({ printf 'blob %s\\0' "$size"; cat "$file"; } | sha1sum | awk '{print $1}')"
  [[ "$actual" == "$MANAGER_BLOB" ]]
}

echo "[+] Получаю менеджер из GitHub API"
if ! curl -4 -fsSL --retry 2 --retry-all-errors --retry-delay 2 --connect-timeout 12 --max-time 90 \
    -H 'Accept: application/vnd.github.raw' \
    "$API/hy2-warp-manager.sh?ref=main" \
    -o "$TMP/hy2-warp-manager.sh" || ! verify_manager "$TMP/hy2-warp-manager.sh"; then
  echo "[!] GitHub недоступен или версия не совпала."
  if [[ -z "$R2_BASE" ]]; then
    echo "[ERROR] Для независимого резерва задай HY2_WARP_R2_PUBLIC_BASE_URL." >&2
    exit 1
  fi
  echo "[+] Переключаюсь на bootstrap-зеркало Cloudflare R2"
  curl -4 -fsSL --retry 3 --retry-all-errors --retry-delay 2 --connect-timeout 10 --max-time 120 \
    "$R2_BASE/current/hy2-warp-manager.sh" \
    -o "$TMP/hy2-warp-manager.sh" || {
      echo "[ERROR] Не удалось получить менеджер из Cloudflare R2." >&2
      exit 1
    }
  verify_manager "$TMP/hy2-warp-manager.sh" || {
    echo "[ERROR] Резервный менеджер не совпал с закреплённым Git blob ID." >&2
    exit 1
  }
fi

bash -n "$TMP/hy2-warp-manager.sh"
echo "[+] Целостность и Bash-синтаксис проверены"
exec bash "$TMP/hy2-warp-manager.sh" install
