# tailscale-traefik-dynamic

## Назначение

Публикует сервис с локальной машины за NAT через **уже работающий в Docker Traefik** на VPS. Трафик от VPS до локальной машины идёт по Tailscale (WireGuard overlay).

Репозиторий содержит один Docker-контейнер `tailscale/tailscale`, который работает как **egress-прокси в tailnet**. Traefik находит его через **Docker labels**, вся настройка задаётся переменными окружения в `compose.yaml` и `.env`. Есть деплой через GitHub Actions.

Основной сценарий — [opencode](https://github.com/anomalyco/opencode) (`opencode serve` на порту `4096`). Подходит для любого HTTP-сервиса на той же машине.

> **Репозиторий НЕ управляет Traefik.** Здесь нет `traefik.yml`, entrypoints, `certificatesResolvers`, docker-compose для Traefik и инструкций по его установке. Предполагается, что Traefik уже запущен в Docker с Docker provider и подключён к внешней сети `traefik-public`. Сам контейнер Traefik не меняется.

Структура:

| Путь | Что это |
|---|---|
| [`compose.yaml`](compose.yaml) | Контейнер `tailscale-egress` с labels для роутера `opencode` и сервиса `opencode-svc` |
| [`.env.example`](.env.example) | Все переменные; скопировать в `.env` |
| [`.github/workflows/deploy.yml`](.github/workflows/deploy.yml) | Деплой на VPS по SSH при push в `main` |
| [`local/README.md`](local/README.md) | Подключение локальной машины к tailnet и запуск сервиса |
| [`local/scripts/check-connectivity.sh`](local/scripts/check-connectivity.sh) | Проверка доступности `100.x.y.z:PORT` с любого узла tailnet |
| [`docs/tailscale-egress-notes.md`](docs/tailscale-egress-notes.md) | Как работает egress-прокси, kernel vs userspace, отвергнутые альтернативы |

## Схема

```mermaid
flowchart LR
    user["Browser"] -->|"HTTPS :443<br/>opencode.your-domain.com"| traefik

    subgraph vps["VPS (Docker)"]
        traefik["Traefik<br/>Docker provider<br/>websecure + certResolver"]
        egress["tailscale-egress<br/>kernel mode, tag:vps<br/>TS_TAILNET_TARGET_IP"]
        traefik -->|"http://tailscale-egress:4096<br/>сеть traefik-public<br/>(labels)"| egress
    end

    subgraph tailnet["Tailscale overlay (ACL: tag:vps → tag:dev:4096)"]
        egress <-->|"DNAT → 100.x.y.z:4096<br/>WireGuard"| ts_dev
    end

    subgraph local["Local machine (behind NAT)"]
        ts_dev["tailscaled<br/>100.x.y.z<br/>tag:dev"]
        app["opencode serve<br/>0.0.0.0:4096"]
        ts_dev --> app
    end

    le["Let's Encrypt (ACME)"] -.->|"certificate"| traefik
```

Как это работает: Traefik по labels отправляет запрос на IP контейнера `tailscale-egress` в сети `traefik-public` и порт `OPENCODE_PORT`. В контейнере `containerboot` (из официального образа) по `TS_TAILNET_TARGET_IP` поставил iptables DNAT + SNAT: весь входящий не-tailnet трафик **на любой порт** уходит на этот tailnet-IP, порт сохраняется. Подробности — в [`docs/tailscale-egress-notes.md`](docs/tailscale-egress-notes.md).

## Предварительные требования

- **Traefik в Docker** с Docker provider (`exposedByDefault` любой — в labels стоит `traefik.enable=true`), подключённый к внешней сети `traefik-public`:
  ```bash
  docker network create traefik-public   # если ещё не создана
  ```
- **Entrypoint** с TLS (по умолчанию `websecure`) и **cert resolver** (по умолчанию `letsencrypt`). Имена задаются в `.env` и должны совпадать со статической конфигурацией Traefik.
- **DNS:** A/AAAA-запись поддомена (например `opencode.your-domain.com`) указывает на VPS.
- **`/dev/net/tun`** на хосте VPS (есть почти везде; на OpenVZ/LXC-VPS может отсутствовать — тогда этот вариант не подходит).
- **Аккаунт Tailscale** (или Headscale) и auth key для VPS-контейнера (см. [Ключи](#ключи-tailscale)).
- **Локальная машина** в том же tailnet, сервис слушает `0.0.0.0` или tailnet-IP. См. [`local/README.md`](local/README.md).

## Деплой (4 шага)

1. **Локальная машина:** подключите к tailnet, запустите сервис и узнайте IP — по [`local/README.md`](local/README.md):
   ```bash
   tailscale ip -4                     # → 100.x.y.z
   OPENCODE_SERVER_PASSWORD='…' opencode serve --hostname 0.0.0.0 --port 4096
   ```
   Пароль opencode обязателен (см. [Безопасность](#безопасность)).

2. **Заполните `.env`:**
   ```bash
   cp .env.example .env
   ```
   Минимум: `DOMAIN`, `TS_TAILNET_TARGET_IP` (числовой `100.x.y.z`), `TS_AUTHKEY`. Проверьте `TRAEFIK_ENTRYPOINT` и `TRAEFIK_CERTRESOLVER`. Закрепите `TS_VERSION`.

3. **Запустите на VPS** — вручную или через [GitHub Actions](#деплой-через-github-actions):
   ```bash
   docker compose up -d --wait
   ```
   Без обязательных переменных compose сразу падает с понятной ошибкой (`${VAR:?…}`).

4. **Проверьте:**
   ```bash
   docker compose ps                                          # tailscale-egress: healthy
   docker exec tailscale-egress tailscale status              # локальная машина видна
   docker exec tailscale-egress nc -zv -w 5 100.x.y.z 4096    # порт открыт
   curl -I https://opencode.your-domain.com                   # 401 от opencode + валидный сертификат
   ```
   В dashboard Traefik должны появиться `opencode@docker` и `opencode-svc@docker`.

### Добавить ещё один сервис на той же машине

1. Запустите сервис на локальной машине на `0.0.0.0:<PORT>`.
2. Раскомментируйте шаблон `myapp` в [`compose.yaml`](compose.yaml): уникальные имена роутера/сервиса, уникальный поддомен, нужный `server.port`.
3. Разрешите порт в ACL Tailscale (`tag:vps` → `tag:dev:<PORT>`).
4. `docker compose up -d` (или push в `main`).

Новый контейнер не нужен: DNAT в egress-контейнере работает для всех портов. Для **другой** машины нужен второй egress-сервис со своим `TS_TAILNET_TARGET_IP`, `TS_HOSTNAME`, томом состояния и labels.

## Деплой через GitHub Actions

Workflow [`.github/workflows/deploy.yml`](.github/workflows/deploy.yml) повторяет схему из других проектов: при push в `main` (или вручную) заходит по SSH на VPS, клонирует/обновляет репозиторий в `/opt/apps/<repo>`, записывает `.env` из секрета и выполняет `docker compose up -d --wait`.

Секреты репозитория (Settings → Secrets and variables → Actions):

| Секрет | Значение |
|---|---|
| `SSH_HOST` | Адрес VPS |
| `SSH_USER` | Пользователь с доступом к Docker |
| `SSH_PRIVATE_KEY` | Приватный SSH-ключ для входа на VPS |
| `APP_ENV` | **Всё содержимое** `.env` (многострочный секрет), включая `TS_AUTHKEY` |

- На VPS должен быть настроен доступ к репозиторию для `git clone git@github.com:…` (deploy key с правами на чтение).
- `.env` пишется с `umask 077`. Состояние Tailscale хранится в именованном томе `tailscale-state`, поэтому `git reset --hard` его не трогает.
- `--wait` завершает job ошибкой, если контейнер не стал healthy за 120 секунд.

## Совместимость с другими Docker-сервисами

- **Имена роутеров и сервисов из labels общие для всех контейнеров** Docker provider. Если другой контейнер объявит `traefik.http.routers.opencode.*` с другой конфигурацией, Traefik отбросит оба определения (`defined multiple times with different configurations`). Держите `opencode` / `opencode-svc` уникальными во всех compose-стеках.
- **Уникальный поддомен на каждый сервис.** Совпадающий `rule` не ошибка: Traefik молча выберет один роутер по приоритету (длина правила).
- `traefik.docker.network=traefik-public` обязателен, если контейнер когда-нибудь окажется в нескольких сетях: иначе Traefik может выбрать не тот IP.

## Безопасность

### Egress-контейнер — это проход в tailnet

**Любой** контейнер в сети `traefik-public` может подключиться к `tailscale-egress:<любой порт>` и попасть на локальную машину. Ограничения:

1. **ACL Tailscale** (главное): ноде VPS разрешены только нужные порты на локальной машине.
2. **Пароль opencode** (обязательно, см. ниже).
3. По желанию — middlewares Traefik (`ipallowlist`, `basicauth`, примеры в [`compose.yaml`](compose.yaml)). Они защищают только путь через Traefik, но не прямой доступ из `traefik-public`.

### Tailscale ACL: доступ VPS только к нужному порту

Основной вариант — **`grants`**: и Tailscale, и Headscale называют `acls` legacy. Блок `tests` проверяет политику при каждом изменении.

```hujson
{
  "tagOwners": {
    "tag:vps": ["autogroup:admin"],
    "tag:dev": ["autogroup:admin"],
  },
  "grants": [
    {"src": ["tag:vps"], "dst": ["tag:dev"], "ip": ["tcp:4096"]},
    {"src": ["autogroup:admin"], "dst": ["*"], "ip": ["*"]},
  ],
  "tests": [
    {"src": "tag:vps", "proto": "tcp", "accept": ["tag:dev:4096"], "deny": ["tag:dev:22"]},
  ],
}
```

Эквивалент на legacy `acls`:

```hujson
{
  "tagOwners": {
    "tag:vps": ["autogroup:admin"],
    "tag:dev": ["autogroup:admin"],
  },
  "acls": [
    {"action": "accept", "src": ["tag:vps"], "proto": "tcp", "dst": ["tag:dev:4096"]},
    {"action": "accept", "src": ["autogroup:admin"], "dst": ["*:*"]},
  ],
  "tests": [
    {"src": "tag:vps", "proto": "tcp", "accept": ["tag:dev:4096"], "deny": ["tag:dev:22", "tag:dev:5432"]},
  ],
}
```

Несколько портов: `"ip": ["tcp:4096", "tcp:8080"]` в grants или `"dst": ["tag:dev:4096,8080"]` в acls.

- Теги нужно объявить в `tagOwners`. Тег VPS-контейнеру задаётся либо в самом auth key, либо через `TS_EXTRA_ARGS=--advertise-tags=tag:vps`.
- Если не хотите тегировать ноутбук, укажите в `dst` пользователя (`"alice@example.com:4096"`).
- Политика нового tailnet разрешает всё; после замены правилами выше действует deny by default.

**Headscale** (0.29.x): поддерживает `grants` и `acls`; пользователи пишутся как `alice@`; `autogroup:admin` не поддерживается — замените на пользователя. В `TS_EXTRA_ARGS` добавьте `--login-server=https://headscale.example.com`. Если политика не загружена, Headscale разрешает весь трафик.

### opencode: пароль обязателен

`opencode serve` без пароля открывает все эндпоинты, включая PTY WebSocket (`/pty/:id/connect`). За Traefik это фактически **публичный RCE**.

- Всегда задавайте `OPENCODE_SERVER_PASSWORD` **на локальной машине** (не в `.env` VPS и не в labels). Он включает HTTP Basic auth; имя пользователя — `OPENCODE_SERVER_USERNAME`, по умолчанию `opencode`.
- Всегда указывайте `--port 4096` явно: значение по умолчанию молча переключается на случайный порт, если 4096 занят.
- Более строгая альтернатива `0.0.0.0` — `--hostname 100.x.y.z`: сервис не виден в LAN.

### Ключи Tailscale

- **VPS-контейнер:** auth key **не ephemeral** (иначе после простоя нода удалится), желательно **с тегом `tag:vps`** — у тегированных нод не истекает node key. Ключ нужен только при первой регистрации: дальше нода живёт из тома `tailscale-state` (`TS_AUTH_ONCE=true`), так что истечение самого auth key (≤ 90 дней) редеплою не мешает. Если удалить том, понадобится свежий ключ.
- **Локальная машина:** тоже не ephemeral (IP должен оставаться постоянным). Без тега отключите key expiry вручную: Admin → Machines → … → *Disable key expiry*, иначе через 180 дней маршрут сломается.
- Секреты только в `.env` / секрете `APP_ENV`. В репозитории — только `.env.example` с заглушками.

## Troubleshooting

| Симптом | Причина | Решение |
|---|---|---|
| `docker compose up` падает: `required variable … is missing a value` | Не задана обязательная переменная в `.env` | Заполните `DOMAIN`, `TS_AUTHKEY`, `TS_TAILNET_TARGET_IP` |
| Контейнер в цикле рестартов, в логе про IP forwarding | Нет `sysctls: net.ipv4.ip_forward=1` | Не удаляйте `sysctls` из `compose.yaml` |
| В логе `/dev/net/tun` / `CreateTUN` / `operation not permitted` | Нет TUN-устройства или `NET_ADMIN` | Проверьте `ls -l /dev/net/tun` на хосте; на OpenVZ/LXC попросите хостера включить TUN |
| Контейнер `unhealthy`, в логе `invalid key` / `node not found` | Auth key истёк/отозван, а состояния ещё нет (первый запуск или удалён том) | Выпустите новый не-ephemeral ключ, обновите `.env` / `APP_ENV` |
| Traefik не видит роутер `opencode@docker` | Контейнер не healthy, нет `traefik.enable=true` или Traefik не в сети `traefik-public` | `docker compose ps`, `docker network inspect traefik-public` |
| `defined multiple times with different configurations` | Такое же имя роутера/сервиса в labels другого контейнера | Переименуйте |
| `ERR Router uses a nonexistent certificate resolver`; браузер показывает `TRAEFIK DEFAULT CERT` | `TRAEFIK_CERTRESOLVER` ≠ `certificatesResolvers.<name>` (регистр важен) | Исправьте в `.env` |
| `404 page not found` от Traefik | Неверный `TRAEFIK_ENTRYPOINT` или `Host` не совпадает с DNS-именем | Проверьте `.env` и dashboard |
| Быстрый **502**, `connection refused` | Сервис слушает `127.0.0.1`, не запущен или другой порт | `--hostname 0.0.0.0`; `lsof -nP -iTCP:4096 -sTCP:LISTEN` на локальной машине |
| **504** примерно через 30 с | Локальная машина офлайн, ACL запрещает порт, истёк node key или `TS_USERSPACE` не `false` | `docker exec tailscale-egress tailscale ping 100.x.y.z`; проверьте ACL `tests` |
| Сменился tailnet-IP локальной машины | Нода пересоздана (ephemeral-ключ, logout) | Обновите `TS_TAILNET_TARGET_IP` и перезапустите контейнер |
| `Unable to obtain ACME certificate` | DNS не указывает на VPS, закрыты 80/443, лимиты Let's Encrypt | `dig +short opencode.your-domain.com` |
