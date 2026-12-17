#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "Запусти от root: curl -fsSL https://raw.githubusercontent.com/GM-WEB-140200/HYSTERIA2-WARP/main/install.sh | sudo bash" >&2
  exit 1
fi

RAW="https://raw.githubusercontent.com/GM-WEB-140200/HYSTERIA2-WARP/main"
EXPECTED_GIT_BLOB_SHA1="26a4bca25622ab1435998e54cf821f09a8205cbe"
R2_BASE="${HY2_WARP_R2_PUBLIC_BASE_URL:-}"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

verify_manager() {
  local file="$1" file_size actual
  [[ -s "$file" ]] || return 1
  file_size="$(wc -c < "$file" | tr -d '[:space:]')"
  actual="$(
    {
      printf 'blob %s\\0' "$file_size"
      cat "$file"
    } | sha1sum | awk '{print $1}'
  )"
  [[ "$actual" == "$EXPECTED_GIT_BLOB_SHA1" ]]
}

echo "[+] Загружаю Hysteria 2 + WARP manager"
if ! curl -4 -fsSL --retry 2 --retry-all-errors --retry-delay 2 --connect-timeout 12 --max-time 90 \
    "$RAW/hy2-warp-manager.sh" -o "$tmp/hy2-warp-manager.sh" || ! verify_manager "$tmp/hy2-warp-manager.sh"; then
  echo "[!] GitHub RAW недоступен или версия не совпала."
  [[ -n "$R2_BASE" ]] || {
    echo "[ERROR] Для резервной загрузки задай HY2_WARP_R2_PUBLIC_BASE_URL." >&2
    exit 1
  }
  curl -4 -fsSL --retry 3 --retry-all-errors --retry-delay 2 --connect-timeout 10 --max-time 120 \
    "$R2_BASE/current/hy2-warp-manager.sh" -o "$tmp/hy2-warp-manager.sh" || {
      echo "[ERROR] Не удалось получить менеджер из Cloudflare R2." >&2
      exit 1
    }
  verify_manager "$tmp/hy2-warp-manager.sh" || {
    echo "[ERROR] Резервный менеджер не совпал с закреплённым Git blob ID." >&2
    exit 1
  }
fi

bash -n "$tmp/hy2-warp-manager.sh"
echo "[+] Целостность файла и синтаксис проверены"
exec bash "$tmp/hy2-warp-manager.sh" install
