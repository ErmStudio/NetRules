#!/bin/sh
# Бэкап на OMV (NAS, 192.168.1.10): содержимое /storage (флешка роутера) одним архивом
# по ssh. На OMV — пользователь netbak с forced command netbak-receive, который только
# принимает архивы в /srv/.../netrules-backup/ (история 30 штук + распаковка latest/).
# Вызывается из backup.sh и netrules_update.sh. Не чаще раза в час.
PATH=/opt/bin:/opt/sbin:/bin:/sbin:/usr/bin:/usr/sbin
export PATH
KEY=/opt/etc/mihomo/omv-backup-key
LOG=/opt/var/log/omv-backup.log
LOCK=/tmp/omv-backup.lock
OMV_HOST=192.168.1.10
OMV_USER=netbak

say() { echo "$(date '+%F %T') $1" >> "$LOG"; }

[ -f "$KEY" ] || exit 0
[ -x /opt/usr/bin/tar ] || { say "нет GNU tar (/opt/usr/bin/tar)"; exit 1; }

# не чаще раза в час: бэкап может вызываться и из backup.sh, и из netrules_update
if [ -f "$LOCK" ]; then
  TS=$(cat "$LOCK" 2>/dev/null)
  case "$TS" in ''|*[!0-9]*) TS=0 ;; esac
  if [ "$TS" -gt 0 ] && [ $(( $(date +%s) - TS )) -lt 3600 ]; then
    say "пропуск: недавно уже отправляли"
    exit 0
  fi
fi
date +%s > "$LOCK"

TMP=/tmp/netrules-omv.tgz
rm -f "$TMP"
if /opt/usr/bin/tar czf "$TMP" -C /storage mihomo-backup netrules-backup restore-kit 2>>"$LOG"; then
  SIZE=$(wc -c < "$TMP" 2>/dev/null || echo 0)
  if /opt/bin/dbclient -y -i "$KEY" -l "$OMV_USER" "$OMV_HOST" netrules-all < "$TMP" >>"$LOG" 2>&1; then
    say "отправлено на OMV: ${SIZE} байт"
  else
    say "ОШИБКА: отправка на OMV не удалась"
    /bin/sh /opt/etc/mihomo/notify.sh "NetRules: не удалось отправить бэкап на OMV" >/dev/null 2>&1 &
  fi
else
  say "ОШИБКА: не собрался архив для OMV"
fi
rm -f "$TMP"

if [ "$(wc -l < "$LOG" 2>/dev/null || echo 0)" -gt 100 ]; then tail -n 30 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"; fi
