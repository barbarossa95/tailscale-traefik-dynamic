# Заметки: Tailscale egress-контейнер за Traefik

Технические детали к [`compose.yaml`](../compose.yaml). Проверено по исходникам `tailscale/tailscale` (`cmd/containerboot`) и документации Traefik v3.

## 1. Что делает `TS_TAILNET_TARGET_IP`

`containerboot` — entrypoint официального образа `tailscale/tailscale`. Переменная описана в нём так: *«proxy all incoming non-Tailscale traffic to the given destination defined by an IP»*. При старте он:

1. включает IP forwarding для семейства адреса цели (для IPv4 — `net.ipv4.ip_forward`). Если включить не удалось, контейнер завершается с ошибкой;
2. ставит **DNAT** для трафика, пришедшего **не** через `tailscale0`, на адрес цели. Порт не указывается: правило действует для **всех портов**, порт назначения сохраняется;
3. ставит **SNAT** на собственный tailnet-IP ноды: локальная машина видит запрос от `100.x` VPS-контейнера, и ответ возвращается тем же путём;
4. ставит **MSS clamping** на `tailscale0` (иначе крупные пакеты по WireGuard теряются).

Итог: Traefik подключается к `<IP контейнера в traefik-public>:4096` — пакет уходит на `100.x.y.z:4096`.

Это тот же механизм, что использует Tailscale Kubernetes operator для egress-сервисов.

## 2. Почему kernel mode

Образ по умолчанию работает в **userspace mode** (`TS_USERSPACE=true`): интерфейса `tailscale0` нет, iptables-правила некуда направить, и egress-прокси не работает. Поэтому в `compose.yaml`:

| Настройка | Зачем |
|---|---|
| `TS_USERSPACE: "false"` | Настоящий TUN-интерфейс `tailscale0` |
| `devices: /dev/net/tun` | TUN-устройство с хоста |
| `cap_add: NET_ADMIN` | Создание интерфейса и iptables-правил в netns контейнера |
| `sysctls: net.ipv4.ip_forward=1` | В непривилегированном контейнере `/proc/sys` только для чтения, `containerboot` не может включить форвардинг сам. `net.*` sysctls в Docker namespaced, их можно задать без `privileged` |

`privileged: true` не нужен. Хост VPS не меняется: все правила живут в network namespace контейнера.

## 3. Состояние и аутентификация

- `TS_STATE_DIR=/var/lib/tailscale` на именованном томе `tailscale-state`. Без него каждый пересозданный контейнер — новая нода с новым IP и новой записью в Admin console.
- `TS_AUTH_ONCE=true`: `tailscale up` с ключом выполняется только если нода ещё не залогинена. Без этого `containerboot` логинится заново при каждом старте и падает, когда auth key истёк.
- Том именованный, а не bind mount каталога репозитория: деплой делает `git reset --hard`, и состояние не должно зависеть от рабочей копии.
- `TS_ACCEPT_DNS=false`: контейнеру не нужен MagicDNS, цель задана числовым IP.

## 4. Traefik Docker provider

- Traefik берёт IP контейнера в сети из `traefik.docker.network` и порт из `loadbalancer.server.port`. В образе Tailscale нет `EXPOSE`, поэтому порт в labels обязателен.
- Traefik не маршрутизирует на контейнеры с healthcheck в состоянии `starting` или `unhealthy`. Healthcheck опрашивает `http://127.0.0.1:9002/healthz` (`TS_ENABLE_HEALTH_CHECK=true`), который отвечает 200, когда нода подключена к tailnet. Endpoint слушает только loopback (`TS_LOCAL_ADDR_PORT=127.0.0.1:9002`), снаружи контейнера его не видно.
- Healthcheck не проверяет доступность локальной машины: если она офлайн, контейнер остаётся healthy, а Traefik отвечает 504.
- В labels compose подставляет переменные из `.env`. Литеральный `$` (например, в bcrypt-хэше для `basicauth`) нужно писать как `$$`.

## 5. MagicDNS вместо IP

Есть `TS_TAILNET_TARGET_FQDN` (MagicDNS-имя цели, проксируется только IPv4). Он переживает смену IP локальной машины, но добавляет зависимость от резолва в netmap. По умолчанию используется числовой `TS_TAILNET_TARGET_IP`: IP не меняется, пока нода не пересоздана. Задавать обе переменные одновременно нельзя.

## 6. Отвергнутые альтернативы

| Вариант | Почему нет |
|---|---|
| Traefik с `network_mode: service:tailscale` (sidecar) | Требует пересоздать существующий Traefik, перенести публикацию портов 80/443 на контейнер tailscale, Traefik падает вместе с tailscale |
| `tailscaled` на хосте VPS | Пользователь хочет всё в Docker; Traefik на bridge-сети не всегда доходит до `100.x` через хост |
| File provider (`servers[].url: http://100.x.y.z:PORT`) | Требует, чтобы сам Traefik был в tailnet (см. выше) и ручного копирования YAML на VPS |
| Userspace mode + socat через `TS_SOCKS5_SERVER` | Лишний контейнер и процесс на каждый порт; DNAT в ядре проще и быстрее |
| `TS_DEST_IP` / `tailscale serve` | Работают в обратную сторону: публикуют сервис **в** tailnet, а не ходят **из** него |
