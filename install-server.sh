#!/usr/bin/env bash
set -euo pipefail

fail() { printf '%s\n' "$*" >&2; exit 1; }

host=${1:-}
expected_ip=${2:-}
[[ $host =~ ^([a-zA-Z0-9][a-zA-Z0-9-]*\.)+[a-zA-Z]{2,}$ &&
   $expected_ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || fail 'Укажи домен и IPv4-адрес VPS.'
[[ $EUID -eq 0 ]] || fail 'Для установки небольшого сервиса запусти скрипт от root.'
[[ -r /etc/os-release ]] || fail 'На сервере не удалось определить дистрибутив Linux.'
source /etc/os-release
[[ ${ID:-} == ubuntu || ${ID:-} == debian ]] || fail 'Автоматическая установка поддерживает Ubuntu и Debian.'
systemd_version=$(systemctl --version | awk 'NR == 1 {print $2}')
[[ $systemd_version =~ ^[0-9]+$ && $systemd_version -ge 247 ]] || fail 'Сервису требуется systemd версии 247 или новее.'
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

# getent also sees the VPS hostname's local loopback entry from /etc/hosts.
actual_ip=$({ getent ahostsv4 "$host" || true; } | awk '$1 !~ /^127[.]/ {print $1}' | sort -u)
[[ $actual_ip == "$expected_ip" ]] ||
    fail "Адреса $host на сервере: ${actual_ip:-пустой результат}. Ожидается $expected_ip."

nginx_site=/etc/nginx/conf.d/optiki-max.conf
marker='# Optiki 2027 MAX installer'
if [[ -e $nginx_site || -L $nginx_site ]]; then
    [[ -f $nginx_site && ! -L $nginx_site && $(head -n 1 "$nginx_site") == "$marker" ]] ||
        fail "Найден существующий файл $nginx_site. Его конфигурацию нужно проверить вручную."
fi

listeners=$(ss -H -ltnp '( sport = :80 or sport = :443 )')
if [[ -n $listeners ]] && grep -qvF '"nginx"' <<< "$listeners"; then
    fail 'Порт 80 или 443 уже занят другим веб-сервером. Нужна проверка его конфигурации.'
fi
if command -v nginx >/dev/null; then
    nginx_dump=$(nginx -T 2>&1) || fail "$nginx_dump"
    if awk -v host="$host" -v managed="$nginx_site" '
        /^# configuration file / { file = $4; sub(/:$/, "", file) }
        $1 == "server_name" && file != managed {
            for (i = 2; i <= NF; i++) {
                name = $i; sub(/;$/, "", name); sub(/^\*/, "", name)
                if (name == host || (name ~ /^\./ && length(host) >= length(name) &&
                    substr(host, length(host) - length(name) + 1) == name)) found = 1
            }
        }
        END { exit !found }
    ' <<< "$nginx_dump"; then
        fail 'Для этого домена уже есть конфигурация Nginx. В существующий HTTPS-блок нужно добавить путь /max/webhook.'
    fi
fi

missing=()
command -v python3 >/dev/null || missing+=(python3)
command -v nginx >/dev/null || missing+=(nginx)
command -v certbot >/dev/null || missing+=(certbot)
command -v curl >/dev/null || missing+=(curl)
command -v git >/dev/null || missing+=(git)
if ((${#missing[@]})); then
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing[@]}"
fi
python3 -c 'import sys; sys.exit(sys.version_info < (3, 9))' || fail 'Нужен Python 3.9 или новее.'
api_status=$(curl --silent --show-error --output /dev/null --write-out '%{http_code}' --connect-timeout 8 --max-time 12 \
    https://platform-api2.max.ru/me) || fail 'VPS не смог установить защищённое соединение с MAX. Проверь доступ к platform-api2.max.ru и доверенные корневые сертификаты Минцифры.'
[[ $api_status == 401 || $api_status == 403 ]] || fail "MAX API вернул неожиданный статус без токена: $api_status"

repo_dir=/opt/optiki-max-src
repo_url=https://github.com/optimazer3/Optiki-2027-max.git
if [[ ! -d $repo_dir/.git ]]; then
    git clone --branch main -- "$repo_url" "$repo_dir"
fi
[[ $(git -C "$repo_dir" remote get-url origin) == "$repo_url" ]] || fail 'У каталога обновлений другой Git-репозиторий.'

hook_url="https://${host}/max/webhook"
config=/etc/optiki-max/config.json
install -d -m 0755 /opt/optiki-max
install -d -m 0700 /etc/optiki-max
install -m 0644 max_bot.py /opt/optiki-max/max_bot.py
if [[ -f $config ]]; then
    python3 - "$config" "$hook_url" <<'PY'
import json
import sys

with open(sys.argv[1]) as file:
    if json.load(file)["url"] != sys.argv[2]:
        sys.exit("В текущей конфигурации указан другой вебхук. Проверь /etc/optiki-max/config.json.")
PY
else
    printf '%s\n' "$hook_url" | python3 /opt/optiki-max/max_bot.py configure --config "$config"
fi

webroot=/var/www/optiki-max-acme
certdir="/etc/letsencrypt/live/$host"
install -d -m 0755 "$webroot"
staged_site=$(mktemp)
backup_site=$(mktemp)
trap 'rm -f -- "$staged_site" "$backup_site"' EXIT

apply_site() {
    local had_site=0
    if [[ -f $nginx_site ]]; then cp -- "$nginx_site" "$backup_site"; had_site=1; fi
    install -m 0644 "$staged_site" "$nginx_site"
    if ! nginx -t || ! systemctl reload-or-restart nginx; then
        if ((had_site)); then
            install -m 0644 "$backup_site" "$nginx_site"
        else
            rm -f -- "$nginx_site"
        fi
        fail 'Конфигурация Nginx возвращена к предыдущей версии.'
    fi
}

cat > "$staged_site" <<NGINX
$marker
server {
    listen 80;
    server_name $host;
    location ^~ /.well-known/acme-challenge/ { root $webroot; }
    location / { return 404; }
}
NGINX

if [[ ! -s $certdir/fullchain.pem || ! -s $certdir/privkey.pem ]]; then
    apply_site
    certbot certonly --webroot -w "$webroot" --cert-name "$host" -d "$host" --keep-until-expiring
fi

cat >> "$staged_site" <<NGINX
server {
    listen 443 ssl;
    server_name $host;
    ssl_certificate $certdir/fullchain.pem;
    ssl_certificate_key $certdir/privkey.pem;
    location = /max/webhook {
        client_max_body_size 1m;
        proxy_pass http://127.0.0.1:8097;
        proxy_set_header X-Max-Bot-Api-Secret \$http_x_max_bot_api_secret;
        proxy_read_timeout 27s;
    }
    location / { return 404; }
}
NGINX

install -m 0644 optiki-max.service /etc/systemd/system/optiki-max.service
systemctl daemon-reload
systemctl enable optiki-max.service
systemctl restart optiki-max.service
for attempt in 1 2 3 4 5; do
    if curl --silent --fail --max-time 2 http://127.0.0.1:8097/health; then break; fi
    [[ $attempt -lt 5 ]] || fail 'Сервис не запустился. Проверь: journalctl -u optiki-max.service -n 30'
    sleep 1
done

apply_site
install -d -m 0755 /etc/letsencrypt/renewal-hooks/deploy
printf '#!/bin/sh\nnginx -t && systemctl reload nginx\n' > /etc/letsencrypt/renewal-hooks/deploy/optiki-max-nginx
chmod 0755 /etc/letsencrypt/renewal-hooks/deploy/optiki-max-nginx

status=$(curl --silent --show-error --output /dev/null --write-out '%{http_code}' --connect-timeout 8 --max-time 12 \
    -X POST "$hook_url")
[[ $status == 403 ]] || fail "Вебхук по HTTPS вернул неожиданный статус: $status"
python3 /opt/optiki-max/max_bot.py subscribe --config "$config"
printf '\nВебхук работает по адресу %s\n' "$hook_url"
printf 'Команда обновления: sudo bash /opt/optiki-max-src/update-server.sh\n'
python3 - "$config" <<'PY'
import json
import sqlite3
import sys

with sqlite3.connect("file:/var/lib/optiki-max/support.sqlite3?mode=ro", uri=True) as db:
    connected = db.execute("SELECT 1 FROM support_chat WHERE singleton = 1").fetchone()
if connected:
    print("Закрытая группа организаторов уже подключена.")
else:
    with open(sys.argv[1]) as file:
        code = json.load(file)["setup_code"]
    print("Добавь бота администратором в закрытую группу MAX.")
    print(f"Команда для владельца группы: /setup {code}")
PY
