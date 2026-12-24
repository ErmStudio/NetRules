#!/bin/sh
# Замер скорости узлов и закрепление лучшего.
# Метод: качаем до 1.2 с (или 3 МБ), считаем Мбит/с по фактически принятым байтам.
# Настройки (необязательно) в /opt/etc/mihomo/ui.conf:
#   SPEEDTEST_CANDIDATES=10   сколько лучших по пингу проверять
#   SPEEDTEST_CAP=3000000     максимум байт на один замер
# ВАЖНО: имена узлов ITX содержат пробелы («ITX-16 DE 214ms»), поэтому вся
# промежуточная таблица разделена символом "|" — иначе поле ms съезжает,
# получается битый JSON и панель показывает пустой список.
PATH=/opt/bin:/opt/sbin:/bin:/sbin:/usr/bin:/usr/sbin
export PATH
[ -f /opt/etc/mihomo/ui.conf ] && . /opt/etc/mihomo/ui.conf
API="${MIHOMO_API:-http://127.0.0.1:9090}"
SECRET="${MIHOMO_SECRET:-change-me}"
AUTH="Authorization: Bearer $SECRET"
CAND="${SPEEDTEST_CANDIDATES:-10}"
CAP="${SPEEDTEST_CAP:-3000000}"
URL="https://speed.cloudflare.com/__down?bytes=$CAP"
OUT=/opt/etc/mihomo/speedtest.json
CT=/opt/etc/mihomo/countries.txt
LOG=/opt/var/log/mihomo-speedtest.log
TMP=/tmp/mh-speed.txt
RANK=/tmp/mh-speed.rank

sel() {
  /opt/bin/curl -s -o /dev/null --max-time 8 -X PUT \
    -H "Authorization: Bearer $SECRET" -H "Content-Type: application/json" \
    -d "{\"name\":\"$1\"}" "$API/proxies/TEST" 2>/dev/null
}
cc() { awk -F'|' -v n="$1" '$1==n{print $2; exit}' $CT 2>/dev/null; }
# для узлов ITX подписи в countries.txt нет — берём код из имени («ITX-28 NL 269ms» -> NL)
ccname() {
  C=$(cc "$1")
  [ -z "$C" ] && case "$1" in ITX-*) C=$(printf '%s' "$1" | awk '{print $2}') ;; esac
  echo "$C"
}

# печатает "байты|секунды" — сколько успели принять за ~1.2 с
measure() {
  R=$(/opt/bin/curl -s -o /dev/null --max-time 1.2 --proxy "http://127.0.0.1:7893" \
      -w "%{size_download} %{time_total}" "$URL" 2>/dev/null)
  B=$(printf '%s' "$R" | awk '{print $1}')
  T=$(printf '%s' "$R" | awk '{print $2}')
  case "$B" in ''|*[!0-9]*) B=0 ;; esac
  case "$T" in ''|*[!0-9.]*) T=0 ;; esac
  echo "$B|$T"
}

# кандидаты: половина из chroma (AUTO) и половина из ITX
U="url=http%3A%2F%2Fwww.gstatic.com%2Fgenerate_204&timeout=3000"
MAP=$(/opt/bin/wget -q -O - --timeout=20 --header="$AUTH" "$API/group/AUTO/delay?$U" 2>/dev/null)
MAP2=$(/opt/bin/wget -q -O - --timeout=25 --header="$AUTH" "$API/group/ITXFAST/delay?$U" 2>/dev/null)
HALF=$((CAND / 2)); [ "$HALF" -lt 2 ] && HALF=2
L1=$(printf '%s' "$MAP" | tr ',' '\n' | sed 's/[{}"]//g;s/^ *//;s/ *$//' | awk -F: 'NF==2 && $2>0 && $2<800 {print $2" "$1}' | sort -n | head -"$HALF")
L2=$(printf '%s' "$MAP2" | tr ',' '\n' | sed 's/[{}"]//g;s/^ *//;s/ *$//' | awk -F: 'NF==2 && $2>0 && $2<800 {print $2" "$1}' | sort -n | head -"$HALF")
if [ -z "$L2" ]; then
  L2=$(/opt/bin/wget -q -O - --timeout=10 --header="$AUTH" "$API/proxies/ITX" 2>/dev/null | /opt/bin/python3 -c "
import sys, json
try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit
for n in (d.get('all') or [])[:4]:
    print('999 ' + n)
")
fi
LIST=$(printf '%s\n%s\n' "$L1" "$L2" | grep -v '^$')

# Узлы, про которые geo_check.py уже выяснил, что выход из RU/BY/KZ, не проверяем
# и не закрепляем: их подпись в подписке («Германия») врёт, а закрепление такого
# узла заставляло watchdog каждые 30 минут переключать PROXY и слать уведомление.
LIST=$(printf '%s\n' "$LIST" | /opt/bin/python3 -c '
import json, sys
try:
    nodes = json.load(open("/opt/etc/mihomo/node_country.json", encoding="utf-8")).get("nodes", {})
except Exception:
    nodes = {}
bad = {k for k, v in nodes.items()
       if (v.get("cc") if isinstance(v, dict) else v) in ("RU", "BY", "KZ")}
for line in sys.stdin:
    line = line.rstrip("\n")
    ms, _, name = line.partition(" ")
    if name and name not in bad:
        print(line)
')

[ -z "$LIST" ] && { echo "$(date '+%F %T') нет данных о задержках" >> $LOG; exit 1; }

: > $TMP
printf '%s\n' "$LIST" | while read -r ms nd; do
  [ -z "$nd" ] && continue
  sel "$nd"; sleep 1
  M=$(measure); B=${M%|*}; T=${M#*|}
  printf '%s|%s|%s|%s\n' "$nd" "$ms" "$B" "$T" >> $TMP
done

BEST=""
# победитель по скорости + контрольный прогон. Узел, который на повторе отдал 0
# (или просел более чем в 2.5 раза), не закрепляем: именно такие «быстрые, но
# рваные» узлы давали висящий Telegram. Пробуем до трёх кандидатов.
if [ -s $TMP ]; then
  # %.0f обязателен: awk печатает большие числа как 7.58e+06, а sort -n
  # понимает только обычную запись и ставит их в конец (быстрые узлы уезжали вниз)
  awk -F'|' 'NF==4 && $4>0 {printf "%.0f|%s\n", $3/$4, $1}' $TMP | sort -rn | cut -d'|' -f2- > $RANK
  TRIES=0
  while IFS='|' read -r nd; do
    [ -z "$nd" ] && continue
    [ "$TRIES" -ge 3 ] && break
    TRIES=$((TRIES + 1))
    sel "$nd"; sleep 1
    M2=$(measure); B2=${M2%|*}; T2=${M2#*|}
    if [ "$B2" -le 0 ] || [ "$T2" = "0" ]; then
      echo "$(date '+%F %T') $nd не прошёл контрольный прогон (0 байт), берём следующего" >> $LOG
      continue
    fi
    R1=$(awk -F'|' -v n="$nd" '$1==n && $4>0 {print $3/$4}' $TMP | head -1)
    R2=$(awk -v b="$B2" -v t="$T2" 'BEGIN{printf "%.2f", b/t}')
    SLOW=$(awk -v a="$R1" -v b="$R2" 'BEGIN{print (a>0 && b < a/2.5) ? 1 : 0}')
    if [ "$SLOW" = "1" ] && [ "$TRIES" -lt 3 ]; then
      echo "$(date '+%F %T') $nd просел на контрольном, берём следующего" >> $LOG
      continue
    fi
    BEST=$nd
    break
  done < $RANK
  rm -f $RANK
fi

BESTC=""
[ -n "$BEST" ] && BESTC=$(ccname "$BEST")
[ -n "$BEST" ] && sel "$BEST"

OUTJSON=""
while IFS='|' read -r nd ms b t; do
  [ -z "$nd" ] && continue
  MB=$(awk -v b="$b" -v t="$t" 'BEGIN{ if(t>0) printf "%.1f", (b*8/1000000)/t; else print "0" }')
  C=$(ccname "$nd")
  SRC=chroma
  case "$nd" in ITX-*) SRC=itx ;; esac
  OUTJSON="$OUTJSON${OUTJSON:+,}{\"node\":\"$nd\",\"country\":\"$C\",\"ms\":$ms,\"mbps\":$MB,\"src\":\"$SRC\"}"
done < $TMP
rm -f $TMP

TS=$(date '+%Y-%m-%d %H:%M')
printf '{"time":"%s","best":"%s","bestcountry":"%s","results":[%s]}\n' "$TS" "$BEST" "$BESTC" "$OUTJSON" > $OUT
echo "$(date '+%F %T') тест: лучший $BEST ($BESTC), кандидатов $CAND, до $CAP Б" >> $LOG

# Переключаем PROXY только если новый узел заметно быстрее текущего: иначе каждый
# прогон убивает установленные соединения без реальной выгоды. Порог: +15%.
CUR=$(/opt/bin/curl -s --max-time 5 -H "$AUTH" "$API/proxies/PROXY" 2>/dev/null | sed -n 's/.*"now":"\([^"]*\)".*/\1/p')
DO_PUT=$(/opt/bin/python3 -c '
import json, sys
d = {}
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    pass
best = (d.get("best") or "")
cur = sys.argv[2]
if not best:
    print(0)
elif not cur or cur == best:
    print(1)
else:
    mb = {}
    for r in d.get("results", []):
        try:
            mb[r.get("node")] = float(r.get("mbps") or 0)
        except Exception:
            pass
    b, c = mb.get(best, 0), mb.get(cur, 0)
    print(1 if (c <= 0 or b >= c * 1.15) else 0)
' "$OUT" "$CUR" 2>/dev/null)
if [ "$DO_PUT" = "1" ] && [ -n "$BEST" ]; then
  /opt/bin/curl -s -o /dev/null --max-time 8 -X PUT \
    -H "Authorization: Bearer $SECRET" -H "Content-Type: application/json" \
    -d "{\"name\":\"$BEST\"}" "$API/proxies/PROXY" 2>/dev/null
else
  echo "$(date '+%F %T') тест: лучший $BEST не заметно лучше текущего ($CUR) — оставляю текущий" >> $LOG
fi

if [ "$(wc -l < $LOG 2>/dev/null || echo 0)" -gt 300 ]; then
  tail -n 80 $LOG > $LOG.tmp && mv $LOG.tmp $LOG
fi
