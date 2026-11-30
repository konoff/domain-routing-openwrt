#!/bin/sh
# apply-getdomains.sh - обновляет один файл /etc/init.d/getdomains до версии с логом
# в консоль и поддержкой пустого списка IP, сохраняя текущие адреса списков.
# Ничего кроме этого файла не меняет: конфиг fw4/dnsmasq/network не трогается.
#
# Запуск:  sh /tmp/apply-getdomains.sh
# Проверка без запуска:  SKIP_START=1 sh /tmp/apply-getdomains.sh

set -u

SRC_URL=${SRC_URL:-https://raw.githubusercontent.com/konoff/domain-routing-openwrt/master/getdomains.init}
TARGET=${TARGET:-/etc/init.d/getdomains}
WORK=${WORK:-/tmp}
TMP="$WORK/getdomains.new.$$"

say() { printf '\033[32;1m%s\033[0m\n' "$*"; }
err() { printf '\033[31;1m%s\033[0m\n' "$*" >&2; }

[ -f "$TARGET" ] || { err "$TARGET не найден: сначала установите проект установщиком"; exit 1; }
command -v curl >/dev/null 2>&1 || { err "нет curl (он нужен для обновления списков): opkg install curl"; exit 1; }

OLD_DOMAINS=$(sed -n 's/^DOMAINS=//p' "$TARGET" | tail -n 1)
OLD_IPS=$(sed -n 's/^IPS_LIST=//p' "$TARGET" | tail -n 1)
say "текущий DOMAINS = ${OLD_DOMAINS:-<пусто>}"
say "текущий IPS_LIST = ${OLD_IPS:-<пусто>}"

if [ -z "$OLD_DOMAINS" ] && [ -z "$OLD_IPS" ]; then
    err "в $TARGET нет ни DOMAINS=, ни IPS_LIST= - это не та версия, обновляйте установщиком"
    exit 1
fi

say "скачиваю $SRC_URL"
curl -sSf -L -m 30 "$SRC_URL" -o "$TMP" || { err "не удалось скачать"; rm -f "$TMP"; exit 1; }
[ "$(wc -c < "$TMP")" -gt 3000 ] || { err "файл подозрительно мал ($(wc -c < "$TMP") байт)"; rm -f "$TMP"; exit 1; }
grep -q '^START=99' "$TMP" || { err "это не init-скрипт getdomains"; rm -f "$TMP"; exit 1; }
grep -q '__DOMAINS__' "$TMP" || { err "нет плейсхолдера __DOMAINS__"; rm -f "$TMP"; exit 1; }

# подстановка через awk: адреса содержат / и :, sed тут лишний раз рисковать
awk -v d="$OLD_DOMAINS" -v i="$OLD_IPS" '
    { gsub(/__DOMAINS__/, d); gsub(/__IPS_LIST__/, i); print }
' "$TMP" > "$TMP.final"

sh -n "$TMP.final" || { err "синтаксическая ошибка в скачанном файле, изменения не применены"; rm -f "$TMP" "$TMP.final"; exit 1; }

BAK="$TARGET.bak.$(date +%Y%m%d-%H%M%S)"
cp -f "$TARGET" "$BAK" || { err "не удалось сделать бэкап"; rm -f "$TMP" "$TMP.final"; exit 1; }
say "бэкап: $BAK"

mv -f "$TMP.final" "$TARGET" || { err "не удалось заменить $TARGET"; rm -f "$TMP" "$TMP.final"; exit 1; }
chmod +x "$TARGET"
rm -f "$TMP"
say "установлено: $TARGET"

if [ "${SKIP_START:-0}" = "1" ]; then
    say "запуск пропущен (SKIP_START=1)"
    exit 0
fi

say "--- первый запуск, лог ниже ---"
"$TARGET" start

say "готово. Откат: mv $BAK $TARGET && $TARGET start"
