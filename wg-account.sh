#!/bin/sh
# wg-account.sh - задаёт только учётку WireGuard на роутере.
#
# Что делает: пишет /etc/config/network секции wg0 (интерфейс) и peer из вашего
# клиентского конфига; делает бэкап, применяет конфиг и проверяет хендшейк.
#
# Чего НЕ делает: не создаёт зоны, правила mark_domains, ipset, hotplug, списки,
# не ставит пакеты, не трогает /etc/init.d/getdomains. Туннель и политика должны
# уже существовать (их создаёт getdomains-install-v4.sh).
#
# Режимы:
#   sh wg-account.sh                      интерактивно спросит все параметры
#   sh wg-account.sh --from FILE          взять всё из клиентского конфига .conf
#   WG_PRIVATE_KEY=... WG_IP=... \
#     WG_PUBLIC_KEY=... WG_ENDPOINT=... sh wg-account.sh --no-ask
#   sh wg-account.sh --show               показать текущую учётку (ключи замаскированы)
#   sh wg-account.sh --no-apply           только записать конфиг, без ifup
#   DRY=1 sh wg-account.sh ...            показать, что было бы записано
#
# Переопределяемые переменные: IFC (wg0), PEER_SECTION (wireguard_wg0),
# PEER_NAME (wg0_client), PORT (51820), HANDSHAKE_WAIT (15).

set -u

IFC=${IFC:-wg0}
PEER_SECTION=${PEER_SECTION:-wireguard_wg0}
PEER_NAME=${PEER_NAME:-wg0_client}
PORT=${PORT:-51820}
HANDSHAKE_WAIT=${HANDSHAKE_WAIT:-15}
DRY=${DRY:-0}
MODE=ask
FROM_FILE=''
NO_APPLY=0

RE_KEY='^[A-Za-z0-9+/]{43}=$'
RE_CIDR='^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$'

say() { printf '%s\n' "$*"; }
ok()  { printf '  \033[32m✓\033[0m %s\n' "$*"; }
err() { printf '  \033[31m✗\033[0m %s\n' "$*" >&2; }
warn() { printf '  \033[33m!\033[0m %s\n' "$*"; }
head_() { printf '\n\033[36m%s\033[0m\n' "$*"; }

mask() {
    # 44-символьный ключ: оставить первые 4 и последний символ
    k="$1"
    [ -n "$k" ] || { printf '<пусто>'; return; }
    printf '%s…%s' "$(printf '%s' "$k" | cut -c1-4)" "$(printf '%s' "$k" | rev | cut -c1)"
}

usage() {
    sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
}

# ---------- разбор аргументов ----------
while [ $# -gt 0 ]; do
    case "$1" in
        --from) MODE=from; FROM_FILE="$2"; shift 2 ;;
        --no-ask) MODE=noask; shift ;;
        --show) MODE=show; shift ;;
        --no-apply) NO_APPLY=1; shift ;;
        -h|--help) usage ;;
        *) err "неизвестный аргумент: $1"; exit 1 ;;
    esac
done

# ---------- чтение клиентского конфига ----------
parse_conf() {
    f="$1"
    [ -f "$f" ] || { err "файл не найден: $f"; exit 1; }
    section=''
    while IFS= read -r line || [ -n "$line" ]; do
        line=$(printf '%s' "$line" | tr -d '\r')
        case "$line" in
            '#'*|'') continue ;;
        esac
        # секция: "[Interface]" / "[Peer]" без учёта регистра и скобок
        sec=$(printf '%s' "$line" | sed 's/[[:space:]]//g' | tr -d '[]' | tr 'A-Z' 'a-z')
        case "$sec" in
            interface) section=iface; continue ;;
            peer)      section=peer;  continue ;;
        esac
        key=$(printf '%s' "$line" | sed -n 's/^[[:space:]]*\([A-Za-z]*\)[[:space:]]*=.*/\1/p')
        val=$(printf '%s' "$line" | sed -n 's/^[^=]*=[[:space:]]*//p' | sed 's/[[:space:]]*$//')
        [ -n "$key" ] && [ -n "$val" ] || continue
        lk=$(printf '%s' "$key" | tr 'A-Z' 'a-z')
        if [ "$section" = 'iface' ]; then
            case "$lk" in
                privatekey) WG_PRIVATE_KEY="$val" ;;
                address)    WG_IP="${val%%,*}" ;;
            esac
        elif [ "$section" = 'peer' ]; then
            case "$lk" in
                publickey)    WG_PUBLIC_KEY="$val" ;;
                presharedkey) WG_PRESHARED_KEY="$val" ;;
                endpoint)
                    case "$val" in
                        *:*)
                            WG_ENDPOINT="${val%:*}"
                            case "${val##*:}" in
                                ''|*[!0-9]*) : ;;
                                *) PORT="${val##*:}" ;;
                            esac ;;
                        *) WG_ENDPOINT="$val" ;;
                    esac ;;
                allowedips) : ;;
            esac
        fi
    done < "$f"
}

# ---------- валидация ----------
check_values() {
    bad=0
    printf '%s' "${WG_PRIVATE_KEY:-}" | grep -Eq "$RE_KEY" || { err "private key: ожидается base64 из 44 символов, заканчивающийся на '='"; bad=1; }
    printf '%s' "${WG_PUBLIC_KEY:-}"  | grep -Eq "$RE_KEY" || { err "peer public key: тот же формат"; bad=1; }
    if [ -n "${WG_PRESHARED_KEY:-}" ]; then
        printf '%s' "$WG_PRESHARED_KEY" | grep -Eq "$RE_KEY" || { err "preshared key: тот же формат"; bad=1; }
    fi
    printf '%s' "${WG_IP:-}" | grep -Eq "$RE_CIDR" || { err "адрес интерфейса: нужен вид 10.8.0.3/24"; bad=1; }
    [ -n "${WG_ENDPOINT:-}" ] || { err "endpoint: пусто"; bad=1; }
    case "${WG_ENDPOINT:-}" in
        *[!A-Za-z0-9.:_-]*) err "endpoint: недопустимые символы"; bad=1 ;;
    esac
    printf '%s' "$PORT" | grep -Eq '^[0-9]+$' || { err "порт: не число"; bad=1; }
    [ "$PORT" -ge 1 ] 2>/dev/null && [ "$PORT" -le 65535 ] 2>/dev/null || { err "порт: вне диапазона 1..65535"; bad=1; }
    [ "$bad" -eq 0 ] || exit 1
}

# ---------- ввод ----------
ask_values() {
    head_ "Параметры учётки WireGuard"
    printf '  private key (из [Interface]): '
    read -r WG_PRIVATE_KEY
    while :; do
        printf '  адрес интерфейса, вид 10.8.0.3/24 (из [Interface]): '
        read -r WG_IP
        printf '%s' "$WG_IP" | grep -Eq "$RE_CIDR" && break
        err "неверный формат"
    done
    printf '  peer public key (из [Peer]): '
    read -r WG_PUBLIC_KEY
    printf '  preshared key (если нет — Enter): '
    read -r WG_PRESHARED_KEY
    printf '  endpoint host (домен или IP, из [Peer]): '
    read -r WG_ENDPOINT
    printf '  endpoint port [%s]: ' "$PORT"
    read -r p
    [ -n "$p" ] && PORT="$p"
}

# ---------- показ текущей учётки ----------
show_current() {
    head_ "Текущая учётка ($IFC)"
    pk=$(uci -q get "network.$IFC.private_key" 2>/dev/null || true)
    ip=$(uci -q get "network.$IFC.addresses" 2>/dev/null || true)
    pub=$(uci -q get "network.@${PEER_SECTION}[0].public_key" 2>/dev/null || true)
    ep=$(uci -q get "network.@${PEER_SECTION}[0].endpoint_host" 2>/dev/null || true)
    eprt=$(uci -q get "network.@${PEER_SECTION}[0].endpoint_port" 2>/dev/null || true)
    psk=$(uci -q get "network.@${PEER_SECTION}[0].preshared_key" 2>/dev/null || true)
    pk_m=$(mask "${pk:-}")
    pub_m=$(mask "${pub:-}")
    if [ -n "${psk:-}" ]; then psk_m="задан"; else psk_m="нет"; fi
    say "  интерфейс:      $IFC  адрес: ${ip:-нет}"
    say "  private key:    $pk_m"
    say "  peer:           $pub_m"
    say "  endpoint:       ${ep:-нет}:${eprt:-?}"
    say "  preshared key:  $psk_m"
    if command -v wg >/dev/null 2>&1 && [ -n "${pk:-}" ]; then
        ourpub=$(printf '%s' "$pk" | wg pubkey 2>/dev/null) || ourpub="не удалось посчитать"
        say "  наш public key: $ourpub"
    fi
    say ""
    say "  живые хендшейки (wg show $IFC):"
    if command -v wg >/dev/null 2>&1; then
        wg show "$IFC" 2>/dev/null | sed 's/^/    /' || say "    интерфейс не поднят"
    else
        say "    нет wireguard-tools"
    fi
    exit 0
}

# ---------- запись ----------
apply_config() {
    BACKUP=/etc/config/network.bak.$(date +%Y%m%d-%H%M%S)
    if [ "$DRY" = "1" ]; then
        say "  (dry-run) бэкап: $BACKUP"
    else
        cp -f /etc/config/network "$BACKUP" && ok "бэкап: $BACKUP"
    fi

    u() {
        if [ "$DRY" = "1" ]; then
            case "$1" in
                *private_key=*|*preshared_key=*) say "    (dry-run) uci set ${1%%=*}=<скрыто>" ;;
                *) say "    (dry-run) uci set $*" ;;
            esac
        else
            uci set "$@"
        fi
    }

    head_ "Запись конфигурации"
    u "network.$IFC=interface"
    u "network.$IFC.proto=wireguard"
    u "network.$IFC.private_key=$WG_PRIVATE_KEY"
    u "network.$IFC.listen_port=51820"
    u "network.$IFC.addresses=$WG_IP"

    if [ "$DRY" = "1" ]; then
        say "    (dry-run) проверка наличия секции @${PEER_SECTION}[0]"
    elif ! uci -q show network | grep -q "=${PEER_SECTION}"; then
        uci add network "$PEER_SECTION"
    fi

    u "network.@${PEER_SECTION}[0]=${PEER_SECTION}"
    u "network.@${PEER_SECTION}[0].name=$PEER_NAME"
    u "network.@${PEER_SECTION}[0].public_key=$WG_PUBLIC_KEY"
    u "network.@${PEER_SECTION}[0].preshared_key=$WG_PRESHARED_KEY"
    u "network.@${PEER_SECTION}[0].route_allowed_ips=0"
    u "network.@${PEER_SECTION}[0].persistent_keepalive=25"
    u "network.@${PEER_SECTION}[0].endpoint_host=$WG_ENDPOINT"
    u "network.@${PEER_SECTION}[0].allowed_ips=0.0.0.0/0"
    u "network.@${PEER_SECTION}[0].endpoint_port=$PORT"

    if [ "$DRY" = "1" ]; then
        say "    (dry-run) uci commit network"
        say ""
        say "Итог (что было бы записано):"
        pk_m=$(mask "$WG_PRIVATE_KEY")
        pub_m=$(mask "$WG_PUBLIC_KEY")
        if [ -n "${WG_PRESHARED_KEY:-}" ]; then psk_m=$(mask "$WG_PRESHARED_KEY"); else psk_m="нет"; fi
        say "  private key: $pk_m"
        say "  адрес:       $WG_IP"
        say "  peer:        $pub_m"
        say "  psk:         $psk_m"
        say "  endpoint:    $WG_ENDPOINT:$PORT"
        return 0
    fi

    uci commit network
    ok "uci commit network"

    if [ -n "${WG_PRIVATE_KEY:-}" ] && command -v wg >/dev/null 2>&1; then
        ourpub=$(printf '%s' "$WG_PRIVATE_KEY" | wg pubkey 2>/dev/null) || ourpub="не удалось посчитать"
        say "  наш public key: $ourpub"
    fi
}

restart_tunnel() {
    [ "$NO_APPLY" = "1" ] && { warn "применение пропущено (--no-apply)"; return 0; }
    head_ "Применение"
    if [ "$DRY" = "1" ]; then
        say "  (dry-run) /etc/init.d/network reload && ifup $IFC"
        return 0
    fi
    /etc/init.d/network reload >/dev/null 2>&1
    sleep 2
    ifup "$IFC" 2>/dev/null || true
    ok "интерфейс $IFC перезапущен"
}

verify() {
    [ "$NO_APPLY" = "1" ] && return 0
    [ "$DRY" = "1" ] && return 0
    head_ "Проверка"
    if ! command -v wg >/dev/null 2>&1; then
        warn "wireguard-tools нет — проверка хендшейка невозможна"
        return 0
    fi
    i=0
    hs=''
    while [ "$i" -lt "$HANDSHAKE_WAIT" ]; do
        hs=$(wg show "$IFC" latest-handshakes 2>/dev/null | awk '{print $2}' | head -1)
        [ -n "$hs" ] && [ "$hs" != "0" ] && break
        i=$((i+1))
        sleep 1
    done
    if [ -n "$hs" ] && [ "$hs" != "0" ]; then
        now=$(date +%s)
        age=$((now - hs))
        ok "хендшейк есть, ${age}s назад"
        wg show "$IFC" | sed 's/^/    /'
    else
        err "хендшейка нет за ${HANDSHAKE_WAIT}s"
        say "    что проверить:"
        say "      1) endpoint доступен изнутри: nslookup $WG_ENDPOINT; ip route get $WG_ENDPOINT"
        say "      2) публичный ключ на сервере совпадает с нашим (см. выше)"
        say "      3) UDP $PORT не режется двойным NAT: wg show $IFC transfer"
        say "      4) на сервере этот peer разрешён (AllowedIPs = ваш адрес $WG_IP)"
    fi
}

# ---------- ход выполнения ----------
case "$MODE" in
    show) show_current ;;
    from) parse_conf "$FROM_FILE" ;;
    noask) : ;;
    ask) ask_values ;;
esac

[ "$MODE" = 'show' ] || {
    head_ "Проверка параметров"
    check_values
    ok "формат ключей, адреса и порта корректен"
    apply_config
    restart_tunnel
    verify
    say ""
    if [ "$DRY" != "1" ]; then
        say "Готово. Откат: cp $BACKUP /etc/config/network && /etc/init.d/network reload"
    fi
}
