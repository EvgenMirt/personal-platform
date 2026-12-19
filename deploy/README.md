# deploy/ — воспроизводимый сервер personal-platform

Набор файлов, который поднимает сервер с нуля на чистом Debian 13 за несколько минут
и повторяет текущую конфигурацию VDS (`mirt@178.212.14.178`, Hostland, Финляндия).

Снимок старого сервера снят 2026-12-14 (см. «Снимок» ниже) — данные и секреты в git не попадают.

## Структура

| Файл | Назначение |
| --- | --- |
| `bootstrap.sh` | Идемпотентная установка: пакеты, своп, пользователь, ufw, docker-заглушка, nginx, TLS |
| `docker-compose.yml` | Будущий стек `api` + `mongo` с лимитами памяти под VDS 2 ГБ |
| `.env.example` | Шаблон переменных для compose |
| `systemd/personal-platform-api.service` | Альтернатива Docker: Go-бинарник под systemd |
| `scripts/snapshot-server.sh` | Полный снимок конфигурации сервера в `tar.gz` |
| `scripts/restore-from-snapshot.sh` | Восстановление nginx/сертификатов/контейнеров из снимка |
| `../nginx/e-sirotkin.ru` | Единственный источник конфига сайта (его ставит bootstrap) |

## Требования

- Свежий VDS с Debian 13 (trixie), root-доступ по SSH-ключу.
- Домен `e-sirotkin.ru` (A-запись переключается на новый IP).
- Минимум 2 ГБ RAM и 20 ГБ SSD. Для 2 ГБ обязательны своп и лимиты из `docker-compose.yml`.

## Быстрый старт

```bash
# 1. На новом сервере, от root
apt-get update && apt-get install -y git
git clone https://github.com/EvgenMirt/personal-platform.git /opt/personal-platform
cd /opt/personal-platform

# 2. Переключить A-запись домена на новый IP и дождаться распространения DNS
dig +short e-sirotkin.ru

# 3. Развернуть базу (сертификат выпустится, если DNS уже указывает на этот сервер)
./deploy/bootstrap.sh --email you@example.com

# 4. Проверить
curl -I https://e-sirotkin.ru/
docker ps
ufw status verbose
```

`bootstrap.sh` сам делает `/opt/personal-platform` принадлежащим `mirt`, так что дальше
`git pull` работает без sudo. Для пуша по SSH добавьте ключ деплой-пользователя в GitHub.

Если DNS ещё не переключён, запустите без TLS:

```bash
./deploy/bootstrap.sh --no-certbot
# позже, после переключения DNS:
certbot --nginx -d e-sirotkin.ru --agree-tos -m you@example.com --redirect
```

## Что делает `bootstrap.sh`

1. Проверяет ОС и запуск от root.
2. Ставит `nginx`, `certbot` + `python3-certbot-nginx`, `docker.io`, `docker-compose`, `ufw`, `git`, `curl`.
3. Ставит часовой пояс `Europe/Moscow`.
4. Создаёт `/swapfile` (по умолчанию 2 ГБ), прописывает в `/etc/fstab`, `vm.swappiness=10`.
5. Создаёт пользователя `mirt`, добавляет в `sudo` и `docker`, копирует `authorized_keys` от root.
6. Настраивает `ufw`: deny incoming, allow 22/80/443.
7. Поднимает контейнер-заглушку `web` (`nginx:alpine`) на `127.0.0.1:8080` — как на текущем сервере.
8. Ставит конфиг сайта из `nginx/e-sirotkin.ru`; без сертификата — временный HTTP-вариант.
9. Выпускает сертификат Let's Encrypt через `certbot --nginx`, если A-запись уже смотрит на сервер.
10. Опционально (`--harden-ssh`) запрещает вход по паролю, root — только по ключу.

Повторный запуск безопасен: существующие своп, пользователь, контейнер и сертификат пропускаются.

Полезные флаги: `--domain`, `--email`, `--user`, `--swap 0`, `--no-placeholder`, `--no-certbot`, `--harden-ssh`.

## DNS и TLS

- Сейчас `e-sirotkin.ru → 178.212.14.178`, сертификат ECDSA, истекает 2027-02-12, автопродление через `certbot.timer`.
- На новом сервере сертификат **перевыпускается**, копировать ключи не обязательно: привязка к домену, не к IP.
- Порядок: сначала переключить A-запись, затем `bootstrap.sh --email ...`, иначе certbot не пройдёт проверку.
- После переключения DNS старый сервер можно выключить, когда `https://e-sirotkin.ru/` отвечает с нового IP.

## Снимок старого сервера

Полный снимок (30 МБ) снят скриптом `scripts/snapshot-server.sh` и лежит вне репозитория:

```
R:\ServerBackups\hostland-178.212.14.178\server-snapshot-20261214-003811.tar.gz
```

Внутри: `nginx -T`, `/etc/nginx`, `/etc/letsencrypt` (ключи), docker-контейнеры и образы,
systemd-юниты, cron, ufw/iptables, sshd, пользователи, список пакетов, `/opt`, `/var/www`,
git-состояние и хвосты журналов. Архив содержит приватные ключи и хеши паролей —
**не коммитить и не пересылать в открытом виде**.

Восстановление из снимка на новом сервере (обычно не требуется):

```bash
scp server-snapshot-20261214-003811.tar.gz root@NEW_IP:/root/
ssh root@NEW_IP
/opt/personal-platform/deploy/scripts/restore-from-snapshot.sh /root/server-snapshot-20261214-003811.tar.gz
```

Скрипт вернёт конфиг сайта, `/etc/letsencrypt` и контейнеры; ufw, пользователей, SSH и пакеты
покажет списком для ручной сверки.

## Что было на старом сервере (для сверки)

| Компонент | Версия / состояние |
| --- | --- |
| ОС | Debian 13 trixie, ядро 6.12, 2 vCPU, 3.8 ГБ RAM, 30 ГБ ext4 |
| Своп | нет (на новом — 2 ГБ) |
| nginx | 1.26.3, сайт `e-sirotkin.ru` → `127.0.0.1:8080` |
| Docker | 26.1.5, один контейнер `web` (`nginx:alpine`, дефолтная страница) |
| Certbot | 4.0.0, сертификат ECDSA, автопродление |
| ufw | active, 22/80/443 |
| Приложение | не развёрнуто: Go-бэкенд в репозитории есть, контейнера приложения нет |
| База | отсутствует, MongoDB ещё не ставилась |
| `/opt/personal-platform` | клон репозитория (коммит `3126665`), обновляется через git |

## Будущий стек приложения

`docker-compose.yml` описывает `api` + `mongo` и включается только профилем `app`:

```bash
cd /opt/personal-platform/deploy
cp .env.example .env && nano .env        # сменить пароль
docker rm -f web                          # освободить 127.0.0.1:8080
docker compose --profile app up -d --build
docker compose ps
```

Лимиты под 2 ГБ уже выставлены: `api` — 256 МБ, `mongo` — 512 МБ,
`--wiredTigerCacheSizeGB 0.25`. MongoDB не публикует порт наружу — только внутри compose-сети.
Go-бинарник собирайте на локальной машине (`GOOS=linux GOARCH=amd64 go build`),
на сервере сборка съест память и время.

Без Docker — вариант с systemd: `systemd/personal-platform-api.service`
(`MemoryMax=384M`, изоляция процесса, бинарник в `/opt/personal-platform/current/bin/api`).

## Чек-лист покупки VDS

- [ ] IPv4 включён в цену (у Firstbyte стартовый IP бывает заблокирован — менять в первые 1–3 дня бесплатно).
- [ ] Цена не акционная (акция обычно только на первый месяц).
- [ ] Диск SSD/NVMe, не HDD; 20+ ГБ.
- [ ] RAM 2 ГБ минимум; при 2 ГБ — своп и лимиты из этого каталога обязательны.
- [ ] Проверить доступность Telegram API и внешних AI-API из выбранной локации.
- [ ] После установки: `ssh-copy-id`, отключить парольный вход, проверить `ufw` и IP.

## Замечания по безопасности

- Docker публикует порты через iptables в обход ufw, поэтому в compose порт привязан к `127.0.0.1` — не меняйте на `0.0.0.0`.
- На старом сервере `PermitRootLogin yes` и парольный вход не отключены; на новом используйте `--harden-ssh` и проверяйте вход в отдельном окне.
- Приватные ключи Let's Encrypt и `docker/.env` не должны попадать в git (`.gitignore` уже исключает `.env`).
- `client_max_body_size` в nginx по умолчанию 1 МБ — перед запуском загрузки PDF/DOCX добавьте, например, `client_max_body_size 25m;` в `location /`.
