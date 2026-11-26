# tailscale-traefik-dynamic

## Назначение

Репозиторий содержит **динамическую конфигурацию Traefik** (YAML для file provider) и документацию со скриптами для локальной машины. Вместе они публикуют сервис с локальной машины, которая стоит за NAT, через уже работающий на VPS Traefik. Трафик от VPS до локальной машины идёт по Tailscale (WireGuard overlay).

Основной сценарий — [opencode](https://github.com/anomalyco/opencode) (`opencode serve` на порту `4096`). Шаблон подходит для любого HTTP-сервиса.

> **Репозиторий НЕ управляет статической конфигурацией Traefik.** Здесь нет `traefik.yml`, entrypoints, `certificatesResolvers`, docker-compose для Traefik и инструкций по его установке. Предполагается, что Traefik v3 уже запущен и настроен. Здесь только файлы, которые кладутся в каталог `providers.file.directory`.

Структура:

| Путь | Что это |
|---|---|
| [`dynamic/opencode.yml`](dynamic/opencode.yml) | Готовый роутер `opencode` и сервис `opencode-svc` для opencode |
| [`dynamic/_example-service.yml`](dynamic/_example-service.yml) | Шаблон для нового сервиса с закомментированными middlewares. **Не деплоить как есть** |
| [`local/README.md`](local/README.md) | Подключение локальной машины к tailnet и запуск сервиса |
| [`local/scripts/check-connectivity.sh`](local/scripts/check-connectivity.sh) | Проверка доступности `100.x.y.z:PORT` с VPS |
| [`docs/traefik-dynamic-notes.md`](docs/traefik-dynamic-notes.md) | Как file provider загружает каталог, hot reload, namespaces провайдеров, приоритеты |

## Схема

```mermaid
flowchart LR
    user["Browser"] -->|"HTTPS :443<br/>sub.your-domain.com"| traefik

    subgraph vps["VPS (public IP)"]
        traefik["Traefik<br/>websecure + certResolver<br/>file provider: dynamic/*.yml"]
        ts_vps["tailscaled<br/>(host, or sidecar via<br/>network_mode: service:tailscale)<br/>tag:vps"]
        traefik -->|"http://100.x.y.z:4096"| ts_vps
    end

    subgraph tailnet["Tailscale overlay (WireGuard, ACL: tag:vps → tag:dev:4096)"]
        ts_vps <-->|"encrypted"| ts_dev
    end

    subgraph local["Local machine (behind NAT)"]
        ts_dev["tailscaled<br/>100.x.y.z<br/>tag:dev"]
        app["opencode serve<br/>0.0.0.0:4096"]
        ts_dev --> app
    end

    le["Let's Encrypt (ACME)"] -.->|"certificate"| traefik
```

## Предварительные требования

- **Traefik v3** на VPS с включённым file provider в режиме каталога:
  ```yaml
  # фрагмент статической конфигурации — приведён только для ориентира, репозиторий её не содержит
  providers:
    file:
      directory: /etc/traefik/dynamic
      watch: true
  ```
  Используйте `directory`, а не `filename`. Если Traefik в Docker, монтируйте **каталог целиком**, а не отдельные файлы (подробнее в [`docs/traefik-dynamic-notes.md`](docs/traefik-dynamic-notes.md)).
- **Entrypoint** с TLS (в примерах — `websecure`) и **cert resolver** (в примерах — `letsencrypt`). Имена должны совпадать с вашей статической конфигурацией.
- **DNS:** A/AAAA-запись поддомена (например `opencode.your-domain.com`) указывает на публичный IP VPS.
- **VPS в tailnet.** Есть два варианта, `servers[].url` (`http://100.x.y.z:PORT`) в обоих одинаковый:
  - **(a) `tailscaled` на хосте VPS** (обычная установка в kernel mode). Traefik как бинарник на хосте или с `network_mode: host` ходит на `100.x` напрямую. Traefik в Docker на bridge-сети обычно тоже доходит через маршрутизацию и NAT хоста (официально не подтверждено). Если нет, проверьте правила FORWARD в firewalld/ufw или переключите Traefik на `network_mode: host`.
  - **(b) Sidecar-контейнер `tailscale/tailscale`**, Traefik запущен с `network_mode: service:tailscale`. **Sidecar-вариант требует kernel mode: `TS_USERSPACE=false`, устройство `/dev/net/tun` и `cap_add: [NET_ADMIN]`.** Официальный образ по умолчанию работает в userspace mode, где Traefik не может напрямую подключиться к `100.x`. Порты 80/443 публикуются на сервисе `tailscale`, а не на Traefik. Также нужен постоянный `TS_STATE_DIR`, иначе после рестарта контейнер станет новой нодой.

  Установка и настройка Traefik и sidecar здесь не описываются — это только упоминание.
- **Локальная машина** в том же tailnet, сервис слушает `0.0.0.0` или tailnet IP. См. [`local/README.md`](local/README.md).

## Деплой (5 шагов)

1. **Подключите локальную машину к tailnet** и запустите сервис — по [`local/README.md`](local/README.md). Для opencode обязателен `OPENCODE_SERVER_PASSWORD` (см. [Безопасность](#безопасность)).

2. **Узнайте tailnet IP** локальной машины:
   ```bash
   tailscale ip -4
   ```
   С VPS проверьте, что порт доступен:
   ```bash
   local/scripts/check-connectivity.sh --http /global/health 100.x.y.z 4096
   ```
   Использование: `local/scripts/check-connectivity.sh [-t SECONDS] [--http [PATH]] <host> <port>`. Коды выхода: `0` — доступен, `1` — недоступен, `2` — ошибка аргументов, `3` — TCP открыт, но HTTP-ответа нет (только с `--http`). С заданным паролем opencode ответ `401` — это нормально.

3. **Скопируйте YAML в каталог file provider на VPS:** [`dynamic/opencode.yml`](dynamic/opencode.yml) или переименованную копию шаблона. **Никогда не деплойте сам [`dynamic/_example-service.yml`](dynamic/_example-service.yml).** File provider разрешает дубликаты имён по алфавитному порядку файлов: побеждает первый, а `_` сортируется первым. Если забыть переименовать роутер в копии, шаблон молча перекроет новый маршрут, а в логе будет только `WRN HTTP router already configured, skipping`.
   ```bash
   scp dynamic/opencode.yml vps:/etc/traefik/dynamic/opencode.yml
   ```

4. **Замените плейсхолдеры:**
   - ``Host(`opencode.your-domain.com`)`` — ваш поддомен;
   - `certResolver: letsencrypt` — точное имя из `certificatesResolvers.<name>` статической конфигурации (регистр важен);
   - `url: "http://100.x.y.z:4096"` — числовой IP из `tailscale ip -4`. Не используйте MagicDNS (`*.ts.net`): внутри контейнера Traefik он обычно не резолвится.

   Опционально проверьте файлы по JSON-схеме:
   ```bash
   uvx check-jsonschema --schemafile https://www.schemastore.org/traefik-v3-file-provider.json dynamic/*.yml
   ```
   Схема поддерживается сообществом, она строгая и немного отстаёт от Traefik (возможны ложные срабатывания на новые поля вроде `observability`, `parentRefs`, `preservePath`). Дубликаты имён и неверные имена resolver она не ловит.

5. **Проверьте hot reload:**
   - логи Traefik: нет `Error occurred during watcher callback` и `ERR ...` по роутеру;
   - dashboard: роутер `opencode@file` и сервис `opencode-svc@file` без ошибок;
   - снаружи:
     ```bash
     curl -I https://opencode.your-domain.com
     ```
     С паролем opencode ожидается `401` от бэкенда и валидный сертификат.

### Добавить ещё один маршрут (3–4 шага)

1. Скопируйте шаблон: `cp dynamic/_example-service.yml dynamic/myapp.yml`.
2. Переименуйте роутер и сервис в уникальные имена (например `myapp` / `myapp-svc`). Имена должны быть уникальны во **всех** файлах каталога.
3. Задайте `Host()` (уникальный поддомен), `certResolver`, `url` (`http://100.x.y.z:PORT`), при необходимости раскомментируйте middlewares.
4. Положите файл в каталог file provider на VPS. Traefik подхватит его сам (`watch: true`).

## Совместимость с Docker-провайдером

Маршруты из этого репозитория спокойно живут рядом с роутерами из Docker labels:

- **Имена конфликтуют только внутри одного провайдера.** Ресурсы получают суффикс провайдера: `opencode@file` и `opencode@docker` — разные роутеры и сосуществуют без ошибок. Внутри file provider дубликат имени пропускается (`WRN HTTP router already configured, skipping`, побеждает первый файл по алфавиту). Внутри Docker конфликтующие определения отбрасываются с `defined multiple times with different configurations`.
- **Совпадающий `rule` — никогда не ошибка.** Traefik молча выбирает один роутер по приоритету:
  1. длина правила (по умолчанию `priority` = длина `rule`);
  2. при равенстве — `providers.precedence` (в последних релизах v3), где порядок по умолчанию ставит `docker` выше `file`;
  3. внутри одного провайдера при равных приоритетах победитель случаен.

  Поэтому если тот же `Host()` есть и в Docker labels, и в файле, по умолчанию ответит Docker-роутер.
- **Рекомендации:** уникальные имена роутеров/сервисов и **уникальный поддомен на каждый сервис**. Если пересечение неизбежно, задайте явный `priority` на file-роутере.
- Из файла можно ссылаться на ресурсы другого провайдера с явным суффиксом, например `middlewares: [auth@docker]`.

Подробности в [`docs/traefik-dynamic-notes.md`](docs/traefik-dynamic-notes.md).

## Безопасность

### Tailscale: доступ VPS только к нужному порту

Разрешите ноде VPS (`tag:vps`) доступ только к `tcp:4096` на локальной машине (`tag:dev`). Основной вариант — **`grants`**: и Tailscale, и Headscale называют `acls` legacy. Блок `tests` проверяет политику при каждом изменении.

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

Эквивалент на legacy `acls` (оба формата могут сосуществовать в одном файле политики):

```hujson
{
  "tagOwners": {
    "tag:vps": ["autogroup:admin"],
    "tag:dev": ["autogroup:admin"],
  },
  "acls": [
    // VPS (Traefik) may reach only port 4096 on dev machines.
    {"action": "accept", "src": ["tag:vps"], "proto": "tcp", "dst": ["tag:dev:4096"]},
    // Admins keep full access to their own devices (adjust to taste).
    {"action": "accept", "src": ["autogroup:admin"], "dst": ["*:*"]},
  ],
  "tests": [
    {"src": "tag:vps", "proto": "tcp", "accept": ["tag:dev:4096"], "deny": ["tag:dev:22", "tag:dev:5432"]},
  ],
}
```

Несколько портов: `"ip": ["tcp:4096", "tcp:8080"]` в grants или `"dst": ["tag:dev:4096,8080"]` в acls.

Замечания:
- Теги нужно объявить в `tagOwners` до использования. Тег на устройстве заменяет его пользовательскую identity. Если не хотите тегировать ноутбук, укажите в `dst` пользователя (`"alice@example.com:4096"`) или алиас из `hosts` на его `100.x.y.z`.
- Политика нового tailnet по умолчанию разрешает всё. Как только вы её заменяете правилами выше, действует deny by default.

**Headscale** (0.29.x):
- Поддерживаются и `grants` (с 0.29.0), и `acls`. Headscale тоже рекомендует grants. Блок `tests` выполняется (beta) при `headscale policy set`, `headscale policy check` и перезагрузке по SIGHUP; проваленный тест отклоняет запись.
- Пользователи записываются с `@`: `alice@`.
- `autogroup:admin` не поддерживается — в `tagOwners` и в админском grant замените его на пользователя:
  ```hujson
  "tagOwners": {"tag:vps": ["alice@"], "tag:dev": ["alice@"]},
  // ...
  {"src": ["alice@"], "dst": ["*"], "ip": ["*"]},
  ```
- Если политика не загружена, Headscale разрешает весь трафик.

### opencode: пароль обязателен

`opencode serve` без пароля открывает все эндпоинты, включая PTY WebSocket (`/pty/:id/connect`). За Traefik это фактически **публичный RCE**. Поэтому:

- Всегда задавайте `OPENCODE_SERVER_PASSWORD` **на локальной машине** (никогда не в YAML Traefik). Он включает HTTP Basic auth; имя пользователя — `OPENCODE_SERVER_USERNAME`, по умолчанию `opencode`. Без пароля `serve` пишет в лог `server is unsecured`.
  ```bash
  OPENCODE_SERVER_PASSWORD='…' opencode serve --hostname 0.0.0.0 --port 4096
  ```
- Всегда указывайте `--port 4096` явно: значение по умолчанию `0` молча переключается на случайный порт, если 4096 занят.
- Более строгая альтернатива `0.0.0.0` — `--hostname 100.x.y.z` (tailnet IP): сервис не будет виден в LAN.
- Дополнительный слой на стороне Traefik (`basicAuth`, `ipAllowList` — закомментированные примеры в [`dynamic/_example-service.yml`](dynamic/_example-service.yml); либо `forwardAuth` к внешнему провайдеру вроде Authelia/oauth2-proxy). Он не заменяет пароль opencode.

### htpasswd вне git

Если используете `basicAuth` с `usersFile`, храните htpasswd-файл **вне репозитория и вне каталога dynamic**, с расширением не `.yml`/`.yaml`/`.toml` (иначе file provider попытается его загрузить), например `/etc/traefik/secrets/opencode.htpasswd`. Хэш генерируется `htpasswd -nB user`. `*.htpasswd` добавлен в `.gitignore`. Никогда не коммитьте inline `users:`, auth keys Tailscale или DNS-токены.

### Ключи Tailscale

- Для локальной машины используйте **одноразовый, не ephemeral, pre-approved** auth key (опционально с тегом). Ephemeral-нода удаляется после неактивности и при повторном подключении получает новый IP — URL в YAML сломается.
- **Key expiry:** ключ ноды по умолчанию истекает через 180 дней, после этого маршрут отдаёт 502/504. У тегированных нод expiry отключён. Иначе отключите вручную: Admin → Machines → … → *Disable key expiry*. В Headscale по умолчанию ключи не истекают.
- У тегированной VPS ключ не истекает: удобно, но украденный ключ VPS действует до ручного отзыва.

### Альтернатива

Для простых случаев есть `tailscale serve` (доступ внутри tailnet) и `tailscale funnel` (публикация в интернет под `<tailnet>.ts.net`, только порты 443/8443/10000) — без Traefik и своего домена.

## Troubleshooting

| Симптом | Причина | Решение |
|---|---|---|
| `ERR Router uses a nonexistent certificate resolver certificateResolver=<x> routerName=<r>@file`; браузер обычно показывает `TRAEFIK DEFAULT CERT` | Имя resolver ≠ `certificatesResolvers.<name>` в статической конфигурации (регистр важен) или битый `acme.json` (нужны права 600) | Укажите точное имя resolver; проверьте `acme.json` |
| Быстрый **502**, в DEBUG-логе `dial tcp 100.x.y.z:4096: connect: connection refused` | Сервис слушает `127.0.0.1`, не запущен или неверный порт | `--hostname 0.0.0.0` (или tailnet IP). Проверьте bind: `ss -ltnp` / `lsof -nP -iTCP:4096 -sTCP:LISTEN` / `netstat -ano` |
| **504** примерно через 30 с, `i/o timeout` | Как правило, пакеты молча отбрасываются: ACL запрещает порт, пир офлайн, нет маршрута в tailnet (в т.ч. sidecar в userspace mode) или истёк ключ ноды | `tailscale status`, `tailscale ping 100.x.y.z`, ACL `tests`, `TS_USERSPACE=false` для sidecar, `local/scripts/check-connectivity.sh 100.x.y.z 4096` |
| 502 `network is unreachable` / `no route to host` (точный текст не проверен, зависит от маршрутизации хоста) | VPS не в tailnet / `tailscaled` не запущен | `tailscale up` на VPS или запустите sidecar |
| `WRN HTTP router already configured, skipping` (`origin=<file>`) | Одинаковое имя роутера в нескольких файлах; побеждает первый файл по алфавиту (часто — забытый `_example-service.yml`) | Переименуйте; не деплойте шаблон |
| `the service "x@file" does not exist` | Опечатка в `service:` или файл с сервисом не распарсился (`error reading configuration file: <name> - ...`) | Исправьте имя или YAML |
| Изменения не применяются | Неверный путь, `watch: false`, bind mount одного файла, неподдерживаемое расширение или ошибка YAML в **любом другом** файле каталога (блокирует весь reload, лог `Error occurred during watcher callback`) | Монтируйте каталог, смотрите логи, отправьте SIGHUP (`docker kill -s HUP traefik`). `Skipping unchanged configuration` означает, что reload всё-таки прошёл |
| `Unable to obtain ACME certificate for domains` | DNS не указывает на VPS, закрыты порты 80/443, лимиты Let's Encrypt | `dig +short sub.your-domain.com`, сравните с IP VPS; откройте 80/443 |
| Два маршрута на один host, отвечает не тот | Одинаковый `Host()` в Docker labels и в файле; по умолчанию побеждает Docker | Уникальный поддомен или явный `priority` на file-роутере |

Больше лог-строк и механики reload — в [`docs/traefik-dynamic-notes.md`](docs/traefik-dynamic-notes.md).
