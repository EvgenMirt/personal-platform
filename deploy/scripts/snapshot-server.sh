#!/usr/bin/env bash
# =============================================================================
#  snapshot-server.sh — снимает полный снимок конфигурации сервера в tar.gz
# =============================================================================
#  Запуск от root:
#      ./snapshot-server.sh
#      ./snapshot-server.sh --out /root
#
#  Результат: /root/server-snapshot-YYYYmmdd-HHMMSS.tar.gz (chmod 600)
#  Содержит приватные ключи и хеши паролей — храните вне репозитория.
# =============================================================================
set -u

OUT_DIR="/root"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) OUT_DIR="${2:?--out требует каталог}"; shift 2 ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "Неизвестный аргумент: $1" >&2; exit 1 ;;
  esac
done

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
[[ "${EUID}" -eq 0 ]] || { echo "Запустите от root" >&2; exit 1; }

TS="$(date +%Y%m%d-%H%M%S)"
WORK="${OUT_DIR}/server-snapshot-${TS}"
ARCHIVE="${OUT_DIR}/server-snapshot-${TS}.tar.gz"
mkdir -p "${WORK}"/{meta,nginx,letsencrypt,docker,systemd,cron,firewall,ssh,users,packages,app,logs}
chmod 700 "${WORK}"

log() { echo "[snapshot] $*"; }

# ---------- meta ----------
log "meta"
{
  echo "date: $(date -Is)"
  echo "hostname: $(hostname)"
  echo "os: $(. /etc/os-release; echo "${PRETTY_NAME}")"
  echo "kernel: $(uname -r)"
  echo "arch: $(uname -m)"
  echo "cpu: $(nproc) cores"
  echo "mem: $(free -m | awk '/^Mem:/{print $2" MB total"}')"
  echo "swap: $(free -m | awk '/^Swap:/{print $2" MB"}')"
  echo "timezone: $(timedatectl show -p Timezone --value 2>/dev/null || true)"
  echo "uptime: $(uptime -p)"
} > "${WORK}/meta/summary.txt"
cp -a /etc/os-release /etc/hostname /etc/hosts /etc/fstab /etc/resolv.conf "${WORK}/meta/" 2>/dev/null
lsblk -o NAME,SIZE,FSTYPE,UUID,MOUNTPOINT > "${WORK}/meta/lsblk.txt" 2>&1
df -h > "${WORK}/meta/df.txt"
free -h > "${WORK}/meta/free.txt"
ss -tulpn > "${WORK}/meta/listening-ports.txt" 2>&1
ps auxwwf > "${WORK}/meta/processes.txt" 2>&1
sysctl -a > "${WORK}/meta/sysctl-all.txt" 2>&1
cat /proc/cmdline > "${WORK}/meta/cmdline.txt"
dmesg 2>/dev/null | tail -200 > "${WORK}/meta/dmesg-tail.txt"

# ---------- nginx ----------
log "nginx"
nginx -T > "${WORK}/nginx/nginx-T.txt" 2>&1
nginx -v > "${WORK}/nginx/version.txt" 2>&1
tar czf "${WORK}/nginx/etc-nginx.tar.gz" -C /etc nginx 2>/dev/null
cp -a /etc/nginx/nginx.conf "${WORK}/nginx/" 2>/dev/null
cp -a /etc/nginx/sites-available /etc/nginx/sites-enabled "${WORK}/nginx/" 2>/dev/null
journalctl -u nginx --no-pager -n 500 > "${WORK}/logs/nginx-journal.txt" 2>&1

# ---------- letsencrypt ----------
log "letsencrypt"
tar czf "${WORK}/letsencrypt/etc-letsencrypt.tar.gz" -C /etc letsencrypt 2>/dev/null
chmod 600 "${WORK}/letsencrypt/etc-letsencrypt.tar.gz"
certbot certificates > "${WORK}/letsencrypt/certificates.txt" 2>&1
ls -la /etc/letsencrypt/live /etc/letsencrypt/renewal > "${WORK}/letsencrypt/listing.txt" 2>&1

# ---------- docker ----------
log "docker"
docker version > "${WORK}/docker/version.txt" 2>&1
docker info > "${WORK}/docker/info.txt" 2>&1
docker ps -a --no-trunc > "${WORK}/docker/ps-a.txt" 2>&1
docker ps -a --format '{{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}' > "${WORK}/docker/summary.tsv" 2>&1
docker images --digests > "${WORK}/docker/images.txt" 2>&1
docker volume ls > "${WORK}/docker/volumes.txt" 2>&1
docker network ls > "${WORK}/docker/networks.txt" 2>&1
{
  for id in $(docker ps -aq); do
    echo "===== docker inspect ${id} ====="
    docker inspect "${id}"
    echo "----- logs (last 300) -----"
    docker logs --tail 300 "${id}" 2>&1
    echo
  done
} > "${WORK}/docker/inspect-all.txt" 2>&1
cp -a /etc/docker /etc/containerd "${WORK}/docker/" 2>/dev/null
dpkg-query -W -f='${Package} ${Version}\n' 'docker*' 'containerd*' > "${WORK}/docker/packages.txt" 2>&1

# ---------- systemd ----------
log "systemd"
systemctl list-units --type=service --state=running --no-pager --no-legend > "${WORK}/systemd/services-running.txt" 2>&1
systemctl list-unit-files --no-pager --no-legend > "${WORK}/systemd/unit-files.txt" 2>&1
systemctl list-timers --all --no-pager > "${WORK}/systemd/timers.txt" 2>&1
systemctl get-default > "${WORK}/systemd/default-target.txt" 2>&1
cp -a /etc/systemd/system "${WORK}/systemd/" 2>/dev/null

# ---------- cron ----------
log "cron"
crontab -l > "${WORK}/cron/root-crontab.txt" 2>&1
for u in $(cut -d: -f1 /etc/passwd); do
  c="$(crontab -l -u "${u}" 2>/dev/null)"
  [[ -n "${c}" ]] && { echo "===== ${u} ====="; echo "${c}"; }
done > "${WORK}/cron/all-user-crontabs.txt" 2>&1
cp -a /etc/cron.d /etc/cron.daily /etc/cron.hourly /etc/cron.weekly /etc/cron.monthly /etc/crontab "${WORK}/cron/" 2>/dev/null

# ---------- firewall ----------
log "firewall"
ufw status verbose > "${WORK}/firewall/ufw-status.txt" 2>&1
iptables-save > "${WORK}/firewall/iptables-save.txt" 2>&1
ip6tables-save > "${WORK}/firewall/ip6tables-save.txt" 2>&1
nft list ruleset > "${WORK}/firewall/nft-ruleset.txt" 2>&1
tar czf "${WORK}/firewall/etc-ufw.tar.gz" -C /etc ufw 2>/dev/null

# ---------- ssh ----------
log "ssh"
cp -a /etc/ssh/sshd_config "${WORK}/ssh/" 2>/dev/null
cp -a /etc/ssh/sshd_config.d "${WORK}/ssh/" 2>/dev/null
sshd -T > "${WORK}/ssh/sshd-T.txt" 2>&1
cp -a /root/.ssh "${WORK}/ssh/root-ssh" 2>/dev/null
ls -la /home/*/.ssh > "${WORK}/ssh/user-ssh-listing.txt" 2>&1

# ---------- users ----------
log "users"
cp -a /etc/passwd /etc/group /etc/shadow /etc/gshadow /etc/sudoers "${WORK}/users/" 2>/dev/null
chmod 600 "${WORK}/users/shadow" "${WORK}/users/gshadow" 2>/dev/null
cp -a /etc/sudoers.d "${WORK}/users/sudoers.d" 2>/dev/null
lastlog > "${WORK}/users/lastlog.txt" 2>&1
last -n 50 > "${WORK}/users/last.txt" 2>&1

# ---------- packages ----------
log "packages"
dpkg --get-selections > "${WORK}/packages/dpkg-selections.txt" 2>&1
apt-mark showmanual | sort > "${WORK}/packages/apt-manual.txt" 2>&1
dpkg-query -W -f='${Package}\t${Version}\n' > "${WORK}/packages/dpkg-versions.txt" 2>&1
cp -a /etc/apt/sources.list "${WORK}/packages/" 2>/dev/null
cp -a /etc/apt/sources.list.d "${WORK}/packages/" 2>/dev/null
apt list --installed > "${WORK}/packages/apt-installed.txt" 2>&1

# ---------- app ----------
log "app"
cp -a /opt/personal-platform "${WORK}/app/opt-personal-platform" 2>/dev/null
cp -a /var/www "${WORK}/app/var-www" 2>/dev/null
git -C /opt/personal-platform -c safe.directory=/opt/personal-platform \
  log --oneline -10 > "${WORK}/app/git-log.txt" 2>&1
git -C /opt/personal-platform -c safe.directory=/opt/personal-platform \
  remote -v > "${WORK}/app/git-remote.txt" 2>&1
find /opt /srv /var/www /home -maxdepth 4 \( -name ".env" -o -name ".env.*" \) \
  2>/dev/null > "${WORK}/app/env-files-found.txt"
find / -xdev -maxdepth 4 \( -name "docker-compose*.y*ml" -o -name "compose.y*ml" \) \
  2>/dev/null > "${WORK}/app/compose-files-found.txt"

# ---------- logs ----------
log "logs"
journalctl --no-pager -n 3000 > "${WORK}/logs/journal-tail.txt" 2>&1
journalctl -b -p warning --no-pager > "${WORK}/logs/journal-warnings.txt" 2>&1
tail -300 /var/log/nginx/access.log > "${WORK}/logs/nginx-access-tail.txt" 2>&1
tail -300 /var/log/nginx/error.log > "${WORK}/logs/nginx-error-tail.txt" 2>&1

# ---------- packaging ----------
log "packaging"
cat > "${WORK}/README.txt" <<'EOF'
Снимок конфигурации VDS (snapshot-server.sh).

  meta/        — ОС, ядро, железо, диск, сеть, sysctl
  nginx/       — nginx -T и /etc/nginx
  letsencrypt/ — сертификаты и приватные ключи (chmod 600)
  docker/      — контейнеры, образы, тома, сети, inspect, логи
  systemd/     — юниты, таймеры, enabled-состояние
  cron/        — crontab'ы и /etc/cron.*
  firewall/    — ufw/iptables/nft
  ssh/         — sshd_config и authorized_keys
  users/       — passwd/group/shadow/sudoers (chmod 600)
  packages/    — пакеты и репозитории
  app/         — /opt, /var/www, состояние git
  logs/        — последние записи журналов

ВНИМАНИЕ: архив содержит приватные ключи и хеши паролей.
EOF

tar czf "${ARCHIVE}" -C "${OUT_DIR}" "$(basename "${WORK}")"
chmod 600 "${ARCHIVE}"
rm -rf "${WORK}"
log "готово: ${ARCHIVE}"
log "размер: $(du -h "${ARCHIVE}" | awk '{print $1}')  sha256: $(sha256sum "${ARCHIVE}" | awk '{print $1}')"
