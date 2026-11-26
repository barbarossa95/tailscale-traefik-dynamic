# Локальная машина: Tailscale + сервис

Здесь описано, как подключить локальную машину (ноутбук, рабочую станцию) к тому же tailnet, что и VPS с Traefik, и открыть на ней сервис, чтобы egress-контейнер `tailscale-egress` на VPS мог проксировать на `100.x.y.z:PORT`.

Общая схема и деплой на VPS описаны в [корневом README](../README.md). Маршрут для opencode задаётся labels в [`../compose.yaml`](../compose.yaml) и переменными в [`../.env.example`](../.env.example).

```
Браузер → HTTPS → Traefik (VPS) → tailscale-egress (VPS) → Tailscale overlay → локальная машина:4096
```

Содержимое каталога:

| Файл | Назначение |
|---|---|
| [`.env.example`](.env.example) | Шаблон переменных. Скопируйте в `.env` (он в `.gitignore`) и заполните. |
| [`scripts/install-tailscale.sh`](scripts/install-tailscale.sh) | Ставит Tailscale на Debian/Ubuntu и входит в tailnet без интерактивного ввода. |
| [`scripts/check-connectivity.sh`](scripts/check-connectivity.sh) | Проверяет TCP- и (по желанию) HTTP-доступность `<host>:<port>`. Запускается с любого узла tailnet. |

```bash
cp .env.example .env   # затем впишите реальный TAILSCALE_AUTHKEY; .env не коммитить
```

---

## Шаг 1. Установка Tailscale

### Linux (Debian/Ubuntu): скрипт

```bash
./scripts/install-tailscale.sh
```

Что делает скрипт:
- Читает `../.env` (относительно скрипта) разбором строк, **без `source`**. Учитываются только `TAILSCALE_AUTHKEY`, `TAILNET_HOSTNAME` и `TAILSCALE_LOGIN_SERVER`. Переменные окружения имеют приоритет над `.env`.
- Пароль `sudo` спрашивает один раз в начале (`sudo -v`). Дальше ввод не нужен.
- Подключает apt-репозиторий Tailscale. Если система не Debian/Ubuntu, использует официальный `install.sh`.
- Включает `tailscaled` (`systemctl enable --now tailscaled`).
- Выполняет `tailscale up --timeout=120s`. Ключ передаётся как `--auth-key=file:<временный файл>`, поэтому не попадает в `ps` и историю shell.
- Повторный запуск безопасен. Если узел уже в tailnet, `up` не повторяется, а hostname меняется через `tailscale set`.
- В конце печатает `tailscale ip -4`.

Подробности в шапке скрипта.

### Linux (Debian/Ubuntu): вручную

```bash
CODENAME="$(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")"
DISTRO="$(. /etc/os-release && echo "$ID")"     # ubuntu или debian
sudo mkdir -p --mode=0755 /usr/share/keyrings
curl -fsSL "https://pkgs.tailscale.com/stable/${DISTRO}/${CODENAME}.noarmor.gpg" \
  | sudo tee /usr/share/keyrings/tailscale-archive-keyring.gpg >/dev/null
curl -fsSL "https://pkgs.tailscale.com/stable/${DISTRO}/${CODENAME}.tailscale-keyring.list" \
  | sudo tee /etc/apt/sources.list.d/tailscale.list >/dev/null
sudo apt-get update
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y tailscale
```

Для других дистрибутивов есть официальный однострочник:

```bash
curl -fsSL https://tailscale.com/install.sh | sh
```

### macOS

Выберите **один** вариант. App Store и Standalone вместе не ставьте.
- **Standalone** (рекомендуется): `.pkg` с <https://pkgs.tailscale.com/stable/#macos> или
  ```bash
  brew install --cask tailscale-app
  ```
- **Mac App Store**: приложение Tailscale.
- **Только CLI** (без GUI, для unattended-установок):
  ```bash
  brew install tailscale && sudo brew services start tailscale
  ```

### Windows

- Установщик `.exe`/`.msi` с <https://tailscale.com/download/windows>, или
  ```powershell
  winget install --id Tailscale.Tailscale -e
  ```
  Этот id взят из community-индекса winget, а не из документации Tailscale.

---

## Шаг 2. `tailscale up`: вход в тот же tailnet, что и VPS

Если вы использовали скрипт, этот шаг уже выполнен.

```bash
# ключ в файле с правами 0600: не попадёт в ps и историю shell
sudo tailscale up --auth-key=file:/path/to/authkey --hostname=my-local-machine --timeout=120s

# Headscale:
sudo tailscale up --login-server=https://headscale.example.com \
  --auth-key=file:/path/to/authkey --hostname=my-local-machine --timeout=120s
```

- `--authkey` принимается как алиас `--auth-key`.
- Без `--timeout` команда `up` ждёт бесконечно. Без ключа она печатает URL для входа через браузер.
- На узле, который уже в tailnet, отдельные параметры меняйте через `tailscale set` (например, `sudo tailscale set --hostname=my-local-machine`). `up` с флагами требует полного набора настроек.
- На macOS (GUI) и Windows можно просто войти через приложение.

### Какой auth key создавать

Ключи создаются в Admin console → Settings → Keys (для Headscale: `headscale preauthkeys create --user <USER_ID>`). Ключ имеет вид `tskey-auth-…`.

| Параметр | Значение для этой машины | Почему |
|---|---|---|
| Reusable | **нет** (one-off) | Утечка многоразового ключа опаснее. |
| Ephemeral | **нет** | Ephemeral-узел удаляется, когда долго офлайн. При повторном входе он получает **новый IP**, и `TS_TAILNET_TARGET_IP` в `.env` на VPS перестаёт работать. |
| Pre-approved | да, если включено device approval | Иначе узел ждёт ручного одобрения. |
| Tags | по желанию (например, `tag:dev-backend`) | У тегированных узлов нет node key expiry, а ACL получаются аккуратнее. Цена: узел теряет привязку к пользователю. |

Истечение самого auth key (1–90 дней) не отключает уже вошедший узел.

### Node key expiry

- По умолчанию node key истекает через **180 дней**. После этого VPS не может достучаться до машины, и маршрут в Traefik отвечает **502/504**.
- Для машины, на которую смотрит маршрут, отключите истечение: Admin console → Machines → `…` → **Disable key expiry**. Либо используйте тегированный ключ (у тегированных узлов expiry отключено).
- Если не хотите ни того, ни другого, поставьте напоминание примерно на 170-й день.
- В Headscale по умолчанию ключи не истекают.

---

## Шаг 3. `tailscale ip -4`: IP для `.env` на VPS

```bash
tailscale ip -4
# 100.x.y.z
```

Впишите этот IP в `.env` на VPS (или в секрет `APP_ENV` для GitHub Actions), см. [`../.env.example`](../.env.example):

```env
TS_TAILNET_TARGET_IP=100.x.y.z
OPENCODE_PORT=4096
```

- Используйте **числовой** `100.x.y.z`, а не MagicDNS-имя.
- После смены IP перезапустите контейнер: `docker compose up -d --force-recreate`.
- IP не меняется, пока узел существует. Поэтому ключ должен быть non-ephemeral (шаг 2).

---

## Шаг 4. Запуск локального сервиса на `0.0.0.0`

Сервис должен слушать `0.0.0.0` или tailnet-IP, а **не** `127.0.0.1`. Иначе Traefik получит быстрый 502 `connection refused`.

### opencode

```bash
OPENCODE_SERVER_PASSWORD='…' opencode serve --hostname 0.0.0.0 --port 4096
```

- **`OPENCODE_SERVER_PASSWORD` обязателен.** Без него открыты все эндпоинты, включая PTY WebSocket, то есть shell на этой машине. За Traefik это фактически публичный RCE. Без пароля `serve` предупреждает: `server is unsecured`.
- С паролем включается HTTP Basic auth. Имя пользователя по умолчанию `opencode`, его можно сменить через `OPENCODE_SERVER_USERNAME`.
- Пароль задаётся **только** в окружении локальной машины (или в локальном `.env`). Никогда не кладите его в `.env` VPS или в labels Traefik.
- Всегда указывайте `--port 4096` явно. Значение по умолчанию `0` означает «попробовать 4096, потом любой свободный порт». Если 4096 занят, сервер молча уйдёт на случайный порт.
- Более строгий вариант: `--hostname 100.x.y.z` (tailnet-IP). Тогда сервис не виден в локальной сети, только в tailnet.
- opencode отдаёт только plain HTTP. TLS терминируется на Traefik.

### Проверка адреса, на котором слушает сервис

| ОС | Команда |
|---|---|
| Linux | `sudo ss -ltnp 'sport = :4096'` |
| macOS | `lsof -nP -iTCP:4096 -sTCP:LISTEN` |
| Windows | `netstat -ano \| findstr :4096` |

Как читать результат:

| Адрес | Доступен с VPS? |
|---|---|
| `127.0.0.1:4096`, `[::1]:4096` | Нет (только loopback) |
| `0.0.0.0:4096`, `*:4096`, `[::]:4096` | Да (все интерфейсы) |
| `100.x.y.z:4096` | Да (только tailnet) |

---

## Шаг 5. Проверка с VPS

Хост VPS сам не в tailnet — в tailnet только контейнер `tailscale-egress`. Поэтому проверяйте изнутри контейнера (в образе есть busybox `nc`):

```bash
docker exec tailscale-egress tailscale ping 100.x.y.z
docker exec tailscale-egress nc -zv -w 5 100.x.y.z 4096
```

Скрипт `scripts/check-connectivity.sh` (ему нужен bash, которого нет в образе) запускайте с любого **другого** узла tailnet:

```bash
./check-connectivity.sh 100.x.y.z 4096
./check-connectivity.sh --http /global/health 100.x.y.z 4096
```

Синтаксис: `scripts/check-connectivity.sh [-t SECONDS] [--http [PATH]] <tailnet-IP> 4096`.

Скрипт использует `nc -z -v -w` (на macOS добавляет `-G`). Если `nc` нет, он переходит на bash `/dev/tcp` с таймаутом. Запускайте его через bash (`./…` или `bash …`), а не через `sh`.

| Код выхода | Значение |
|---|---|
| `0` | TCP-порт доступен (и HTTP ответил, если задан `--http`) |
| `1` | Недоступен: refused, filtered, timeout, ошибка DNS |
| `2` | Ошибка аргументов |
| `3` | TCP доступен, но HTTP-ответа нет (только с `--http`) |

- С `--http` успехом считается **любой** HTTP-статус. Когда задан `OPENCODE_SERVER_PASSWORD`, ожидайте **`401`**: `/global/health` тоже закрыт паролем. Это нормально и подтверждает, что opencode отвечает.
- Быстрый ручной вариант без скрипта: `nc -zv 100.x.y.z 4096`.
- При `1`: проверьте адрес из шага 4, `tailscale status` (узел онлайн?), ACL Tailscale и локальный файрвол (ниже).

После этого проверьте маршрут целиком по [корневому README](../README.md): `curl -I https://opencode.your-domain.com`.

---

## Шаг 6. Базовое управление

| Команда | Что делает |
|---|---|
| `tailscale status` | Состояние подключения и список пиров. Узел VPS должен быть виден. |
| `tailscale ip -4` | IP этой машины для `TS_TAILNET_TARGET_IP`. |
| `tailscale ping 100.x.y.z` | Проверка связи с пиром через tailnet. |
| `tailscale down` | Отключиться. Узел и его IP **сохраняются**, `tailscale up` подключит обратно без повторной аутентификации. Маршрут на время отключения будет отвечать 502/504. |
| `tailscale logout` | Отключиться **и** завершить сессию. Для повторного входа нужен новый ключ или браузер. |

---

## Файрвол

Трафик с VPS должен пройти **и** ACL Tailscale (проверяются в `tailscaled`), **и** файрвол ОС. Как через ACL оставить VPS доступ только к нужным портам, описано в разделе «Безопасность» [корневого README](../README.md).

- **Linux (ufw)** с `default deny incoming`:
  ```bash
  sudo ufw allow in on tailscale0 to any port 4096 proto tcp
  ```
- **macOS Application Firewall** (System Settings → Network → Firewall). Если VPS не подключается, проверьте, не включено ли «Block all incoming connections». Неподписанные бинарники (например, `node` из Homebrew) могут быть заблокированы, и им может понадобиться явное «Allow incoming connections».
- **Windows Defender Firewall**. Если VPS не подключается, добавьте входящее правило только для tailnet-диапазона (PowerShell от администратора):
  ```powershell
  New-NetFirewallRule -DisplayName "dev 4096 tailnet" -Direction Inbound -Protocol TCP -LocalPort 4096 -RemoteAddress 100.64.0.0/10 -Action Allow
  ```
- Для NAT traversal пробрасывать входящие порты на роутере не нужно.

Поведение файрволов macOS и Windows на интерфейсе Tailscale официально не задокументировано. Советы выше применяйте, если проверка из шага 5 не проходит.
