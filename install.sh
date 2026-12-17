#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "Запусти от root: curl -fsSL https://raw.githubusercontent.com/GM-WEB-140200/HYSTERIA2-WARP/main/install.sh | sudo bash" >&2
  exit 1
fi

RAW="https://raw.githubusercontent.com/GM-WEB-140200/HYSTERIA2-WARP/main"
EXPECTED_GIT_BLOB_SHA1="be46ce36e1f69de3350e740fce040457f186c30c"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

echo "[+] Загружаю Hysteria 2 + WARP manager"
curl -fsSL --retry 3 --connect-timeout 10 --max-time 180 "$RAW/hy2-warp-manager.sh" -o "$tmp/hy2-warp-manager.sh"

# Verify the downloaded bytes against the exact Git object ID from GitHub.
file_size="$(wc -c < "$tmp/hy2-warp-manager.sh" | tr -d '[:space:]')"
actual_blob_sha1="$(
  {
    printf 'blob %s\0' "$file_size"
    cat "$tmp/hy2-warp-manager.sh"
  } | sha1sum | awk '{print $1}'
)"

if [[ "$actual_blob_sha1" != "$EXPECTED_GIT_BLOB_SHA1" ]]; then
  echo "[ERROR] Git blob ID не совпал; файл не будет запущен." >&2
  echo "Ожидалось: $EXPECTED_GIT_BLOB_SHA1" >&2
  echo "Получено:  $actual_blob_sha1" >&2
  exit 1
fi

bash -n "$tmp/hy2-warp-manager.sh"
echo "[+] Целостность файла и синтаксис проверены"
exec bash "$tmp/hy2-warp-manager.sh" install
