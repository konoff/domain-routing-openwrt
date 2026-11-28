#!/bin/sh
#
# diag-ftp.sh - почему FTP-хост недоступен через OpenWrt с точечной маршрутизацией.
#
# Использование:  sh diag-ftp.sh <host> [port]
# Пример:         sh diag-ftp.sh ftp.example.ru 21
#
# Скрипт ТОЛЬКО читает: nft-сет, маршруты, conntrack, списки доменов/IP,
# и делает одно TCP-соединение на порт. Ничего не меняет в конфиге.
#
# Отвечает на три вопроса:
#   1) попадает ли IP хоста в nft-сет vpn_domains (и почему: суффикс домена,
#      общий IP с другим доменом из списка, статический /etc/vpn-ips.lst);
#   2) что видит ядро: маршрут для помеченного (mark 0x1) и для обычного пакета;
#   3) не врёт ли сервер в ответе PASV (двойной NAT без FTP-ALG).

HOST="$1"
PORT="${2:-21}"
SET_NAME="${SET_NAME:-vpn_domains}"
DOMAIN_LIST="${DOMAIN_LIST:-/tmp/dnsmasq.d/domains.lst}"
IP_FILE="${IP_FILE:-/etc/vpn-ips.lst}"

hdr()  { printf '\n\033[1;36m== %s\033[0m\n' "$*"; }
ok()   { printf '  \033[32m%s\033[0m\n' "$*"; }
warn() { printf '  \033[33m%s\033[0m\n' "$*"; }
err()  { printf '  \033[31m%s\033[0m\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }

[ -n "$HOST" ] || { echo "Usage: $0 <host> [port]"; exit 2; }

F_SET=0; F_SUFFIX=0; F_STATIC=0; F_PASV=0; F_V6=0; F_DNS=0; F_PORT=0; F_PASV_SKIP=0

# --- 1. DNS ---------------------------------------------------------------
hdr "1. DNS ($HOST)"
lookup() {
    nslookup -type="$1" "$HOST" 127.0.0.1 2>/dev/null \
        | sed -n 's/^Address[^:]*:[[:space:]]*//p' | grep -v '^$' | grep -v '^127\.0\.0\.1' | tr '\n' ' '
}
A=$(lookup A)
[ -n "$A" ] || A=$(nslookup "$HOST" 127.0.0.1 2>/dev/null \
    | sed -n 's/^Address[^:]*:[[:space:]]*//p' | grep -v '^$' | grep -v '^127\.0\.0\.1' | tr '\n' ' ')
AAAA=$(lookup AAAA)

[ -n "$A" ] && ok "A:    $A" || { err "A:    не разрешается (проверьте DNS на роутере)"; F_DNS=1; }
if [ -n "$AAAA" ]; then
    warn "AAAA: $AAAA  (если IPv6 в LAN не работает, клиент может висеть на IPv6)"
    F_V6=1
else
    ok "AAAA: нет записи"
fi

if [ -n "$AAAA" ] && have ip; then
    for v6 in $AAAA; do
        printf '  маршрут v6: '; ip -6 route get "$v6" 2>&1 | head -n 1
    done
fi

# --- 2. состав сета -------------------------------------------------------
hdr "2. Сет inet fw4 $SET_NAME (адреса отсюда идут в тоннель)"
if have nft; then
    SET_DUMP=$(nft list set inet fw4 "$SET_NAME" 2>/dev/null)
    if [ -z "$SET_DUMP" ]; then
        err "сет inet fw4 $SET_NAME не найден"
    else
        ELEMENTS=$(printf '%s\n' "$SET_DUMP" | sed -n '/elements = {/,/}/p' \
            | sed 's/.*elements = { *//; s/[{}]//g' | tr ',' '\n' | tr -d ' \t')
        printf '  элементов в сете: %s\n' "$(printf '%s\n' "$ELEMENTS" | grep -c .)"
        for ip in $A; do
            if printf '%s\n' "$ELEMENTS" | grep -q -x -F "$ip"; then
                err "IP $ip В СЕТЕ -> соединение уйдёт в тоннель"
                F_SET=1
            else
                ok "IP $ip в сете нет (точное совпадение)"
            fi
        done
        printf '%s\n' "$ELEMENTS" | grep -E '/[0-9]+$' | head -n 5 | sed 's/^/  подсеть в сете: /'
    fi
else
    warn "nft не найден - пропуск"
fi

# --- 3. маршруты ----------------------------------------------------------
hdr "3. Маршруты (сравните обычный и помеченный)"
if have ip; then
    for ip in $A; do
        printf '  %-15s обычный: ' "$ip"; ip route get "$ip" 2>&1 | head -n 1
        printf '  %-15s mark 0x1: ' "$ip"; ip route get "$ip" mark 0x1 2>&1 | head -n 1
    done
    echo "  правило: ip -4 rule | grep vpn ->"
    ip -4 rule 2>/dev/null | grep -i vpn | sed 's/^/    /'
else
    warn "ip не найден - пропуск"
fi

# --- 4. живые соединения --------------------------------------------------
hdr "4. conntrack (смотреть mark= и dst=)"
if [ -r /proc/net/nf_conntrack ]; then
    for ip in $A; do
        CNT=$(grep -F "$ip" /proc/net/nf_conntrack 2>/dev/null | head -n 3)
        if [ -n "$CNT" ]; then
            printf '%s\n' "$CNT" | cut -c1-160 | sed 's/^/  /'
        else
            echo "  $ip: записей нет (сначала попробуйте подключиться)"
        fi
    done
else
    warn "/proc/net/nf_conntrack недоступен - пропуск"
fi

# --- 5. откуда адрес мог попасть в сет -----------------------------------
hdr "5. Почему адрес мог попасть в тоннель"

if [ -r "$DOMAIN_LIST" ]; then
    p="$HOST"
    suffix_hit=""
    while :; do
        labels=$(echo "$p" | tr '.' '\n' | grep -c .)
        [ "$labels" -ge 2 ] || break
        hit=$(grep -F "/$p/" "$DOMAIN_LIST" | head -n 1)
        [ -n "$hit" ] && { suffix_hit="$hit"; break; }
        p=${p#*.}
    done
    if [ -n "$suffix_hit" ]; then
        err "совпадение по суффиксу в списке доменов: $suffix_hit"
        F_SUFFIX=1
    else
        ok "ни хост, ни его родительские домены в $DOMAIN_LIST не найдены"
    fi
else
    warn "$DOMAIN_LIST нет (список доменов не загружен?)"
fi

if [ -r "$IP_FILE" ]; then
    for ip in $A; do
        hit=$(grep -F "$ip" "$IP_FILE" | head -n 1)
        if [ -n "$hit" ]; then
            err "статическая запись в $IP_FILE: $hit"
            F_STATIC=1
        fi
        net=$(echo "$ip" | awk -F. '{print $1"."$2"."$3"."}')
        sub=$(grep -E "^${net}[0-9]+/[0-9]+$" "$IP_FILE" | head -n 1)
        if [ -n "$sub" ]; then
            err "подсеть из $IP_FILE покрывает $ip: $sub"
            F_STATIC=1
        fi
    done
    [ "$F_STATIC" = 0 ] && ok "в $IP_FILE адреса нет"
else
    ok "$IP_FILE нет - статических адресов в сете быть не может"
fi

# --- 6. порт и PASV -------------------------------------------------------
hdr "6. Порт $PORT и ответ PASV"
ip4=$(echo $A | awk '{print $1}')
if have nc && [ -n "$ip4" ]; then
    RESP=$( { printf 'USER anonymous\r\nPASS anonymous@\r\nPASV\r\nQUIT\r\n'; sleep 4; } \
        | nc -w 8 "$ip4" "$PORT" 2>/dev/null | tr -d '\r' )
    GREET=$(printf '%s\n' "$RESP" | head -n 1)
    case "$GREET" in
        220*) ok "порт открыт: $GREET" ;;
        "")   { err "порт $PORT не ответил (закрыт, фильтруется или сервер недоступен)"; F_PORT=1; } ;;
        *)    warn "ответ сервера: $GREET" ;;
    esac
    if printf '%s\n' "$RESP" | grep -q '^530'; then
        warn "анонимный вход запрещён - PASV не проверить; повторите вручную: ftp -d $HOST"
        F_PASV_SKIP=1
    else
        PASV=$(printf '%s\n' "$RESP" | sed -n 's/.*(\([0-9]*,[0-9]*,[0-9]*,[0-9]*\),.*/\1/p' | head -n 1 | tr ',' '.')
        if [ -n "$PASV" ]; then
            printf '  PASV предлагает адрес: %s\n' "$PASV"
            if [ "$PASV" = "$ip4" ]; then
                ok "совпадает с адресом подключения - ALG не нужен"
            else
                err "НЕ совпадает с $ip4: без FTP-ALG соединение данных, скорее всего, повиснет"
                F_PASV=1
            fi
        fi
    fi
else
    warn "nc отсутствует или нет IPv4 - пропуск"
fi

# --- итог -----------------------------------------------------------------
hdr "Итог"
if [ "$F_DNS" = 1 ]; then
    err "роутер не разрешает $HOST - проблема в DNS, дальше проверять нечего"
elif [ "$F_SET" = 1 ] || [ "$F_SUFFIX" = 1 ] || [ "$F_STATIC" = 1 ]; then
    err "трафик к $HOST, скорее всего, уходит в тоннель"
    echo "    правило-исключение должно стоять ВЫШЕ правила mark_domains (fw4 применяет секции по порядку):"
    echo "      uci show firewall | grep -n \"mark_domains\"   # найти индекс"
    echo "      uci add firewall rule"
    echo "      uci set firewall.@rule[-1].name='bypass_vpn'"
    echo "      uci set firewall.@rule[-1].src='lan'"
    echo "      uci set firewall.@rule[-1].dest_ip='<IP хоста>'"
    echo "      uci set firewall.@rule[-1].proto='all'"
    echo "      uci set firewall.@rule[-1].target='ACCEPT'"
    echo "      uci set firewall.@rule[-1].family='ipv4'"
    echo "      uci commit firewall && fw4 reload"
    echo "    проще и надёжнее: убрать адрес из /etc/vpn-ips.lst или из списка доменов."
elif [ "$F_PASV" = 1 ]; then
    err "маршрутизация чистая, но сервер отдаёт в PASV чужой адрес - это двойной NAT без FTP-ALG"
    echo "    лечение: пассивный режим + игнорировать PASV-адрес в клиенте"
    echo "             либо: opkg install kmod-nf-nathelper-extra && reboot"
elif [ "$F_PORT" = 1 ]; then
    err "порт $PORT не ответил: смотреть firewall на OpenWrt, доступность сервера и маршрут выше"
elif [ "$F_PASV_SKIP" = 1 ]; then
    warn "маршрут чист, но PASV не проверен (сервер требует логин): повторите вручную ftp -d $HOST"
elif [ "$F_V6" = 1 ]; then
    warn "есть AAAA: проверьте IPv6 в LAN; принудительный IPv4 в клиенте покажет, в этом ли дело"
else
    ok "маршрутизация, порт и PASV в порядке - смотреть сервер, клиент или MTU"
fi
echo
