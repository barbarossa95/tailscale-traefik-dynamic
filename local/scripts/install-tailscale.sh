#!/usr/bin/env bash
# install-tailscale.sh — установка Tailscale на Debian/Ubuntu и вход в tailnet
# без интерактивного ввода в середине работы. Повторный запуск безопасен
# (идемпотентно).
#
# Использование:
#   ./install-tailscale.sh
#   TAILSCALE_AUTHKEY=tskey-auth-... TAILNET_HOSTNAME=my-local-machine ./install-tailscale.sh
#
# Читает ../.env (относительно скрипта), если файл есть. Файл НЕ исполняется
# (не source), а разбирается построчно; учитываются только ключи:
#   TAILSCALE_AUTHKEY       tskey-auth-...   (необязательно; без него будет ссылка для входа)
#   TAILNET_HOSTNAME        my-local-machine (необязательно; по умолчанию hostname ОС)
#   TAILSCALE_LOGIN_SERVER  https://headscale.example.com (необязательно; только Headscale)
# Переменные, уже заданные в окружении, имеют приоритет над .env.
# Путь к .env можно переопределить через ENV_FILE=/path/to/.env.
#
# Рекомендуемый auth key: одноразовый (one-off), НЕ ephemeral, pre-approved,
# при желании с тегом. Ephemeral-узел удаляется и получает новый IP — TS_TAILNET_TARGET_IP на VPS ломается.
#
# Пароль sudo (если нужен) запрашивается один раз в начале (sudo -v).
# Без TAILSCALE_AUTHKEY `tailscale up` печатает URL для входа в браузере и ждёт
# не дольше --timeout=120s; ввод с клавиатуры не нужен.
#
# Коды выхода: 0 — успех (последняя строка stdout — tailnet IPv4),
#              1 — ошибка (сообщение в stderr).
#
# macOS (скрипт не поддерживает):
#   - Рекомендуется: Standalone-приложение с https://pkgs.tailscale.com/stable/#macos
#     (или `brew install --cask tailscale-app`), либо приложение из Mac App Store.
#   - Только CLI-демон: `brew install tailscale && sudo brew services start tailscale`,
#     затем `sudo tailscale up --auth-key=file:/path/to/key --hostname=...`
# Windows (скрипт не поддерживает):
#   - `winget install --id Tailscale.Tailscale -e` или .exe/.msi с
#     https://tailscale.com/download/windows ; затем в терминале администратора:
#     `tailscale up --auth-key=... --hostname=...`
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${ENV_FILE:-${SCRIPT_DIR}/../.env}"
TRACK="stable"

log() { printf '[install-tailscale] %s\n' "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

# --- загрузка .env без исполнения (только KEY=VALUE из белого списка) --------
load_env() {
  local file="$1" line key val
  [[ -f "$file" ]] || { log "no .env at ${file}; using environment only"; return 0; }
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Z_][A-Z0-9_]*)=(.*)$ ]] || continue
    key="${BASH_REMATCH[2]}"; val="${BASH_REMATCH[3]}"
    # снять один уровень окружающих кавычек
    if [[ "$val" =~ ^\"(.*)\"$ || "$val" =~ ^\'(.*)\'$ ]]; then val="${BASH_REMATCH[1]}"; fi
    case "$key" in
      TAILSCALE_AUTHKEY|TAILNET_HOSTNAME|TAILSCALE_LOGIN_SERVER)
        # окружение важнее .env
        if [[ -z "${!key:-}" ]]; then printf -v "$key" '%s' "$val"; fi ;;
    esac
  done < "$file"
}
load_env "$ENV_FILE"

TAILSCALE_AUTHKEY="${TAILSCALE_AUTHKEY:-}"
TAILNET_HOSTNAME="${TAILNET_HOSTNAME:-}"
TAILSCALE_LOGIN_SERVER="${TAILSCALE_LOGIN_SERVER:-}"

# Заглушку из .env.example считаем «не задано».
if [[ "$TAILSCALE_AUTHKEY" == *xxxx* ]]; then
  log "TAILSCALE_AUTHKEY looks like a placeholder; ignoring it"
  TAILSCALE_AUTHKEY=""
fi

[[ "$(uname -s)" == "Linux" ]] || die "this script supports Debian/Ubuntu only (see header for macOS/Windows)"

# --- права root (пароль sudo, если нужен, спрашивается один раз в начале) ----
if [[ "$(id -u)" -eq 0 ]]; then
  SUDO=()
elif command -v sudo >/dev/null 2>&1; then
  SUDO=(sudo)
  sudo -v || die "sudo authentication failed"
else
  die "run as root or install sudo"
fi
# ${SUDO[@]+...} — безопасно для пустого массива под set -u в bash < 4.4
as_root() { ${SUDO[@]+"${SUDO[@]}"} "$@"; }

[[ -r /etc/os-release ]] || die "/etc/os-release not found"
# shellcheck disable=SC1091
. /etc/os-release
OS_ID="${ID:-}"
CODENAME="${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}"

# --- установка ----------------------------------------------------------------
install_tailscale() {
  # sudo по умолчанию сбрасывает окружение, поэтому DEBIAN_FRONTEND передаётся
  # в apt-get явно через `env`; export — для запуска от root.
  export DEBIAN_FRONTEND=noninteractive
  case "$OS_ID" in
    ubuntu|debian)
      [[ -n "$CODENAME" ]] || die "cannot detect release codename"
      command -v curl >/dev/null 2>&1 || {
        as_root apt-get update -y
        as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends curl ca-certificates
      }
      local base="https://pkgs.tailscale.com/${TRACK}/${OS_ID}/${CODENAME}"
      log "adding Tailscale apt repo: ${base}"
      as_root mkdir -p --mode=0755 /usr/share/keyrings
      curl -fsSL "${base}.noarmor.gpg" \
        | as_root tee /usr/share/keyrings/tailscale-archive-keyring.gpg >/dev/null
      as_root chmod 0644 /usr/share/keyrings/tailscale-archive-keyring.gpg
      curl -fsSL "${base}.tailscale-keyring.list" \
        | as_root tee /etc/apt/sources.list.d/tailscale.list >/dev/null
      as_root chmod 0644 /etc/apt/sources.list.d/tailscale.list
      as_root apt-get update -y
      as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y tailscale tailscale-archive-keyring
      ;;
    *)
      # Не Debian/Ubuntu: запасной вариант — официальный install.sh.
      log "'${OS_ID}' is not Debian/Ubuntu; falling back to the official install.sh"
      curl -fsSL https://tailscale.com/install.sh | as_root sh
      ;;
  esac
}

if command -v tailscale >/dev/null 2>&1; then
  log "tailscale already installed: $(tailscale version | head -n1)"
else
  install_tailscale
fi

# --- демон (systemctl enable --now идемпотентен) ------------------------------
if command -v systemctl >/dev/null 2>&1; then
  as_root systemctl enable --now tailscaled
else
  die "systemd not found; start tailscaled manually"
fi

# --- вход в tailnet -----------------------------------------------------------
is_running() {
  as_root tailscale status --json 2>/dev/null \
    | grep -Eq '"BackendState"[[:space:]]*:[[:space:]]*"Running"'
}

if is_running; then
  # Узел уже в tailnet: `up` не повторяем, меняем только hostname через `set`.
  log "already connected to a tailnet; not re-running 'tailscale up'"
  if [[ -n "$TAILNET_HOSTNAME" ]]; then
    as_root tailscale set --hostname="$TAILNET_HOSTNAME"
  fi
else
  # --timeout: без него `tailscale up` ждёт бесконечно.
  up_args=(up --timeout=120s)
  [[ -n "$TAILNET_HOSTNAME" ]]       && up_args+=("--hostname=${TAILNET_HOSTNAME}")
  [[ -n "$TAILSCALE_LOGIN_SERVER" ]] && up_args+=("--login-server=${TAILSCALE_LOGIN_SERVER}")

  if [[ -n "$TAILSCALE_AUTHKEY" ]]; then
    # Ключ передаётся через временный файл root-only, чтобы не попасть в `ps`/argv
    # и историю shell. Файл удаляется при выходе.
    KEYFILE="$(as_root mktemp /run/tailscale-authkey.XXXXXX)"
    trap 'as_root rm -f "$KEYFILE"' EXIT
    as_root chmod 0600 "$KEYFILE"
    printf '%s' "$TAILSCALE_AUTHKEY" | as_root tee "$KEYFILE" >/dev/null
    up_args+=("--auth-key=file:${KEYFILE}")
  else
    log "no TAILSCALE_AUTHKEY; 'tailscale up' will print a login URL - open it in a browser"
  fi

  as_root tailscale "${up_args[@]}"
fi

# --- итог ---------------------------------------------------------------------
TS_IP="$(as_root tailscale ip -4 2>/dev/null | head -n1 || true)"
[[ -n "$TS_IP" ]] || die "connected, but no tailnet IPv4 address was reported"
log "tailnet IPv4: ${TS_IP}"
log "put it into the VPS .env: TS_TAILNET_TARGET_IP=${TS_IP}"
log "consider disabling node key expiry for this machine (Admin -> Machines -> ... -> Disable key expiry)"
printf '%s\n' "$TS_IP"
