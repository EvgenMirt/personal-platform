#!/usr/bin/env bash
# =============================================================================
#  bootstrap.sh — воспроизводимая база personal-platform на чистом Debian 13
# =============================================================================
#  Что делает:
#    пакеты → часовой пояс → своп → пользователь → ufw → заглушка :8080 →
#    nginx → сертификат Let's Encrypt → (опционально) харденинг SSH
#
#  Запуск (от root на свежем VDS):
#    ./bootstrap.sh --email admin@example.com
#    ./bootstrap.sh --domain e-sirotkin.ru --email me@mail.ru --user mirt
#
#  Безопасно запускать повторно: скрипт идемпотентен.
#  Проверено на Debian 13 (trixie), nginx 1.26, docker.io 26.1, certbot 4.0.
# =============================================================================
set -euo pipefail

DOMAIN="${DOMAIN:-e-sirotkin.ru}"
EMAIL="${EMAIL:-}"
DEPLOY_USER="${DEPLOY_USER:-mirt}"
SWAP_SIZE="${SWAP_SIZE:-2G}"
TIMEZONE="${TIMEZONE:-Europe/Moscow}"
WITH_PLACEHOLDER="${WITH_PLACEHOLDER:-1}"
WITH_CERTBOT="${WITH_CERTBOT:-1}"
HARDEN_SSH="${HARDEN_SSH:-0}"

usage() {
  cat <<'EOF'
Использование: ./bootstrap.sh [опции]

  --domain <имя>        домен сайта           (по умолчанию e-sirotkin.ru)
  --email <адрес>       e-mail для Let's Encrypt (обязателен для выпуска TLS)
  --user <имя>          деплой-пользователь  (по умолчанию mirt)
  --swap <размер>       размер swap-файла    (по умолчанию 2G, 0 — не создавать)
  --no-placeholder      не поднимать контейнер-заглушку nginx:alpine на :8080
  --no-certbot          не выпускать сертификат (сделать позже вручную)
  --harden-ssh          запретить вход по паролю, root — только по ключу
  -h, --help            эта справка

Переменные окружения: DOMAIN, EMAIL, DEPLOY_USER, SWAP_SIZE, TIMEZONE,
WITH_PLACEHOLDER=0|1, WITH_CERTBOT=0|1, HARDEN_SSH=0|1.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --domain) DOMAIN="${2:?--domain требует значение}"; shift 2 ;;
    --email) EMAIL="${2:?--email требует значение}"; shift 2 ;;
    --user) DEPLOY_USER="${2:?--user требует значение}"; shift 2 ;;
    --swap) SWAP_SIZE="${2:?--swap требует значение}"; shift 2 ;;
    --no-placeholder) WITH_PLACEHOLDER=0; shift ;;
    --no-certbot) WITH_CERTBOT=0; shift ;;
    --harden-ssh) HARDEN_SSH=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Неизвестный аргумент: $1" >&2; usage; exit 1 ;;
  esac
done

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SITE_SRC="${REPO_ROOT}/nginx/${DOMAIN}"
SITE_AVAILABLE="/etc/nginx/sites-available/${DOMAIN}"
SITE_ENABLED="/etc/nginx/sites-enabled/${DOMAIN}"
LE_DIR="/etc/letsencrypt/live/${DOMAIN}"

log()  { printf '\033[1;34m[bootstrap]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[bootstrap]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[bootstrap]\033[0m %s\n' "$*" >&2; exit 1; }

require_root() { [[ "${EUID}" -eq 0 ]] || die "Запустите от root: sudo -i, затем ./bootstrap.sh"; }

check_os() {
  command -v apt-get >/dev/null || die "Нужен Debian/Ubuntu с apt."
  # shellcheck disable=SC1091
  . /etc/os-release
  log "ОС: ${PRETTY_NAME}"
  if [[ "${ID}" != "debian" || "${VERSION_ID%%.*}" -lt 12 ]]; then
    warn "Скрипт проверен на Debian 13. Здесь ${ID} ${VERSION_ID} — проверяйте шаги глазами."
  fi
}

install_packages() {
  log "Ставлю пакеты (nginx, docker, certbot, ufw)"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get -y -qq upgrade
  apt-get -y -qq install --no-install-recommends \
    ca-certificates curl git nano ufw nginx \
    certbot python3-certbot-nginx \
    docker.io docker-compose
  systemctl enable --now docker nginx >/dev/null
}

setup_timezone() {
  log "Часовой пояс: ${TIMEZONE}"
  timedatectl set-timezone "${TIMEZONE}" 2>/dev/null \
    || warn "timedatectl недоступен — часовой пояс не изменён"
}

setup_swap() {
  if [[ "${SWAP_SIZE}" == "0" ]]; then
    log "Своп отключён по запросу (SWAP_SIZE=0)"
    return
  fi
  if swapon --show --noheadings 2>/dev/null | grep -q .; then
    log "Своп уже включён: $(swapon --show --noheadings | awk '{print $1, $3}' | paste -sd ', ' -)"
    return
  fi
  local swapfile="/swapfile" mb
  mb="$(numfmt --from=iec "${SWAP_SIZE}" 2>/dev/null | awk '{print int($1/1024/1024)}')"
  [[ -n "${mb}" && "${mb}" -gt 0 ]] || die "Не понял размер свопа: ${SWAP_SIZE}"

  log "Создаю своп ${SWAP_SIZE} (${mb} МБ) в ${swapfile}"
  if ! fallocate -l "${SWAP_SIZE}" "${swapfile}" 2>/dev/null; then
    dd if=/dev/zero of="${swapfile}" bs=1M count="${mb}" status=none
  fi
  chmod 600 "${swapfile}"
  mkswap -q "${swapfile}" >/dev/null
  swapon "${swapfile}"
  grep -q "^${swapfile}[[:space:]]" /etc/fstab \
    || echo "${swapfile} none swap sw 0 0" >> /etc/fstab

  cat > /etc/sysctl.d/99-personal-platform.conf <<'EOF'
# VDS 2 ГБ: своп используем только при реальной нехватке памяти
vm.swappiness = 10
vm.vfs_cache_pressure = 50
EOF
  sysctl --system >/dev/null
}

setup_user() {
  if id "${DEPLOY_USER}" >/dev/null 2>&1; then
    log "Пользователь ${DEPLOY_USER} уже существует"
  else
    log "Создаю пользователя ${DEPLOY_USER}"
    adduser --disabled-password --gecos "" "${DEPLOY_USER}"
    usermod -aG sudo "${DEPLOY_USER}"
    if [[ -f /root/.ssh/authorized_keys ]]; then
      install -d -m 700 -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" "/home/${DEPLOY_USER}/.ssh"
      install -m 600 -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" \
        /root/.ssh/authorized_keys "/home/${DEPLOY_USER}/.ssh/authorized_keys"
      log "Скопировал authorized_keys от root"
    else
      warn "У root нет /root/.ssh/authorized_keys — добавьте ключ вручную"
    fi
  fi
  usermod -aG docker "${DEPLOY_USER}" 2>/dev/null \
    || warn "Не удалось добавить ${DEPLOY_USER} в группу docker"
}

setup_app_dir() {
  local app_dir="/opt/personal-platform"
  [[ -d "${app_dir}" ]] || return 0
  chown -R "${DEPLOY_USER}:${DEPLOY_USER}" "${app_dir}"
  git config --system --add safe.directory "${app_dir}" 2>/dev/null || true
  log "Владелец ${app_dir} → ${DEPLOY_USER} (git pull без sudo)"
}

setup_firewall() {
  log "Настраиваю ufw (22/80/443)"
  if ! ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw --force reset >/dev/null
    ufw default deny incoming >/dev/null
    ufw default allow outgoing >/dev/null
  fi
  ufw allow 22/tcp >/dev/null
  ufw allow 80/tcp >/dev/null
  ufw allow 443/tcp >/dev/null
  ufw --force enable >/dev/null
}

setup_placeholder() {
  [[ "${WITH_PLACEHOLDER}" -eq 1 ]] || { log "Заглушка отключена (--no-placeholder)"; return; }
  if docker ps -a --format '{{.Names}}' | grep -qx 'web'; then
    log "Контейнер web уже есть (статус: $(docker inspect -f '{{.State.Status}}' web))"
    return
  fi
  log "Поднимаю заглушку nginx:alpine на 127.0.0.1:8080"
  docker run -d --name web --restart unless-stopped \
    -p 127.0.0.1:8080:80 nginx:alpine >/dev/null
}

install_site_config() {
  if [[ -f "${LE_DIR}/fullchain.pem" ]]; then
    install -m 644 "${SITE_SRC}" "${SITE_AVAILABLE}"
  else
    # Промежуточный HTTP-конфиг: certbot --nginx сам добавит TLS-блок.
    cat > "${SITE_AVAILABLE}" <<EOF
server {
    listen 80;
    server_name ${DOMAIN};

    location / {
        proxy_pass http://127.0.0.1:8080;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
    }
}
EOF
    warn "Сертификата нет — временно включён HTTP-конфиг"
  fi
  ln -sfn "${SITE_AVAILABLE}" "${SITE_ENABLED}"
  rm -f /etc/nginx/sites-enabled/default
  nginx -t
  systemctl reload nginx
}

print_manual_certbot() {
  echo "    certbot --nginx -d ${DOMAIN} --agree-tos -m ${EMAIL:-you@example.com} --redirect"
}

setup_tls() {
  if [[ -f "${LE_DIR}/fullchain.pem" ]]; then
    log "Сертификат для ${DOMAIN} уже есть"
    install_site_config
    return
  fi
  [[ "${WITH_CERTBOT}" -eq 1 ]] || { warn "Выпуск сертификата пропущен (--no-certbot)"; return; }
  if [[ -z "${EMAIL}" ]]; then
    warn "Не указан --email — сертификат не выпускаю. Позже выполните:"
    print_manual_certbot
    return
  fi

  local my_ip dns_ip
  my_ip="$(curl -4 -fsS --max-time 8 https://api.ipify.org 2>/dev/null || true)"
  dns_ip="$(getent ahostsv4 "${DOMAIN}" 2>/dev/null | awk 'NR==1{print $1}')"
  if [[ -z "${my_ip}" || "${my_ip}" != "${dns_ip}" ]]; then
    warn "A-запись ${DOMAIN} → ${dns_ip:-нет}, а сервер → ${my_ip:-неизвестен}."
    warn "Переключите DNS на новый IP и повторите запуск либо выполните вручную:"
    print_manual_certbot
    return
  fi

  log "Выпускаю сертификат Let's Encrypt для ${DOMAIN}"
  certbot --nginx -d "${DOMAIN}" --non-interactive --agree-tos \
    --email "${EMAIL}" --redirect --keep-until-expiring
  install_site_config
}

harden_ssh() {
  [[ "${HARDEN_SSH}" -eq 1 ]] || return 0
  log "Ужесточаю SSH: только ключи, root — без пароля"
  install -d -m 755 /etc/ssh/sshd_config.d
  cat > /etc/ssh/sshd_config.d/99-personal-platform.conf <<'EOF'
PermitRootLogin prohibit-password
PasswordAuthentication no
KbdInteractiveAuthentication no
EOF
  sshd -t
  systemctl reload ssh
  warn "Проверьте вход по ключу в новом окне, не закрывая текущую сессию!"
}

summary() {
  echo
  log "Готово. Состояние:"
  echo "  nginx:  $(nginx -v 2>&1)"
  echo "  docker: $(docker --version)"
  echo "  своп:   $(swapon --show --noheadings 2>/dev/null | awk '{print $1, $3}' | paste -sd ', ' -)"
  echo "  ufw:    $(ufw status 2>/dev/null | head -1)"
  echo "  локально: HTTP $(curl -s -o /dev/null -w '%{http_code}' -m 5 http://127.0.0.1/ || echo '?')"
  echo "  контейнеры: $(docker ps --format '{{.Names}}:{{.Image}}' | paste -sd ', ' -)"
  echo
  echo "  Проверить снаружи: https://${DOMAIN}/"
  echo "  Заглушку убрать:   docker rm -f web  (когда появится реальное приложение)"
  echo "  Повторный запуск безопасен."
}

main() {
  require_root
  check_os
  install_packages
  setup_timezone
  setup_swap
  setup_user
  setup_app_dir
  setup_firewall
  setup_placeholder
  install_site_config
  setup_tls
  harden_ssh
  summary
}

main "$@"
