# Hysteria 2 + WARP terminal manager

Небольшой Bash-менеджер без веб-панели. Цель — чистый Ubuntu 24.04 VPS.

## Установка одной командой

```bash
curl -fsSL -H 'Accept: application/vnd.github.raw' 'https://api.github.com/repos/GM-WEB-140200/HYSTERIA2-WARP/contents/bootstrap.sh?ref=main' | sudo bash
```

Установщик скачивает основной скрипт, проверяет Git blob ID и Bash-синтаксис, затем запускает установку. Далее скрипт запросит домен, указывающий на IP этого VPS, и email для Let's Encrypt.

Установщик требует интерактивный SSH-терминал. При запуске через `curl | sudo bash` вопросы установки и последующее меню читают ввод непосредственно из `/dev/tty`, а не из потока загрузки скрипта.

После завершения первоначальной установки интерактивное меню открывается автоматически.

## Как открыть меню позже

После выхода из меню или повторного входа на VPS по SSH выполни:

```bash
sudo /usr/local/sbin/hy2-warp menu
```

Эта команда открывает меню уже установленного менеджера локально и не скачивает файлы с GitHub.

Полезные команды:

```bash
# Краткий статус служб и пользователей
sudo /usr/local/sbin/hy2-warp status

# Журнал Hysteria 2
sudo journalctl -u hy2-warp-hysteria.service -n 60 --no-pager

# Журнал Xray/WARP
sudo journalctl -u hy2-warp-xray.service -n 60 --no-pager
```

Не нужно повторно запускать установочную команду, чтобы попасть в меню.

## Возможности

- Hysteria 2 — входящий сервер на UDP/443.
- Xray-core используется только как локальный WireGuard/WARP egress.
- WARP SOCKS5 слушает только 127.0.0.1; системный WireGuard-интерфейс и TUN не создаются (noKernelTun=true).
- Для каждого Hysteria-пользователя можно отдельно включить или выключить WARP.
- Создание/удаление пользователей, список, ссылки и QR-коды.
- Первая и повторная регистрация WARP, проверка профиля и проверка реального выхода.
- Резервная копия старого профиля при повторной регистрации.
- Защита от незаметного перехода на прямой маршрут, если WARP не работает.
- Каскада и веб-панели нет.

## Требования

- Чистый Ubuntu 24.04, systemd.
- Архитектура x86_64 или aarch64.
- DNS A-запись домена на IPv4 VPS. Если используется AAAA, она должна указывать на этот же сервер.
- Открытые входящие TCP/80 и UDP/443; эти порты должны быть свободны.
- Скрипт не останавливает чужие службы и отказывается перезаписывать стандартную установку Hysteria.

## Резервная загрузка бинарников

Установщик сначала пробует скачать Hysteria 2 и Xray-core из официальных релизов. Если официальный API, архив или SHA-256 недоступны/не проходят проверку, он автоматически пробует последний релиз с резервными бинарниками этого репозитория.

Резервные бинарники не хранятся в Git-истории: они публикуются как файлы GitHub Release. Workflow `.github/workflows/mirror-binaries.yml` раз в неделю получает официальные Linux amd64/arm64 файлы, сверяет их SHA-256 с официальными метаданными и публикует проверенную копию в Releases этого проекта.

**Первичная настройка зеркала:** открой GitHub → Actions → **Mirror Hysteria and Xray binaries** → **Run workflow**. После успешного запуска появится первый резервный Release. До появления первого такого Release резервный источник ещё не наполнен.

Это зеркало защищает от проблем с конкретными upstream-репозиториями и их релизами, но не является независимым от GitHub: и основной, и резервный Release размещаются инфраструктурой GitHub. Для защиты от полной недоступности GitHub потребуется дополнительное зеркало на отдельном хранилище/CDN, например Cloudflare R2 или отдельном сервере.

## Независимое зеркало Cloudflare R2 (на случай недоступности GitHub)

В проекте предусмотрены два резервных уровня:

1. GitHub Release проекта — защищает от недоступности официальных репозиториев Hysteria/Xray, но сам зависит от GitHub.
2. Cloudflare R2 — отдельное объектное хранилище вне GitHub. Оно хранит бинарники, manifest с SHA-256 и копии bootstrap/installer/manager.

Установщик проверяет источники в таком порядке: официальный релиз → Cloudflare R2 → резервный GitHub Release проекта. Для R2 SHA-256 берётся из `current/manifest.json`; при несовпадении файл удаляется и не запускается.

### Однократная настройка Cloudflare R2

1. Создай bucket, например `hy2-warp-mirror`, в Cloudflare Dashboard → R2.
2. В Settings включи Public Development URL для тестового запуска. Для постоянного использования предпочтительнее подключить собственный домен в Cloudflare. Публичный `r2.dev` является development endpoint и имеет ограничения по частоте запросов.
3. В Manage R2 API Tokens создай токен с Object Read & Write только для этого bucket.
4. В GitHub открой Settings → Secrets and variables → Actions и создай Secrets:
   - `R2_ACCOUNT_ID`
   - `R2_BUCKET`
   - `R2_ACCESS_KEY_ID`
   - `R2_SECRET_ACCESS_KEY`
5. Там же в Variables создай `R2_PUBLIC_BASE_URL` — публичный URL bucket без завершающего слеша, например `https://pub-....r2.dev`.
6. Запусти Actions → Mirror Hysteria and Xray binaries → Run workflow. Успешный job опубликует объекты в `current/` и проверит публичное чтение manifest.

Не вставляй Access Key ID или Secret Access Key в исходники, README, Issues или терминальные команды. Они должны находиться только в GitHub Actions Secrets.

### Установка, когда GitHub полностью недоступен

После настройки R2 можно запустить bootstrap непосредственно с независимого домена:

```bash
R2_PUBLIC_BASE_URL="https://pub-....r2.dev"
curl -fsSL "$R2_PUBLIC_BASE_URL/current/manifest.json" -o /tmp/hy2-r2-manifest.json
curl -fsSL "$R2_PUBLIC_BASE_URL/current/bootstrap.sh" -o /tmp/hy2-r2-bootstrap.sh
EXPECTED="$(jq -er '.scripts["bootstrap.sh"].sha256' /tmp/hy2-r2-manifest.json)"
ACTUAL="$(sha256sum /tmp/hy2-r2-bootstrap.sh | awk '{print $1}')"
test "$EXPECTED" = "$ACTUAL" || { echo "Bootstrap SHA-256 mismatch" >&2; exit 1; }
sudo env HY2_WARP_R2_PUBLIC_BASE_URL="$R2_PUBLIC_BASE_URL" bash /tmp/hy2-r2-bootstrap.sh
```

Подставь фактический Public URL из настроек своего bucket. Bootstrap скачает manager из R2 и сверит его Git blob SHA-1; бинарники будут проверены по SHA-256 из независимого manifest.

## Важно

Это ранняя сборка. Проверен синтаксис Bash и подготовка локальных конфигураций, но полноценная установка и работа с API Cloudflare на реальном VPS в этой среде не проверялись. API регистрации WARP является недокументированным клиентским API и может измениться или быть недоступен из некоторых сетей.

Перед использованием — только новый чистый VPS. Не запускайте на уже работающем сервере с другими прокси-службами. Установщик не подключается к VPS самостоятельно и ничего не меняет удалённо.

Основной скрипт: [hy2-warp-manager.sh](hy2-warp-manager.sh).