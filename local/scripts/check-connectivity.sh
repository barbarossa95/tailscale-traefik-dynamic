#!/usr/bin/env bash
# check-connectivity.sh — проверка TCP-доступности <host>:<port> и, по желанию,
# HTTP-ответа. Запускается на любом узле tailnet против tailnet-IP локальной
# машины. На VPS в tailnet только контейнер tailscale-egress (без bash):
# там используйте `docker exec tailscale-egress nc -zv -w 5 <ip> <port>`.
#
# Использование:
#   check-connectivity.sh [-t SECONDS] [--http [PATH]] <host> <port>
#
# Примеры:
#   ./check-connectivity.sh 100.x.y.z 4096
#   ./check-connectivity.sh -t 3 --http /global/health 100.x.y.z 4096
#
# Коды выхода:
#   0  TCP-порт доступен (и HTTP ответил, если задан --http)
#   1  TCP-порт недоступен (refused, filtered, timeout, ошибка DNS)
#   2  ошибка использования (неверные аргументы)
#   3  TCP доступен, но HTTP-запрос не получил HTTP-ответа (только с --http)
#
# Метод: `nc -z -v -w`, если nc установлен и поддерживает -z; иначе встроенное
# в bash перенаправление /dev/tcp/<host>/<port> с защитой по таймауту.
# Совместимо с bash 3.2 (штатный macOS) и новее. Запускать через bash
# (`./check-connectivity.sh` или `bash check-connectivity.sh`), не через `sh`:
# /dev/tcp есть только в bash.

set -euo pipefail

readonly PROG="${0##*/}"
TIMEOUT=5
HTTP_CHECK=0
HTTP_PATH="/"

usage() {
  cat >&2 <<EOF
Usage: $PROG [-t SECONDS] [--http [PATH]] <host> <port>

Check whether <host>:<port> accepts TCP connections.

Options:
  -t SECONDS     connect timeout in seconds (default: $TIMEOUT)
  --http [PATH]  after TCP succeeds, send an HTTP GET to http://<host>:<port>PATH
                 with curl (default PATH: /). Any HTTP status (incl. 401) counts
                 as success: it proves an HTTP server is answering.
  -h, --help     show this help

Exit codes: 0 reachable, 1 unreachable, 2 usage error, 3 TCP ok but no HTTP reply.
EOF
}

die_usage() {
  printf '%s: %s\n\n' "$PROG" "$1" >&2
  usage
  exit 2
}

log() { printf '%s\n' "$*"; }
err() { printf '%s\n' "$*" >&2; }

# ---------- разбор аргументов ----------
POSITIONAL=()
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    -t)
      [ $# -ge 2 ] || die_usage "option -t requires an argument"
      TIMEOUT="$2"; shift 2 ;;
    --http)
      HTTP_CHECK=1
      # Необязательный PATH: забирается, только если начинается с '/'.
      if [ $# -ge 2 ] && [ "${2#/}" != "$2" ]; then HTTP_PATH="$2"; shift; fi
      shift ;;
    --) shift; while [ $# -gt 0 ]; do POSITIONAL+=("$1"); shift; done ;;
    -*) die_usage "unknown option: $1" ;;
    *) POSITIONAL+=("$1"); shift ;;
  esac
done

[ "${#POSITIONAL[@]}" -eq 2 ] || die_usage "expected exactly 2 arguments: <host> <port>"
HOST="${POSITIONAL[0]}"
PORT="${POSITIONAL[1]}"

# Host: непустой, без пробелов и '/' (иначе ломаются /dev/tcp и URL).
case "$HOST" in
  ''|*[[:space:]]*|*/*) die_usage "invalid host: '$HOST'" ;;
esac

# Port: только цифры, 1..65535 (10# — чтобы ведущий 0 не читался как восьмеричный).
case "$PORT" in
  ''|*[!0-9]*) die_usage "invalid port: '$PORT' (must be an integer 1-65535)" ;;
esac
if [ "${#PORT}" -gt 5 ] || [ $((10#$PORT)) -lt 1 ] || [ $((10#$PORT)) -gt 65535 ]; then
  die_usage "port out of range: '$PORT' (must be 1-65535)"
fi
PORT=$((10#$PORT))

case "$TIMEOUT" in
  ''|*[!0-9]*|0) die_usage "invalid timeout: '$TIMEOUT' (positive integer seconds)" ;;
esac
TIMEOUT=$((10#$TIMEOUT))
[ "$TIMEOUT" -ge 1 ] || die_usage "invalid timeout: must be >= 1"

# ---------- вспомогательные функции ----------

# run_with_timeout SECONDS CMD [ARGS...]
# Использует coreutils `timeout` (Linux) или `gtimeout` (Homebrew coreutils на macOS);
# иначе — watchdog на чистом bash. Возвращает код выхода команды (ненулевой,
# если она была убита по таймауту).
run_with_timeout() {
  local secs="$1"; shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "$secs" "$@"; return
  fi
  if command -v gtimeout >/dev/null 2>&1; then
    gtimeout "$secs" "$@"; return
  fi
  local rc=0 pid watcher
  "$@" &
  pid=$!
  # Watchdog; его fd перенаправлены, чтобы осиротевший `sleep` не держал
  # открытым pipe вызывающего (например, $(...)) после возврата.
  ( sleep "$secs"; kill -TERM "$pid" 2>/dev/null ) </dev/null >/dev/null 2>&1 &
  watcher=$!
  wait "$pid" || rc=$?
  kill "$watcher" 2>/dev/null || true
  wait "$watcher" 2>/dev/null || true
  return "$rc"
}

# check_nc: 0 — доступен, 1 — недоступен, 10 — nc здесь непригоден.
check_nc() {
  command -v nc >/dev/null 2>&1 || return 10
  local -a args=(-z -v -w "$TIMEOUT")
  # macOS nc: -w — idle-таймаут; таймаут TCP-подключения задаёт -G.
  if [ "$(uname -s)" = "Darwin" ]; then args+=(-G "$TIMEOUT"); fi
  local out rc=0
  # Внешняя защита (+2 с) на случай, если вариант nc игнорирует -w при подключении.
  out="$(run_with_timeout $((TIMEOUT + 2)) nc "${args[@]}" "$HOST" "$PORT" </dev/null 2>&1)" || rc=$?
  if [ -n "$out" ]; then printf '  nc: %s\n' "$out" | sed '2,$s/^/      /'; fi
  if [ "$rc" -eq 0 ]; then return 0; fi
  # Вариант без -z (например, BusyBox без NC_110_COMPAT) печатает usage/ошибку
  # опции: считаем nc непригодным и переходим к /dev/tcp.
  if printf '%s' "$out" | grep -qiE 'usage:|illegal option|invalid option|unrecognized option|unknown option'; then
    return 10
  fi
  return 1
}

# check_devtcp: перенаправление /dev/tcp (только bash; в dash/sh его нет).
check_devtcp() {
  local rc=0
  # $1/$2 намеренно в одинарных кавычках: раскрываются во вложенном bash -c,
  # host/port передаются аргументами, а не подставляются в строку команды.
  # shellcheck disable=SC2016
  run_with_timeout "$TIMEOUT" bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$HOST" "$PORT" 2>/dev/null || rc=$?
  return "$rc"
}

check_http() {
  if ! command -v curl >/dev/null 2>&1; then
    err "  curl not found; skipping HTTP check"
    return 0
  fi
  local url host_part code
  # IPv6-литералы в URL берутся в квадратные скобки.
  case "$HOST" in *:*) host_part="[$HOST]" ;; *) host_part="$HOST" ;; esac
  url="http://${host_part}:${PORT}${HTTP_PATH}"
  code="$(curl -sS -o /dev/null -w '%{http_code}' --connect-timeout "$TIMEOUT" \
            --max-time $((TIMEOUT * 2)) "$url" 2>/dev/null)" || true
  if [ -n "$code" ] && [ "$code" != "000" ]; then
    log "HTTP OK: GET $url -> $code"
    if [ "$code" = "401" ]; then
      log "  (401: server requires auth, e.g. OPENCODE_SERVER_PASSWORD is set)"
    fi
    return 0
  fi
  err "HTTP FAIL: GET $url got no HTTP response (TLS-only port, non-HTTP service, or timeout)"
  return 1
}

# ---------- main ----------
log "Checking TCP ${HOST}:${PORT} (timeout ${TIMEOUT}s)..."

rc=0
check_nc || rc=$?
method="nc"
if [ "$rc" -eq 10 ]; then
  method="/dev/tcp"
  rc=0
  check_devtcp || rc=$?
fi

if [ "$rc" -ne 0 ]; then
  err "UNREACHABLE: ${HOST}:${PORT} (method: ${method})"
  err "Hints: is the service bound to 0.0.0.0 / the tailnet IP rather than 127.0.0.1?"
  err "       is the target online in 'tailscale status'? do Tailscale ACLs allow this port?"
  err "       does the local firewall (ufw / macOS / Windows Defender) allow inbound on this port?"
  exit 1
fi

log "REACHABLE: ${HOST}:${PORT} (method: ${method})"

if [ "$HTTP_CHECK" -eq 1 ]; then
  check_http || exit 3
fi
exit 0
