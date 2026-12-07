#!/usr/bin/env bash
set -euo pipefail

fail() { printf '%s\n' "$*" >&2; exit 1; }

repo=/opt/optiki-max-src
repo_url=https://github.com/optimazer3/Optiki-2027-max.git
service=optiki-max.service
app=/opt/optiki-max/max_bot.py
ca_bundle=/opt/optiki-max/max-api-ca.pem
unit=/etc/systemd/system/$service

[[ $EUID -eq 0 ]] || fail 'Запусти обновление через sudo.'
[[ -f $app && -f $unit && -f /etc/optiki-max/config.json ]] ||
    fail 'Сначала установи и настрой MAX-бота. Инструкция находится в README.'

if (($# == 0)); then
    exec 9>/run/lock/optiki-max-update.lock
    flock -n 9 || fail 'Обновление уже выполняется.'
    [[ $(git -C "$repo" remote get-url origin) == "$repo_url" ]] || fail 'У каталога обновлений другой Git-репозиторий.'
    [[ $(git -C "$repo" branch --show-current) == main ]] || fail 'Для обновления нужна ветка main.'
    [[ -z $(git -C "$repo" status --porcelain) ]] || fail 'В каталоге обновлений есть локальные изменения.'
    git -C "$repo" pull --ff-only origin main
    [[ $(git -C "$repo" rev-parse HEAD) == $(git -C "$repo" rev-parse origin/main) ]] ||
        fail 'Локальная ветка не совпадает с origin/main.'

    # Apply the deployment logic from the newly downloaded revision.
    exec bash "$repo/update-server.sh" --apply
fi
[[ $# == 1 && $1 == --apply ]] || fail 'Команда обновления не принимает параметры.'

python3 - "$repo/max_bot.py" <<'PY'
import ssl
import sys
from pathlib import Path

path = Path(sys.argv[1])
compile(path.read_bytes(), str(path), "exec")
ssl.create_default_context(cafile=path.with_name("max-api-ca.pem"))
PY

healthy() {
    systemctl is-active --quiet "$service" && curl -fsS --max-time 2 http://127.0.0.1:8097/health >/dev/null
}

if cmp -s "$repo/max_bot.py" "$app" && cmp -s "$repo/max-api-ca.pem" "$ca_bundle" &&
   cmp -s "$repo/$service" "$unit" && healthy; then
    printf 'MAX-бот уже обновлён (%s).\n' "$(git -C "$repo" rev-parse --short HEAD)"
    exit 0
fi

backup=$(mktemp -d /opt/optiki-max/.update.XXXXXXXX)
rollback=0
cleanup() {
    local result=$?
    trap - EXIT
    if ((rollback)); then
        printf 'Обновление не применилось. Восстанавливаю предыдущую версию.\n' >&2
        if ! cp -p -- "$backup/max_bot.py" "$app" || ! cp -p -- "$backup/$service" "$unit" ||
           ! restore_certificate || ! systemctl daemon-reload || ! systemctl restart "$service"; then
            printf 'Восстановление не завершилось. Резервные файлы в %s.\n' "$backup" >&2
            exit 1
        fi
    fi
    rm -f -- "$backup/max_bot.py" "$backup/max-api-ca.pem" "$backup/$service"
    rmdir -- "$backup"
    exit "$result"
}
restore_certificate() {
    if [[ -f $backup/max-api-ca.pem ]]; then
        cp -p -- "$backup/max-api-ca.pem" "$ca_bundle"
    else
        rm -f -- "$ca_bundle"
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
cp -p -- "$app" "$unit" "$backup/"
if [[ -f $ca_bundle ]]; then cp -p -- "$ca_bundle" "$backup/"; fi
rollback=1
install -m 0644 "$repo/max-api-ca.pem" "$ca_bundle"
install -m 0644 "$repo/max_bot.py" "$app"
install -m 0644 "$repo/$service" "$unit"
systemctl daemon-reload
systemctl restart "$service"

for attempt in 1 2 3 4 5; do
    if healthy; then
        rollback=0
        printf 'MAX-бот обновлён и работает (%s).\n' "$(git -C "$repo" rev-parse --short HEAD)"
        exit 0
    fi
    [[ $attempt -lt 5 ]] || break
    sleep 1
done
fail 'Сервис не прошёл проверку запуска. Журнал: sudo journalctl -u optiki-max.service -n 30'
