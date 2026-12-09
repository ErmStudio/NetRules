#!/bin/sh
PATH=/opt/bin:/opt/sbin:/bin:/sbin:/usr/bin:/usr/sbin
BASE=/opt/etc/mihomo
LOG=/opt/var/log/mihomo-update.log
STATUS=$BASE/last_update.txt
URL=$(cat $BASE/sub.url 2>/dev/null)

# без этого при ручном запуске (не из S97) MIHOMO_SECRET пустой,
# перезагрузка конфига молча получает 401 и скрипт рапортует успех
[ -f $BASE/ui.conf ] && . $BASE/ui.conf

now() { date "+%Y-%m-%d %H:%M"; }
fail() { echo "FAIL|$(now)|$1" > $STATUS; echo "$(now) FAIL: $1" >> $LOG; exit 1; }

[ -z "$URL" ] && fail "нет sub.url"

echo "=== $(date '+%Y-%m-%d %H:%M:%S') update start ===" >> $LOG
/opt/bin/wget -q -U "mihomo/1.19.33" -O "$BASE/sub.json" "$URL" || fail "не скачалась подписка"
echo "downloaded $(wc -c < $BASE/sub.json) bytes" >> $LOG

# Measure primary-node egress in an isolated temporary Mihomo. A failed scan
# keeps the previous verified map and does not switch live traffic groups.
GEO_OUT=$(/opt/bin/python3 "$BASE/claude_geo_check.py" 2>&1)
GEO_RC=$?
echo "$GEO_OUT" >> "$LOG"
[ "$GEO_RC" -eq 0 ] || echo "Claude geo scan inconclusive; keeping previous verified map" >> "$LOG"

OUT=$(/opt/bin/python3 "$BASE/update.py" 2>&1)
echo "$OUT" >> $LOG
NODES=$(printf "%s\n" "$OUT" | grep "^ok, nodes=" | tail -1)
echo "$NODES" | grep -q '^ok, nodes=' || fail "конвертация не удалась"
CNT=$(echo "$NODES" | sed 's/.*nodes=//')
# горячая перезагрузка конфига (без разрыва соединений)
RELOAD_CODE=$(/opt/bin/curl -s -o /dev/null --max-time 20 -w '%{http_code}' -X PUT -H "Authorization: Bearer $MIHOMO_SECRET" \
  -H "Content-Type: application/json" -d "{\"path\":\"/opt/etc/mihomo/config.yaml\"}" \
  "http://127.0.0.1:9090/configs?force=false" 2>/dev/null)
case "$RELOAD_CODE" in 2*) ;; *)
  if [ "$RELOAD_CODE" = "000" ] && ! netstat -ltn 2>/dev/null | grep -q ":7892"; then
    echo "Mihomo не запущен; новый конфиг останется для запуска службы" >> "$LOG"
  else
    [ ! -f "$BASE/config.yaml.bak" ] || cp -p "$BASE/config.yaml.bak" "$BASE/config.yaml"
    fail "mihomo не принял конфиг (HTTP $RELOAD_CODE); восстановлен прежний конфиг"
  fi ;;
esac
sleep 2

# после перезагрузки конфига mihomo может восстановить в PROXY мёртвый узел
/bin/sh /opt/etc/mihomo/ensure_pin.sh
if netstat -ltn 2>/dev/null | grep -q ":7892"; then
  echo "OK|$(now)|$CNT" > $STATUS
  echo "=== $(date '+%Y-%m-%d %H:%M:%S') update done, nodes=$CNT ===" >> $LOG
  ( sleep 2; /opt/etc/mihomo/fullcheck.sh >/dev/null 2>&1 & ) &
else
  echo "mihomo не поднялся, откатываю конфиг" >> $LOG
  cp -f $BASE/config.yaml.bak $BASE/config.yaml
  /opt/etc/init.d/S99mihomo restart >> $LOG 2>&1
  sleep 3
  if netstat -ltn 2>/dev/null | grep -q ":7892"; then
    fail "новый конфиг не заработал, откатился на предыдущий"
  else
    fail "mihomo не поднимается и после отката"
  fi
fi

# ротация лога: держим последние 60 строк
if [ "$(wc -l < $LOG)" -gt 200 ]; then
  tail -n 60 $LOG > $LOG.tmp && mv $LOG.tmp $LOG
fi
