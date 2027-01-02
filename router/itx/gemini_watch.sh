#!/bin/sh
# Контроль Gemini через ITX: проверяем узел, которым реально идёт группа GEMINI
# (GEMINI → ITX/ITXFAST → узел), и при необходимости переключаем ITX на рабочий.
# Недоступный узел замораживается на 6 часов; перебор — до 5 узлов, начиная с самых
# быстрых по данным ITXFAST.
PATH=/opt/bin:/opt/sbin:/bin:/sbin:/usr/bin:/usr/sbin
export PATH
[ -f /opt/etc/mihomo/ui.conf ] && . /opt/etc/mihomo/ui.conf
S="${MIHOMO_SECRET:-change-me}"
API="${MIHOMO_API:-http://127.0.0.1:9090}"
AUTH="Authorization: Bearer $S"
BASE=/opt/etc/itx
STATE=$BASE/gemini_state.txt
LOG=/opt/var/log/itx.log
FROZEN=$BASE/gemini_frozen.txt
ALERT=$BASE/gemini_alert
NODES=$BASE/nodes.txt
CANDS=/tmp/gw-cands.txt

say() { echo "$(date '+%F %T') $1" >> "$LOG"; }

[ -f /opt/var/run/itx.pid ] && kill -0 "$(cat /opt/var/run/itx.pid 2>/dev/null)" 2>/dev/null || exit 0
[ -f "$NODES" ] || exit 0

port_of() {
  awk -F'|' -v n="$1" '$1==n{print $2; exit}' "$NODES" 2>/dev/null
}

set_itx() {
  /opt/bin/curl -s -o /dev/null --max-time 8 -X PUT -H "$AUTH" \
    -H "Content-Type: application/json" -d "{\"name\":\"$1\"}" "$API/proxies/ITX" 2>/dev/null
  if grep -q '^ITX_PIN=' /opt/etc/mihomo/ui.conf 2>/dev/null; then
    sed -i "s|^ITX_PIN=.*|ITX_PIN=\"$1\"|" /opt/etc/mihomo/ui.conf
  else
    printf '\nITX_PIN="%s"\n' "$1" >> /opt/etc/mihomo/ui.conf
  fi
}

notify_alert() {
  now=$(date +%s)
  last=$(cat "$ALERT" 2>/dev/null || echo 0)
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $((now - last)) -ge 21600 ] || return 0
  echo "$now" > "$ALERT"
  /bin/sh /opt/etc/mihomo/notify.sh "$1" >/dev/null 2>&1 &
}

prune_frozen() {
  now=$(date +%s)
  awk -F'|' -v now="$now" '$2 > now' "$FROZEN" 2>/dev/null > "$FROZEN.tmp" && mv "$FROZEN.tmp" "$FROZEN"
}

# Один вызов: кто сейчас реально обслуживает GEMINI и что знает провайдер ITX
INFO=$(/opt/bin/python3 - "$AUTH" "$API" <<'PY'
import json, subprocess, sys
auth, api = sys.argv[1], sys.argv[2]
def get(path):
    r = subprocess.run(["/opt/bin/curl", "-s", "--max-time", "8", "-H", auth, api + path],
                       capture_output=True, text=True).stdout
    return json.loads(r)
try:
    d = get("/proxies").get("proxies", {})
except Exception:
    sys.exit(0)
def resolve(n, depth=0):
    if depth > 4:
        return ""
    p = d.get(n) or {}
    nxt = p.get("now")
    if nxt and nxt in d:
        return resolve(nxt, depth + 1)
    return nxt or ""
print("CUR=" + resolve("GEMINI"))
print("CHAIN=" + ((d.get("GEMINI") or {}).get("now") or ""))
print("ITXNOW=" + ((d.get("ITX") or {}).get("now") or ""))
rows = []
try:
    for x in (get("/providers/proxies/itx").get("proxies") or []):
        if not x.get("alive"):
            continue
        delays = []
        for u in (x.get("extra") or {}).values():
            h = u.get("history") or []
            if h:
                delays.append(h[-1].get("delay", 0) or 0)
        rows.append((max(delays) if delays else 1, x.get("name") or ""))
except Exception:
    pass
rows.sort()
print("FAST=" + ",".join(n for _, n in rows if n))
PY
)
CUR=$(printf '%s\n' "$INFO" | sed -n 's/^CUR=//p')
CHAIN=$(printf '%s\n' "$INFO" | sed -n 's/^CHAIN=//p')
ITXNOW=$(printf '%s\n' "$INFO" | sed -n 's/^ITXNOW=//p')
FAST=$(printf '%s\n' "$INFO" | sed -n 's/^FAST=//p')

[ -z "$CUR" ] && { say "gemini: не удалось определить текущий узел GEMINI"; exit 0; }

PORT=$(port_of "$CUR")
if [ -n "$PORT" ]; then
  RES=$(/bin/sh /opt/etc/itx/gemini_check.sh "$PORT")
else
  RES="unknown"
fi
say "gemini: GEMINI=$CHAIN, текущий узел $CUR → $RES"
echo "$(date '+%F %T')|$CUR|$RES" > "$STATE"

if [ "$RES" = "available" ] && [ -n "$PORT" ]; then
  # узел рабочий, но GEMINI идёт мимо него (ITXFAST/PROXY) — закрепляем его в ITX
  if [ "$CHAIN" != "ITX" ] || [ "$ITXNOW" != "$CUR" ]; then
    set_itx "$CUR"
    say "gemini: закрепил рабочий узел $CUR в ITX"
  fi
  exit 0
fi

NOW=$(date +%s)
if [ -n "$PORT" ]; then
  grep -q "^$CUR|" "$FROZEN" 2>/dev/null || {
    echo "$CUR|$((NOW + 21600))" >> "$FROZEN"
    say "gemini: $CUR заморожен на 6 часов"
  }
fi

# кандидаты: сначала быстрые из ITXFAST (только те, что есть в списке узлов),
# затем остальные из nodes.txt
: > "$CANDS"
if [ -n "$FAST" ]; then
  printf '%s\n' "$FAST" | tr ',' '\n' > "$CANDS.fast"
  while IFS= read -r n; do
    [ -z "$n" ] && continue
    [ -n "$(port_of "$n")" ] && echo "$n" >> "$CANDS"
  done < "$CANDS.fast"
  rm -f "$CANDS.fast"
fi
cut -d'|' -f1 "$NODES" 2>/dev/null | while IFS= read -r n; do
  [ -z "$n" ] && continue
  grep -qxF "$n" "$CANDS" 2>/dev/null || echo "$n" >> "$CANDS"
done

TRIES=0
while IFS= read -r NAME; do
  [ -z "$NAME" ] && continue
  [ "$NAME" = "$CUR" ] && continue
  [ "$TRIES" -ge 5 ] && break
  UNTIL=$(awk -F'|' -v n="$NAME" '$1==n{print $2; exit}' "$FROZEN" 2>/dev/null)
  if [ -n "$UNTIL" ] && [ "$UNTIL" -gt "$NOW" ] 2>/dev/null; then continue; fi
  NPORT=$(port_of "$NAME")
  [ -z "$NPORT" ] && continue
  R=$(/bin/sh /opt/etc/itx/gemini_check.sh "$NPORT")
  TRIES=$((TRIES + 1))
  say "gemini: пробую $NAME → $R"
  if [ "$R" = "available" ]; then
    set_itx "$NAME"
    echo "$(date '+%F %T')|$NAME|available" > "$STATE"
    say "gemini: переключил на $NAME"
    /bin/sh /opt/etc/mihomo/notify.sh "NetRules: Gemini переключён на $NAME" >/dev/null 2>&1 &
    prune_frozen
    exit 0
  fi
done < "$CANDS"

prune_frozen
[ "$TRIES" -eq 0 ] && { say "gemini: нет кандидатов для перебора"; exit 0; }
say "gemini: рабочих узлов не нашлось за $TRIES попыток"

# Аварийный триггер: возможно, в подписке ITX появились живые узлы — обновляем её вне
# очереди, не чаще раза в час (иначе каждый прогон gemini_watch будет дёргать апдейт).
# Метку планового расписания (.last_itx_ts) двигаем, чтобы tasks.sh не запустил апдейт сразу.
NOWTG=$(date +%s)
KICKTG=/opt/var/run/itx_kick_ts
LASTK=$(cat $KICKTG 2>/dev/null || echo 0)
case "$LASTK" in ''|*[!0-9]*) LASTK=0 ;; esac
if [ -x /opt/etc/itx/update.sh ] && [ $((NOWTG - LASTK)) -ge 3600 ]; then
  echo "$NOWTG" > $KICKTG
  echo "$NOWTG" > /opt/etc/mihomo/.last_itx_ts
  say "gemini: запускаю внеочередное обновление ITX"
  ( /opt/etc/itx/update.sh >/dev/null 2>&1 & )
fi

notify_alert "NetRules: Gemini недоступен, рабочий узел не найден"
