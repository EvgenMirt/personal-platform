#!/usr/bin/env bash
# =============================================================================
#  restore-from-snapshot.sh — восстанавливает конфигурацию из снимка
# =============================================================================
#  Обычно НЕ нужен: bootstrap.sh + certbot пересоздают всё с нуля.
#  Полезен, если нужно точное восстановление nginx/сертификатов/контейнеров.
#
#  Запуск от root:
#      ./restore-from-snapshot.sh /root/server-snapshot-20261214-003811.tar.gz
#      ./restore-from-snapshot.sh <архив> --yes     # без подтверждения
#
#  Что восстанавливает автоматически:
#      - конфиг сайта nginx и симлинк в sites-enabled;
#      - /etc/letsencrypt (сертификаты и ключи);
#      - контейнеры из summary.tsv (образ, порты, restart-политика).
#  Что НЕ трогает (печатает инструкции): ufw, пользователей, SSH, пакеты.
# =============================================================================
set -euo pipefail

ARCHIVE="${1:-}"
[[ -n "${ARCHIVE}" && -f "${ARCHIVE}" ]] || { echo "Укажите tar.gz со снимком" >&2; exit 1; }
shift || true

ASSUME_YES=0
for arg in "$@"; do
  case "${arg}" in
    --yes|-y) ASSUME_YES=1 ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "Неизвестный аргумент: ${arg}" >&2; exit 1 ;;
  esac
done

[[ "${EUID}" -eq 0 ]] || { echo "Запустите от root" >&2; exit 1; }
command -v tar >/dev/null || { echo "Нужен tar" >&2; exit 1; }

log()  { printf '\033[1;34m[restore]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[restore]\033[0m %s\n' "$*" >&2; }

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT
log "Распаковываю ${ARCHIVE}"
tar xzf "${ARCHIVE}" -C "${TMP}"
SNAP="$(find "${TMP}" -maxdepth 1 -type d -name 'server-snapshot-*' | head -n1)"
[[ -n "${SNAP}" ]] || { echo "В архиве нет каталога server-snapshot-*" >&2; exit 1; }

DOMAIN="$(ls "${SNAP}/nginx/sites-available" 2>/dev/null | head -n1 || true)"
[[ -n "${DOMAIN}" ]] || DOMAIN="$(ls "${SNAP}/letsencrypt/renewal" 2>/dev/null | sed 's/\.conf$//' | head -n1 || true)"

cat <<EOF

  Снимок:      ${SNAP}
  Домен:       ${DOMAIN:-не определён}
  Контейнеры:  $(wc -l < "${SNAP}/docker/summary.tsv" 2>/dev/null || echo 0)
  Сертификат:  $(grep -m1 'Certificate Name' "${SNAP}/letsencrypt/certificates.txt" 2>/dev/null | awk '{print $3}' || echo 'нет')

  Будет восстановлено: nginx-конфиг, /etc/letsencrypt, контейнеры.
  Не будет: ufw, пользователи, SSH, пакеты — см. вывод в конце.

EOF
if [[ "${ASSUME_YES}" -ne 1 ]]; then
  read -r -p "  Продолжить? [y/N] " answer
  [[ "${answer}" =~ ^[Yy]$ ]] || { log "Отменено"; exit 0; }
fi

# ---------- nginx ----------
if [[ -n "${DOMAIN}" && -f "${SNAP}/nginx/sites-available/${DOMAIN}" ]]; then
  log "Восстанавливаю конфиг nginx для ${DOMAIN}"
  install -m 644 "${SNAP}/nginx/sites-available/${DOMAIN}" "/etc/nginx/sites-available/${DOMAIN}"
  ln -sfn "/etc/nginx/sites-available/${DOMAIN}" "/etc/nginx/sites-enabled/${DOMAIN}"
  rm -f /etc/nginx/sites-enabled/default
  nginx -t && systemctl reload nginx
else
  warn "Конфиг сайта в снимке не найден — nginx пропущен"
fi

# ---------- letsencrypt ----------
if [[ -f "${SNAP}/letsencrypt/etc-letsencrypt.tar.gz" ]]; then
  log "Восстанавливаю /etc/letsencrypt"
  tar xzf "${SNAP}/letsencrypt/etc-letsencrypt.tar.gz" -C /etc
  chmod 700 /etc/letsencrypt/live /etc/letsencrypt/archive 2>/dev/null || true
  certbot certificates || warn "certbot certificates завершился с ошибкой"
  nginx -t && systemctl reload nginx
else
  log "Сертификатов в снимке нет — выпустите новые: certbot --nginx -d ${DOMAIN}"
fi

# ---------- docker ----------
if systemctl is-active --quiet docker && [[ -s "${SNAP}/docker/summary.tsv" ]]; then
  log "Восстанавливаю контейнеры"
  while IFS=$'\t' read -r name image status ports; do
    [[ -n "${name}" ]] || continue
    if docker ps -a --format '{{.Names}}' | grep -qx "${name}"; then
      log "  ${name}: уже существует, пропускаю"
      continue
    fi
    args=(-d --name "${name}" --restart unless-stopped)
    IFS=',' read -ra plist <<< "${ports}"
    for p in "${plist[@]}"; do
      # "127.0.0.1:8080->80/tcp" -> "127.0.0.1:8080:80"
      p="${p%%/*}"
      if [[ "${p}" == *"->"* ]]; then
        args+=(-p "${p/->/:}")
      fi
    done
    log "  ${name}: ${image} ${ports}"
    docker run "${args[@]}" "${image}" >/dev/null
  done < "${SNAP}/docker/summary.tsv"
else
  warn "Docker не активен или контейнеров в снимке нет"
fi

# ---------- summary ----------
cat <<EOF

  Готово. Проверьте:
    systemctl status nginx docker
    docker ps
    curl -sI http://127.0.0.1/ | head -1
    ufw status verbose

  Вручную (по файлам снимка), если нужно точное совпадение:
    firewall/ufw-status.txt     — правила ufw
    users/passwd, users/group   — пользователи
    ssh/sshd-T.txt              — действующий конфиг sshd
    packages/apt-manual.txt     — список пакетов
    cron/all-user-crontabs.txt  — задания cron

EOF
