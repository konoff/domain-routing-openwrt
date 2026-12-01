#!/bin/sh
# tmdb-dns-install.sh - честные DNS-ответы для TMDb на OpenWrt.
#
# Зачем: в РФ резолверы отдают для api.themoviedb.org / image.tmdb.org
# 127.0.0.1 (гео-ответ), из-за чего Jellyfin не тянет описания, а постеры
# обрываются на первых килобайтах. Скрипт прописывает dnsmasq доменные
# апстримы: для этих домёнов запрос уходит в Quad9, который спрашивает
# из-за рубежа и отдаёт настоящие адреса. Маршрут в туннель уже делает
# проект getdomains через nftset (nfset.lst) - скрипт только про DNS.
#
# Свойства:
#   * идемпотентен - повторный запуск ничего не дублирует;
#   * повторяем после переустановки роутера;
#   * --remove снимает только свои правила, чужие server= не трогает;
#   * --dry-run показывает план без изменений;
#   * в конце проверяет результат реальным запросом к dnsmasq.
#
# Запуск:            sh /tmp/tmdb-dns-install.sh
# Только показать:   sh /tmp/tmdb-dns-install.sh --dry-run
# Снять правила:     sh /tmp/tmdb-dns-install.sh --remove
# Без перезапуска:   sh /tmp/tmdb-dns-install.sh --no-restart

set -u

DNSMASQ_SECTION="dhcp.@dnsmasq[0]"
UPSTREAM_PRIMARY="9.9.9.9"
UPSTREAM_SECONDARY="149.112.112.112"
DOMAINS="api.themoviedb.org image.tmdb.org themoviedb.org www.themoviedb.org"

# пути вынесены в переменные - так скрипт можно прогнать в тесте с заглушками
DNSMASQ_INIT=${DNSMASQ_INIT:-/etc/init.d/dnsmasq}
DNSMASQ_CONF_GLOB=${DNSMASQ_CONF_GLOB:-"/etc/dnsmasq.conf /var/etc/dnsmasq.conf.* /tmp/etc/dnsmasq.conf* /tmp/dnsmasq.d/*"}
RESOLVER=${RESOLVER:-127.0.0.1}

DRY_RUN=0
DO_REMOVE=0
RESTART=1

say()  { printf '\033[32;1m%s\033[0m\n' "$*"; }
warn() { printf '\033[33;1m%s\033[0m\n' "$*"; }
err()  { printf '\033[31;1m%s\033[0m\n' "$*" >&2; }

usage() {
    cat <<'EOF'
tmdb-dns-install.sh - честный DNS для TMDb на OpenWrt

  --dry-run      показать, что будет сделано, ничего не менять
  --remove       удалить правила скрипта (доменные апстримы TMDb)
  --no-restart   не перезапускать dnsmasq после изменений
  -h, --help     эта справка

Домены:  api.themoviedb.org, image.tmdb.org, themoviedb.org, www.themoviedb.org
Апстрим: 9.9.9.9, 149.112.112.112
EOF
}

for arg in "$@"; do
    case "$arg" in
        --dry-run)    DRY_RUN=1 ;;
        --remove)     DO_REMOVE=1 ;;
        --no-restart) RESTART=0 ;;
        -h|--help)    usage; exit 0 ;;
        *)            err "неизвестный параметр: $arg"; usage; exit 2 ;;
    esac
done

# --- проверки окружения -----------------------------------------------------

# файл-метка: непустой = были изменения (перезапускать dnsmasq)
CHANGED_FILE="/tmp/tmdb-dns-changed.$$"
: > "$CHANGED_FILE"
mark_changed() { echo 1 >> "$CHANGED_FILE"; }
has_changes()  { [ -s "$CHANGED_FILE" ]; }
cleanup()      { rm -f "$CHANGED_FILE"; }
trap cleanup EXIT INT TERM

command -v uci >/dev/null 2>&1 || { err "нет uci: это не OpenWrt"; exit 1; }
uci -q get "$DNSMASQ_SECTION" >/dev/null 2>&1 || {
    err "в /etc/config/dhcp нет секции dnsmasq: сначала установите dnsmasq-full"
    exit 1
}

# --- работа с uci -----------------------------------------------------------

# все текущие server= у dnsmasq, по одному на строку
list_servers() {
    uci -q show "$DNSMASQ_SECTION" 2>/dev/null |
        sed -n "s/^.*\.server='\(.*\)'$/\1/p"
}

add_rule() {
    _d=$1; _ip=$2; _v="/$_d/$_ip"
    if list_servers | grep -Fxq "$_v"; then
        say "  есть:    server=$_v"
        return 0
    fi
    if [ "$DRY_RUN" = 1 ]; then
        say "  [dry] +  server=$_v"
        return 0
    fi
    uci add_list "$DNSMASQ_SECTION.server=$_v" || { err "uci add_list провалился: $_v"; return 1; }
    mark_changed
    say "  +        server=$_v"
}

# удаляет записи вида /<домен>/... ; режим all - все, stale - только не наши
remove_entries() {
    _d=$1; _mode=${2:-stale}
    list_servers | grep -F "/$_d/" | while IFS= read -r _v; do
        [ -n "$_v" ] || continue
        if [ "$_mode" != "all" ]; then
            case "$_v" in
                "/$_d/$UPSTREAM_PRIMARY"|"/$_d/$UPSTREAM_SECONDARY") continue ;;
            esac
        fi
        if [ "$DRY_RUN" = 1 ]; then
            say "  [dry] -  server=$_v"
        else
            uci del_list "$DNSMASQ_SECTION.server=$_v" && { say "  -        server=$_v"; mark_changed; }
        fi
    done
}

# --- проверка результата ----------------------------------------------------

# IPv4-ответы dnsmasq (заглушку 127.0.0.1 оставляем - её и надо поймать)
resolve_v4() {
    nslookup "$1" "$RESOLVER" 2>/dev/null |
        sed -n 's/^Address [0-9]*: *//p; s/^Address: *//p' |
        awk '{print $1}' |
        grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' |
        sort -u
}

verify() {
    _fail=0
    say "Проверка через dnsmasq ($RESOLVER):"
    for _d in $DOMAINS; do
        _ips=$(resolve_v4 "$_d" | tr '\n' ' ')
        if [ -z "$_ips" ]; then
            err "  $_d - нет ответа"
            _fail=1
        elif printf '%s' "$_ips" | grep -Eq '(^| )127\.|(^| )::1'; then
            err "  $_d - заглушка: $_ips"
            _fail=1
        else
            say "  $_d -> $_ips"
        fi
    done
    return $_fail
}

# проверка маршрута: попал ли адрес домена в nft-сет туннеля
nftset_lines() {
    for _f in $DNSMASQ_CONF_GLOB; do
        [ -f "$_f" ] || continue
        grep -h 'nftset=' "$_f" 2>/dev/null
    done
}

# печатает "family table set" для домена или ничего, если правила нет
set_of_domain() {
    _line=$(nftset_lines | grep -F "/$1/" | head -n 1)
    [ -n "$_line" ] || return 1
    echo "$_line" | sed 's/^[^#]*#//; s/#/ /g'
}

check_routing() {
    _fail=0
    say "Маршрут TMDb в туннель (по nft-сету):"
    for _d in $DOMAINS; do
        _spec=$(set_of_domain "$_d") || {
            warn "  $_d - нет nftset= в конфиге dnsmasq"
            _fail=1; continue
        }
        set -- $_spec
        _fam=$1; _tab=$2; _set=$3
        _ip=$(resolve_v4 "$_d" | head -n 1)
        if [ -z "$_ip" ]; then
            err "  $_d - нет DNS-ответа"
            _fail=1; continue
        fi
        if ! command -v nft >/dev/null 2>&1; then
            warn "  $_d -> $_ip (нет nft, принадлежность к $_set не проверить)"
        elif nft list set "$_fam" "$_tab" "$_set" 2>/dev/null | grep -qF "$_ip"; then
            say "  $_d -> $_ip (в туннеле, $_set)"
        else
            warn "  $_d -> $_ip (не в $_set - пойдёт напрямую)"
            _fail=1
        fi
    done
    if [ "$_fail" = 1 ]; then
        warn "Если домен - CNAME на CDN (image.tmdb.org -> *.cloudfront.net),"
        warn "nftset его адреса не поймает: dnsmasq кладёт в сет только A-записи"
        warn "самого домена, без CNAME-цели. Прямой путь при этом обычно работает."
    fi
    return $_fail
}

# --- основной ход -----------------------------------------------------------

say "dnsmasq: $DNSMASQ_SECTION, апстримы: $UPSTREAM_PRIMARY, $UPSTREAM_SECONDARY"

if [ "$DO_REMOVE" = 1 ]; then
    say "Снимаю правила TMDb:"
    for d in $DOMAINS; do remove_entries "$d" all; done
else
    say "Ставлю правила TMDb:"
    for d in $DOMAINS; do
        remove_entries "$d"            # сначала убрать старые варианты этого домена
        add_rule "$d" "$UPSTREAM_PRIMARY"
        add_rule "$d" "$UPSTREAM_SECONDARY"
    done
fi

if [ "$DRY_RUN" = 1 ]; then
    say "Режим --dry-run: uci commit и перезапуск не выполнялись"
    check_routing || true
    if verify; then
        say "Сейчас TMDb уже резолвится настоящими адресами."
    else
        warn "Сейчас часть домёнов отвечает заглушкой - это и исправит запуск без --dry-run."
    fi
    exit 0
fi

uci commit dhcp || { err "uci commit dhcp провалился"; exit 1; }

if [ "$RESTART" = 1 ]; then
    if has_changes; then
        say "Перезапуск dnsmasq..."
        "$DNSMASQ_INIT" restart >/dev/null 2>&1 || { err "не удалось перезапустить dnsmasq"; exit 1; }
        sleep 2
    else
        say "Изменений нет - dnsmasq не перезапускаю."
    fi
fi

if [ "$DO_REMOVE" = 1 ]; then
    say "Правила сняты. Проверка не требуется."
    exit 0
fi

if check_routing; then say "Все домены TMDb маршрутизируются в туннель."; else warn "Часть доменов TMDb пойдёт напрямую - постеры могут не качаться."; fi
if verify; then
    say "Готово: TMDb резолвится настоящими адресами."
    exit 0
fi
err "Не все домены отвечают настоящими адресами - см. выше."
exit 1
