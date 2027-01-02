#!/bin/sh
# Watchdog mihomo: проверяет реальную работоспособность через прокси-порт.
# Больше не дёргает тест всей группы (227 узлов) и не снимает правила.
PATH=/opt/bin:/opt/sbin:/bin:/sbin:/usr/bin:/usr/sbin
export PATH
[ -f /opt/etc/mihomo/ui.conf ] && . /opt/etc/mihomo/ui.conf
SECRET="${MIHOMO_SECRET:-change-me}"
AUTH="Authorization: Bearer $SECRET"
API="${MIHOMO_API:-http://127.0.0.1:9090}"
LOG=/opt/var/log/mihomo-watchdog.log
PIDF=/opt/var/run/mihomo-watchdog.pid
NETFILTER_LOG=/opt/var/log/mihomo-netfilter.log

if [ -f "$PIDF" ] && kill -0 "$(cat $PIDF 2>/dev/null)" 2>/dev/null; then
  echo "watchdog already running"
  exit 0
fi
echo $$ > $PIDF

fails=0
pinfails=0
restarts=0
soft=0
window=$(date +%s)
tailscale_retry_after=0
tailscale_wait_logged=0
rules_wait_logged=0

say() { echo "$(date '+%F %T') $1" >> $LOG; }
notified_at=0
notify_once() {
  now=$(date +%s)
  if [ $((now - notified_at)) -ge 1800 ]; then
    notified_at=$now
    /bin/sh /opt/etc/mihomo/notify.sh "$1" >/dev/null 2>&1 &
  fi
}
# Уведомление о стране выхода: не чаще раза в N секунд (по умолчанию 10 минут),
# чтобы затянувшийся подбор узла не превратился в спам в Telegram.
geo_notified_at=0
notify_geo() {
  now=$(date +%s)
  gap=${2:-600}
  if [ $((now - geo_notified_at)) -ge "$gap" ]; then
    geo_notified_at=$now
    /bin/sh /opt/etc/mihomo/notify.sh "$1" >/dev/null 2>&1 &
  fi
}

snapshot_netfilter() {
  {
    echo "===== $(date '+%F %T') ====="
    echo "[filter/FORWARD]"
    iptables -S FORWARD 2>&1
    echo "[filter/ts-forward]"
    iptables -S ts-forward 2>&1
    echo "[filter/INPUT]"
    iptables -S INPUT 2>&1
    echo "[filter/ts-input]"
    iptables -S ts-input 2>&1
    echo "[nat/PREROUTING]"
    iptables -t nat -S PREROUTING 2>&1
    echo "[nat/MH_REDIR]"
    iptables -t nat -S MH_REDIR 2>&1
    echo "[nat/POSTROUTING]"
    iptables -t nat -S POSTROUTING 2>&1
    echo "[nat/ts-postrouting]"
    iptables -t nat -S ts-postrouting 2>&1
    echo "[mangle/PREROUTING]"
    iptables -t mangle -S PREROUTING 2>&1
    echo "[mangle/MH_MARK]"
    iptables -t mangle -S MH_MARK 2>&1
  } >> "$NETFILTER_LOG"
}

redir_ok() {
  iptables -t nat -S MH_REDIR 2>/dev/null | grep -q -- "REDIRECT --to-ports 7892"
}

mark_ok() {
  iptables -t mangle -S PREROUTING 2>/dev/null | grep -q -- "-j MH_MARK" &&
    iptables -t mangle -S MH_MARK 2>/dev/null | grep -q -- "-j MARK"
}

tailscale_firewall_ok() {
  [ -f /opt/etc/mihomo/tailscale.disabled ] && return 0
  [ -f /opt/var/run/tailscale.transition ] && return 0
  ip link show tailscale0 >/dev/null 2>&1 || return 0
  iptables -S INPUT 2>/dev/null | grep -q -- "-j ts-input" &&
    iptables -S ts-input 2>/dev/null | grep -q -- "-i tailscale0 -j ACCEPT" &&
    iptables -S FORWARD 2>/dev/null | grep -q -- "-j ts-forward" &&
    iptables -S ts-forward 2>/dev/null | grep -q -- "-i tailscale0" &&
    iptables -t nat -S POSTROUTING 2>/dev/null | grep -q -- "-j ts-postrouting" &&
    iptables -t nat -S ts-postrouting 2>/dev/null | grep -q -- "MASQUERADE"
}

firewall_tables_ready() {
  iptables -S INPUT >/dev/null 2>&1 &&
    iptables -S FORWARD >/dev/null 2>&1 &&
    iptables -t nat -S POSTROUTING >/dev/null 2>&1 &&
    iptables -t mangle -S PREROUTING >/dev/null 2>&1
}

probe() {
  # Ask Mihomo to test the currently selected PROXY group member directly.
  # A normal curl to gstatic follows the DIRECT rule and does not test proxy health.
  R=$(/opt/bin/curl -s --max-time 8 -H "$AUTH" \
      "$API/proxies/PROXY/delay?url=http%3A%2F%2Fwww.gstatic.com%2Fgenerate_204&timeout=5000" 2>/dev/null)
  D=$(printf '%s' "$R" | sed -n 's/.*"delay":[[:space:]]*\([0-9][0-9]*\).*/\1/p')
  [ -n "$D" ] && [ "$D" -gt 0 ]
}

set_proxy() {
  /opt/bin/curl -s -o /dev/null --max-time 8 -X PUT -H "$AUTH" \
    -H "Content-Type: application/json" -d "{\"name\":\"$1\"}" "$API/proxies/PROXY" 2>/dev/null
}
set_auto() {
  if [ -f /opt/var/run/itx.pid ] && kill -0 "$(cat /opt/var/run/itx.pid 2>/dev/null)" 2>/dev/null; then
    set_proxy "ITX"
    say "основная подписка не отвечает — переключил на ITX"
    echo ITX
  else
    set_proxy "AUTO"
    echo AUTO
  fi
}

now_node() {
  /opt/bin/curl -s --max-time 5 -H "$AUTH" "$API/proxies/PROXY" 2>/dev/null \
    | sed -n 's/.*"now":"\([^"]*\)".*/\1/p'
}

while true; do
  if ! netstat -ltn 2>/dev/null | grep -q ":7892"; then
    say "порт 7892 закрыт — поднимаю mihomo"
    /opt/etc/init.d/S99mihomo start >> $LOG 2>&1
    sleep 10
    continue
  fi

  # Keenetic can rebuild netfilter tables; snapshot before restoring custom rules.
  if ! redir_ok || ! mark_ok; then
    if ! firewall_tables_ready; then
      if [ "$rules_wait_logged" = "0" ]; then
        say "iptables занят или таблицы перестраиваются — жду перед восстановлением правил NetRules"
        rules_wait_logged=1
      fi
    else
      rules_wait_logged=0
      snapshot_netfilter
      REDIR_STATE=ok; redir_ok || REDIR_STATE=missing
      MARK_STATE=ok; mark_ok || MARK_STATE=missing
      say "правила NetRules в nat/mangle пропали (REDIRECT=$REDIR_STATE, MH_MARK=$MARK_STATE) — восстанавливаю"
      /bin/sh /opt/etc/mihomo/rules.sh apply >> $LOG 2>&1
      sleep 1
      if redir_ok && mark_ok; then
        say "правила NetRules в nat/mangle восстановлены"
        # Keenetic сносит mangle-цепочку на каждом продлении DHCP по внешнему интерфейсу
        # (раз в 30 минут), при этом REDIRECT в nat остаётся и прокси работает. О таких
        # пропажах только пишем в журнал. Успешное восстановление в Telegram тоже не
        # шлём: это рутина (несколько раз в сутки), уведомление — только о сбое.
      else
        say "не удалось восстановить все правила NetRules"
        notify_once "NetRules: не удалось восстановить правила firewall (см. журнал)"
      fi
    fi
  fi

  # NDMS may also remove Tailscale's forwarding/NAT hooks; restarting only
  # tailscaled makes it recreate its own chains from the saved preferences.
  if ! tailscale_firewall_ok; then
    now=$(date +%s)
    if ! firewall_tables_ready; then
      if [ "$tailscale_wait_logged" = "0" ]; then
        say "iptables занят или таблицы перестраиваются — жду перед проверкой Tailscale"
        tailscale_wait_logged=1
      fi
    elif [ "$now" -lt "$tailscale_retry_after" ]; then
      :
    else
      tailscale_wait_logged=0
      snapshot_netfilter
      say "правила firewall Tailscale пропали — перезапускаю tailscaled"
      /opt/etc/init.d/S52tailscale restart >> $LOG 2>&1
      tailscale_retry_after=$((now + 30))
      sleep 2
      if tailscale_firewall_ok; then
        say "правила firewall Tailscale восстановлены"
      else
        say "правила firewall Tailscale пока не восстановлены; следующая попытка не раньше чем через 30 секунд"
        notify_once "NetRules: firewall Tailscale восстановить не удалось (см. журнал)"
      fi
    fi
  fi

  # возвращаем сохранённый узел ITX
  if [ -f /opt/var/run/itx.pid ] && kill -0 "$(cat /opt/var/run/itx.pid 2>/dev/null)" 2>/dev/null; then
    PIN=""
    . /opt/etc/mihomo/ui.conf 2>/dev/null
    PIN="${ITX_PIN:-}"
    if [ -n "$PIN" ]; then
      ITXJSON=$(/opt/bin/curl -s --max-time 5 -H "$AUTH" "$API/proxies/ITX" 2>/dev/null)
      CUR=$(printf '%s' "$ITXJSON" | sed -n 's/.*"now":"\([^"]*\)".*/\1/p')
      ALL=$(printf '%s' "$ITXJSON" | sed -n 's/.*"all":\[\([^]]*\)\].*/\1/p' | tr ',' '\n' | tr -d '"')
      # Имена узлов содержат задержку и меняются при каждом обновлении подписки
      # («ITX-08 DE 89ms» → «ITX-08 PL 77ms»). Ищем тот же узел по номеру.
      NEWPIN=""
      case "$ALL" in
        *"$PIN"*) NEWPIN="$PIN" ;;
        *)
          PREFIX=$(printf '%s' "$PIN" | awk '{print $1}')
          [ -n "$PREFIX" ] && NEWPIN=$(printf '%s\n' "$ALL" | grep -m1 "^$PREFIX ")
          ;;
      esac
      if [ -z "$NEWPIN" ]; then
        say "закреплённый узел $PIN исчез из подписки — снимаю закрепление, остаётся AUTO"
        sed -i "s|^ITX_PIN=.*|ITX_PIN=\"\"|" /opt/etc/mihomo/ui.conf
      else
        if [ "$NEWPIN" != "$PIN" ]; then
          say "узел $PIN переименован в подписке — закрепляю $NEWPIN"
          sed -i "s|^ITX_PIN=.*|ITX_PIN=\"$NEWPIN\"|" /opt/etc/mihomo/ui.conf
        fi
        if [ "$CUR" != "$NEWPIN" ]; then
          /opt/bin/curl -s -o /dev/null --max-time 8 -X PUT -H "$AUTH" \
            -H "Content-Type: application/json" -d "{\"name\":\"$NEWPIN\"}" "$API/proxies/ITX" 2>/dev/null
          say "восстановил узел ITX: $NEWPIN"
        fi
      fi
    fi
  fi

  # раз в 10 минут: выбранный узел ITX не должен быть мёртвым. После обновления
  # подписки узел может остаться в списке провайдера, но не отвечать — тогда GEMINI
  # уходит в fallback (ITXFAST) и может попасть на узел, который Google блокирует.
  # Переключаем ITX на самый быстрый живой по данным провайдера itx.
  if [ ! -f /tmp/mh-itxchk ] || [ "$(date +%s)" -ge "$(cat /tmp/mh-itxchk 2>/dev/null || echo 0)" ]; then
    echo $(( $(date +%s) + 600 )) > /tmp/mh-itxchk
    GUARD=$(/opt/bin/python3 - "$AUTH" "$API" <<'PY'
import json, os, re, subprocess, sys
auth, api = sys.argv[1], sys.argv[2]
base = "/opt/etc/mihomo"
def curl(args):
    return subprocess.run(["/opt/bin/curl", "-s", "--max-time", "8"] + args,
                          capture_output=True, text=True).stdout
try:
    d = json.loads(curl(["-H", auth, api + "/proxies"])).get("proxies", {})
    plist = json.loads(curl(["-H", auth, api + "/providers/proxies/itx"])).get("proxies", [])
except Exception:
    sys.exit(0)
cur = ((d.get("ITX") or {}).get("now") or "")
if not cur:
    sys.exit(0)
best = None
cur_alive = False
for x in plist:
    n = x.get("name") or ""
    if not n:
        continue
    delays = []
    for u in (x.get("extra") or {}).values():
        h = u.get("history") or []
        if h:
            delays.append(h[-1].get("delay", 0) or 0)
    alive = bool(x.get("alive"))
    if n == cur:
        cur_alive = alive
    if alive:
        dly = max(delays) if delays else 1
        if best is None or dly < best[1]:
            best = (n, dly)
if cur_alive:
    sys.exit(0)
if not best or best[0] == cur:
    sys.exit(0)
name = best[0]
curl(["-o", "/dev/null", "-X", "PUT", "-H", auth, "-H", "Content-Type: application/json",
      "-d", json.dumps({"name": name}), api + "/proxies/ITX"])
p = os.path.join(base, "ui.conf")
try:
    s = open(p, encoding="utf-8").read()
except OSError:
    s = ""
if re.search(r'^ITX_PIN=', s, re.M):
    s = re.sub(r'^ITX_PIN=.*$', 'ITX_PIN="%s"' % name, s, count=1, flags=re.M)
else:
    s = s.rstrip("\n") + '\nITX_PIN="%s"\n' % name
open(p, "w", encoding="utf-8").write(s)
print(name)
PY
)
    [ -n "$GUARD" ] && say "выбранный узел ITX не отвечал — переключил на $GUARD"
  fi

  # раз в 10 минут: не остался ли в PROXY мёртвый узел после перезагрузки конфига
  if [ ! -f /tmp/mh-pincheck ] || [ "$(date +%s)" -ge "$(cat /tmp/mh-pincheck 2>/dev/null || echo 0)" ]; then
    echo $(( $(date +%s) + 600 )) > /tmp/mh-pincheck
    /bin/sh /opt/etc/mihomo/ensure_pin.sh
  fi

  # страна выхода: не оставляем узел из RU/BY/KZ (Google считает регион смешанным)
  # ВАЖНО: мерить только тот адрес, который реально идёт через PROXY (правило ifconfig.co).
  # Подписи стран в подписке врут (узел «Германия» может выходить через RU), поэтому
  # geo_check.py меряет реальный выход, запоминает его в node_country.json и при
  # плохой стране сам подбирает проверенный узел (AUTO выбирает по задержке и
  # возвращал тот же RU-узел — отсюда было сообщение каждые 30 минут).
  if [ ! -f /tmp/mh-geochk ] || [ "$(date +%s)" -ge "$(cat /tmp/mh-geochk 2>/dev/null || echo 0)" ]; then
    echo $(( $(date +%s) + 1800 )) > /tmp/mh-geochk
    GEO=$(/opt/bin/python3 /opt/etc/mihomo/geo_check.py 2>/dev/null)
    case "$GEO" in
      "OK|"*)
        GCC=$(printf '%s' "$GEO" | cut -d'|' -f2)
        GNODE=$(printf '%s' "$GEO" | cut -d'|' -f3)
        say "страна выхода туннеля: ${GCC:-?} ($GNODE)"
        ;;
      "SWITCHED|"*)
        GFROM=$(printf '%s' "$GEO" | cut -d'|' -f2)
        GTO=$(printf '%s' "$GEO" | cut -d'|' -f3)
        GNEW=$(printf '%s' "$GEO" | cut -d'|' -f4)
        GBAD=$(printf '%s' "$GEO" | cut -d'|' -f5)
        say "узел $GFROM выходил через $GBAD — переключил на $GTO ($GNEW)"
        notify_geo "NetRules: узел выходил через $GBAD, переключил на $GTO ($GNEW)" 900
        ;;
      "NOGOOD|"*)
        GBAD=$(printf '%s' "$GEO" | cut -d'|' -f2)
        GTRIED=$(printf '%s' "$GEO" | cut -d'|' -f3)
        say "проверенные узлы выходят через $GBAD ($GTRIED шт.) — оставил AUTO, проверю позже"
        notify_geo "NetRules: не нашёл узел с выходом не из RU/BY/KZ — проверю позже" 21600
        ;;
      *)
        say "проверка страны выхода не удалась: ${GEO:-нет ответа}"
        ;;
    esac
  fi

  # не мешаем проверке узлов
  if [ -f /tmp/mh-checking ] || [ -f /tmp/mh-fullcheck ]; then
    sleep 10
    continue
  fi

  if probe; then
    [ "$fails" -gt 0 ] && say "прокси снова отвечает"
    fails=0; soft=0

    # Закреплённый узел отдельно не дёргаем: если пробa через прокси прошла,
    # значит трафик идёт и переключать нечего.
  else
    fails=$((fails+1))
    say "прокси не отвечает ($fails из 6)"

    if [ "$fails" -eq 3 ] && [ "$soft" = "0" ]; then
      TARGET=$(set_auto)
      soft=1
      say "мягкое лечение: переключил PROXY на $TARGET без перезапуска"
      notify_once "NetRules: прокси не отвечает, переключил PROXY на $TARGET"
      say "через минуту перепроверю скорость и закреплю быстрый узел"
      ( sleep 60; /opt/etc/mihomo/fullcheck.sh >/dev/null 2>&1 ) &
      sleep 20
      continue
    fi

    if [ "$fails" -ge 6 ]; then
      now=$(date +%s)
      if [ $((now - window)) -gt 3600 ]; then restarts=0; window=$now; fi
      restarts=$((restarts+1))
      if [ "$restarts" -le 3 ]; then
        say "перезапуск mihomo ($restarts за час)"
        /opt/etc/init.d/S99mihomo restart >> $LOG 2>&1
        sleep 10
      else
        say "перезапусков уже 3 за час — жду, правила НЕ снимаю"
        /bin/sh /opt/etc/mihomo/notify.sh "NetRules: mihomo не отвечает, требуется разбор" >/dev/null 2>&1 &
        sleep 60
        restarts=0; window=$(date +%s)
      fi
      fails=0; soft=0
    fi
  fi

  # Страховка от «слепоты» Gemini-проверок: gemini_state не обновлялся > 45 минут
  # (планировщик tasks.sh мог не сработать) — запускаем gemini_watch вручную,
  # не чаще раза в 15 минут.
  if [ -x /opt/etc/itx/gemini_watch.sh ] && [ -f /opt/etc/itx/gemini_state.txt ]; then
    GST=$(head -n 1 /opt/etc/itx/gemini_state.txt 2>/dev/null | cut -d'|' -f1)
    GSE=$(date -d "$GST" +%s 2>/dev/null || echo 0)
    KICK=$(cat /opt/var/run/gemini_kick_ts 2>/dev/null || echo 0)
    case "$GSE" in ''|*[!0-9]*) GSE=0 ;; esac
    case "$KICK" in ''|*[!0-9]*) KICK=0 ;; esac
    NOWG=$(date +%s)
    if [ "$GSE" -gt 0 ] && [ $((NOWG - GSE)) -gt 2700 ] && [ $((NOWG - KICK)) -gt 900 ]; then
      echo "$NOWG" > /opt/var/run/gemini_kick_ts
      say "gemini_state устарел ($(( (NOWG - GSE) / 60 )) мин) — запускаю gemini_watch"
      ( /opt/etc/itx/gemini_watch.sh >/dev/null 2>&1 & )
    fi
  fi

  if [ "$(wc -l < $LOG 2>/dev/null || echo 0)" -gt 300 ]; then
    tail -n 60 $LOG > $LOG.tmp && mv $LOG.tmp $LOG
  fi
  sleep 15
done
