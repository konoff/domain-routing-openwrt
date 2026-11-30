#!/bin/sh
# adopt-v4.sh - приводит уже настроенный роутер к состоянию "как будто его настроили
# установщиком v4", ничего не сбрасывая и не переустанавливая.
#
# Что делает: проверяет каждый компонент схемы точечной маршрутизации, создаёт только
# отсутствующее, ставит актуальный /etc/init.d/getdomains (v4) с текущими адресами списков,
# затем пересобирает nft-сет и показывает отчёт check.
#
# Чего НЕ делает: не трогает network.wg0/awg0, зоны и forwardings, DNS-резолвер,
# не меняет списки и не сбрасывает конфиг. Установленный туннель остаётся как есть.
#
# Запуск:  sh /tmp/adopt-v4.sh            # применить
#          DRY=1 sh /tmp/adopt-v4.sh      # только отчёт, без единого изменения

set -u

SRC_URL=${SRC_URL:-https://raw.githubusercontent.com/konoff/domain-routing-openwrt/master/getdomains.init}
TARGET=${TARGET:-/etc/init.d/getdomains}
STORE_DIR=/etc/getdomains
IPS_FILE=/etc/vpn-ips.lst
HOTPLUG=/etc/hotplug.d/iface/30-vpnroute
WORK=${WORK:-/tmp}
DRY=${DRY:-0}
WANT_VER=${WANT_VER:-4.2}
TS=$(date +%Y%m%d-%H%M%S)
CHANGED=0

say()  { printf '%s\n' "$*"; }
ok()   { printf '  \033[32m✓\033[0m %s\n' "$*"; }
new()  { printf '  \033[33m+\033[0m %s\n' "$*"; CHANGED=$((CHANGED+1)); }
bad()  { printf '  \033[31m✗\033[0m %s\n' "$*"; }
head_() { printf '\n\033[36m%s\033[0m\n' "$*"; }

# выполнить действие только если не DRY
do_() {
    if [ "$DRY" = "1" ]; then
        say "      (dry-run, изменения не применены)"
        return 0
    fi
    "$@"
}

uci_() {
    if [ "$DRY" = "1" ]; then
        say "      (dry-run) uci $*"
        return 0
    fi
    uci "$@"
}

backup() {
    f="$1"
    [ -f "$f" ] || return 0
    if [ "$DRY" = "1" ]; then
        say "      (dry-run) бэкап $f"
        return 0
    fi
    cp -f "$f" "$f.bak.$TS" && say "      бэкап: $f.bak.$TS"
}

# ---------- окружение ----------
head_ "Окружение"
say "  модель:  $(cat /tmp/sysinfo/model 2>/dev/null)"
say "  версия:  $(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-OpenWrt}")"
if ! command -v curl >/dev/null 2>&1; then
    bad "нет curl - без него скрипт не сможет обновлять списки"
    exit 1
fi
ok "curl: $(command -v curl)"
[ "$DRY" = "1" ] && say "  режим: DRY (только отчёт)"

# ---------- 1. каталог и файлы ----------
head_ "Файлы"
if [ -d "$STORE_DIR" ]; then
    ok "$STORE_DIR существует"
else
    new "создаю $STORE_DIR"
    do_ mkdir -p "$STORE_DIR"
fi

if [ -f "$IPS_FILE" ]; then
    ok "$IPS_FILE ($(grep -cE '^([0-9]{1,3}\.){3}' "$IPS_FILE" 2>/dev/null) адресов)"
else
    new "создаю пустой $IPS_FILE"
    do_ : > "$IPS_FILE"
fi

if [ -f "$STORE_DIR/domains.lst" ]; then
    ok "авторитетная копия доменов: $(grep -c '' "$STORE_DIR/domains.lst") строк"
else
    new "авторитетной копии нет - появится при первом запуске getdomains"
fi

# ---------- 2. firewall: ipset и правило метки ----------
head_ "Схема firewall"
IPSET_IDX=$(uci show firewall 2>/dev/null | sed -n "s/^firewall\.@ipset\[\([0-9]*\)\]\.name='vpn_domains'$/\1/p" | head -n 1)
if [ -n "$IPSET_IDX" ]; then
    ok "ipset vpn_domains существует (@ipset[$IPSET_IDX])"
    cur=$(uci get "firewall.@ipset[$IPSET_IDX].loadfile" 2>/dev/null || true)
    if [ "$cur" = "$IPS_FILE" ]; then
        ok "loadfile = $IPS_FILE"
    else
        new "loadfile: ${cur:-<пусто>} -> $IPS_FILE"
        backup /etc/config/firewall
        uci_ set "firewall.@ipset[$IPSET_IDX].loadfile=$IPS_FILE"
        [ "$DRY" = "1" ] || uci commit firewall
    fi
else
    new "создаю ipset vpn_domains (match=dst_net)"
    backup /etc/config/firewall
    uci_ add firewall ipset
    uci_ set firewall.@ipset[-1].name='vpn_domains'
    uci_ set firewall.@ipset[-1].match='dst_net'
    uci_ set "firewall.@ipset[-1].loadfile=$IPS_FILE"
    [ "$DRY" = "1" ] || uci commit firewall
fi

RULE_IDX=$(uci show firewall 2>/dev/null | sed -n "s/^firewall\.@rule\[\([0-9]*\)\]\.name='mark_domains'$/\1/p" | head -n 1)
if [ -n "$RULE_IDX" ]; then
    ok "правило mark_domains существует (@rule[$RULE_IDX])"
    r_ipset=$(uci get "firewall.@rule[$RULE_IDX].ipset" 2>/dev/null || true)
    r_mark=$(uci get "firewall.@rule[$RULE_IDX].set_mark" 2>/dev/null || true)
    r_target=$(uci get "firewall.@rule[$RULE_IDX].target" 2>/dev/null || true)
    if [ "$r_ipset" = "vpn_domains" ] && [ "$r_mark" = "0x1" ] && [ "$r_target" = "MARK" ]; then
        ok "параметры метки верные (vpn_domains -> MARK 0x1)"
    else
        new "правлю параметры правила: ipset=$r_ipset set_mark=$r_mark target=$r_target"
        backup /etc/config/firewall
        uci_ set "firewall.@rule[$RULE_IDX].ipset='vpn_domains'"
        uci_ set "firewall.@rule[$RULE_IDX].set_mark='0x1'"
        uci_ set "firewall.@rule[$RULE_IDX].target='MARK'"
        uci_ set "firewall.@rule[$RULE_IDX].src='lan'"
        uci_ set "firewall.@rule[$RULE_IDX].family='ipv4'"
        [ "$DRY" = "1" ] || uci commit firewall
    fi
else
    new "создаю правило mark_domains"
    backup /etc/config/firewall
    uci_ add firewall rule
    uci_ set firewall.@rule[-1]=rule
    uci_ set firewall.@rule[-1].name='mark_domains'
    uci_ set firewall.@rule[-1].src='lan'
    uci_ set firewall.@rule[-1].dest='*'
    uci_ set firewall.@rule[-1].proto='all'
    uci_ set firewall.@rule[-1].ipset='vpn_domains'
    uci_ set firewall.@rule[-1].set_mark='0x1'
    uci_ set firewall.@rule[-1].target='MARK'
    uci_ set firewall.@rule[-1].family='ipv4'
    [ "$DRY" = "1" ] || uci commit firewall
fi

if nft list set inet fw4 vpn_domains >/dev/null 2>&1; then
    cnt=$(nft list set inet fw4 vpn_domains | sed -n '/elements = {/,$p' | sed 's/.*elements = {//' | tr ',' '\n' | grep -cE '[0-9a-fA-F:]')
    ok "сет в живом ruleset есть: $cnt элементов"
else
    bad "сета vpn_domains нет в ruleset (нужен fw4 reload) - сделаю в конце"
fi

# ---------- 3. маршрутная политика ----------
head_ "Политика маршрутизации"
if grep -q '^99 vpn$' /etc/iproute2/rt_tables 2>/dev/null; then
    ok "таблица vpn в rt_tables"
else
    new "добавляю '99 vpn' в rt_tables"
    do_ sh -c "echo '99 vpn' >> /etc/iproute2/rt_tables"
fi

if uci show network 2>/dev/null | grep -q "name='mark0x1'"; then
    ok "правило fwmark 0x1 -> table vpn"
else
    new "создаю правило mark0x1 (priority 100, lookup vpn)"
    backup /etc/config/network
    uci_ add network rule
    uci_ set network.@rule[-1].name='mark0x1'
    uci_ set network.@rule[-1].mark='0x1'
    uci_ set network.@rule[-1].priority='100'
    uci_ set network.@rule[-1].lookup='vpn'
    [ "$DRY" = "1" ] || uci commit network
fi

if [ -f "$HOTPLUG" ]; then
    ok "hotplug $HOTPLUG: $(sed -n 's/^ip route add table vpn default dev //p' "$HOTPLUG" | head -1)"
else
    bad "нет $HOTPLUG - маршрут в таблицу vpn не появится после перезагрузки"
    say "      создайте вручную: ip route add table vpn default dev <wg0|awg0|tun0>"
fi

# ---------- 4. автозапуск и cron ----------
head_ "Автозапуск и cron"
if [ -L /etc/rc.d/S99getdomains ] || [ -L /etc/rc.d/S20getdomains ]; then
    ok "автозапуск включён"
else
    new "включаю автозапуск"
    do_ /etc/init.d/getdomains enable
fi

if crontab -l 2>/dev/null | grep -q '/etc/init.d/getdomains'; then
    ok "cron: $(crontab -l 2>/dev/null | grep '/etc/init.d/getdomains' | head -1)"
else
    new "добавляю cron-строку 0 */2 * * *"
    if [ "$DRY" = "1" ]; then
        say "      (dry-run) crontab не изменён"
    else
        crontab -l 2>/dev/null | { cat; echo '0 */2 * * * /etc/init.d/getdomains start'; } | crontab -
        /etc/init.d/cron restart
    fi
fi

# ---------- 5. скрипт getdomains ----------
head_ "Скрипт /etc/init.d/getdomains"
if [ ! -f "$TARGET" ]; then
    bad "$TARGET отсутствует - это не «донастройка», а установка. Запустите установщик v4"
    exit 1
fi

OLD_DOMAINS=$(sed -n 's/^DOMAINS=//p' "$TARGET" | tail -n 1)
OLD_IPS=$(sed -n 's/^IPS_LIST=//p' "$TARGET" | tail -n 1)
say "  DOMAINS = ${OLD_DOMAINS:-<пусто>}"
say "  IPS_LIST = ${OLD_IPS:-<пусто>}"

INST_VER=$(sed -n 's/^SCRIPT_VERSION=//p' "$TARGET" | tail -n 1)
if [ "$INST_VER" = "$WANT_VER" ]; then
    ok "версия $INST_VER - актуальная"
else
    new "версия ${INST_VER:-<без версии>} -> $WANT_VER"
    if [ "$DRY" = "1" ]; then
        say "      (dry-run) скачал бы $SRC_URL и заменил $TARGET"
    else
        [ -n "$OLD_DOMAINS" ] || [ -n "$OLD_IPS" ] || { bad "в $TARGET нет DOMAINS=/IPS_LIST= - обновляйте установщиком"; exit 1; }
        TMP="$WORK/getdomains.new.$$"
        curl -sSf -L -m 30 "$SRC_URL" -o "$TMP" || { bad "не удалось скачать $SRC_URL"; exit 1; }
        [ "$(wc -c < "$TMP")" -gt 3000 ] || { bad "файл подозрительно мал"; rm -f "$TMP"; exit 1; }
        grep -q '^START=99' "$TMP" || { bad "это не init-скрипт getdomains"; rm -f "$TMP"; exit 1; }
        awk -v d="$OLD_DOMAINS" -v i="$OLD_IPS" '{ gsub(/__DOMAINS__/, d); gsub(/__IPS_LIST__/, i); print }' "$TMP" > "$TMP.final"
        if ! sh -n "$TMP.final"; then
            bad "синтаксическая ошибка в скачанном файле, изменения не применены"
            rm -f "$TMP" "$TMP.final"
            exit 1
        fi
        backup "$TARGET"
        mv -f "$TMP.final" "$TARGET" && chmod +x "$TARGET"
        rm -f "$TMP"
        ok "установлен v4: $TARGET"
        CHANGED=$((CHANGED+1))
    fi
fi

# ---------- 6. привести состояние в соответствие ----------
head_ "Приведение состояния"
if [ "$DRY" = "1" ]; then
    say "  (dry-run) здесь был бы запуск: $TARGET start   # пересборка сета + прогрев доменов"
    say "  (dry-run) затем: $TARGET check"
else
    say "  запускаю $TARGET start (пересборка сета и прогрев доменов)"
    "$TARGET" start
    say ""
    say "  проверка соответствия:"
    if "$TARGET" check; then
        ok "check: расхождений нет (код 0)"
    else
        bad "check вернул ошибку - смотрите лог выше"
    fi
fi

# ---------- итог ----------
head_ "Итог"
if [ "$CHANGED" -eq 0 ]; then
    say "  изменений не потребовалось - роутер уже в состоянии v4"
else
    say "  изменений внесено: $CHANGED"
fi
[ "$DRY" = "1" ] && say "  режим dry-run: ничего не изменено, повторите без DRY=1"
say ""
say "Проверить вручную:"
say "  /etc/init.d/getdomains check"
say "  /etc/init.d/getdomains showlog"
say "  nft list set inet fw4 vpn_domains | head"
