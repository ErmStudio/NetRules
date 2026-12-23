#!/bin/sh
# Проверка доступности Gemini через конкретный SOCKS-порт ITX.
# Использование: gemini_check.sh <socks_port>
# Вывод: available | partial | blocked | unknown
#
# Раньше доступность определялась по служебному флагу 45631641 в HTML gemini.google.com.
# Google переверстал стартовую страницу: флага в ней больше нет ни у рабочего узла, ни у
# заблокированного, поэтому проверка всегда возвращала unknown, gemini_watch не находил
# «рабочих» узлов и слал в Telegram «Gemini недоступен» каждый час.
# Теперь: 200 на gemini.google.com + страна выхода узла по Cloudflare trace.
PORT="$1"
UA="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0 Safari/537.36"
BODY=/tmp/gm-$PORT.html

CODE=$(/opt/bin/curl -s -o "$BODY" -w "%{http_code}" --max-time 15 \
       --socks5-hostname 127.0.0.1:"$PORT" -A "$UA" \
       "https://gemini.google.com/" 2>/dev/null)
rm -f "$BODY"

case "$CODE" in
  ''|000|*[!0-9]*) echo unknown; exit ;;
  403|429) echo blocked; exit ;;
  2*) ;;
  *) echo unknown; exit ;;
esac

# Google отдаёт 200 и из неподдерживаемых стран, поэтому регион проверяем по стране
# выхода самого узла (тот же порт, Cloudflare trace — без обращения к Google).
LOC=$(/opt/bin/curl -s --max-time 10 --socks5-hostname 127.0.0.1:"$PORT" \
      "https://www.cloudflare.com/cdn-cgi/trace" 2>/dev/null | sed -n 's/^loc=//p' | tr -d '\r\n')
case "$LOC" in
  '') echo unknown ;;
  XX) echo unknown ;;
  RU|BY|KZ|CN|IR|KP|SY|CU|UA) echo partial ;;
  *) echo available ;;
esac
