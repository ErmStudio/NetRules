#!/bin/sh
# Синхронизация restore-kit на внутреннюю флешку и дополнение сегодняшнего бэкапа.
# Запускается из backup.sh и из S95restore-kit (раз в сутки).
PATH=/opt/bin:/opt/sbin:/bin:/sbin:/usr/bin:/usr/sbin
SRC=/opt/etc/mihomo
KIT=/opt/etc/restore-kit
DST=/storage/mihomo-backup/$(date +%Y%m%d)
LOG=/opt/var/log/restore-kit.log
STATUS=$SRC/restore-kit-status.txt
LOCK=/tmp/restore-kit.lock

# не запускать два экземпляра одновременно
if [ -f "$LOCK" ]; then
  PID=$(cat "$LOCK" 2>/dev/null)
  if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then
    exit 0
  fi
fi
echo $$ > "$LOCK"
trap 'rm -f "$LOCK"' EXIT

# дополнительные файлы в сегодняшний бэкап (если backup.sh уже создал каталог)
if [ -d "$DST" ]; then
  for f in ui.conf VERSION countries.txt device-names.txt; do
    [ -f "$SRC/$f" ] && cp -f "$SRC/$f" "$DST/" 2>/dev/null
  done
  if [ -d /opt/etc/nfqws2/lists ]; then
    mkdir -p "$DST/nfqws2-lists"
    cp -f /opt/etc/nfqws2/lists/* "$DST/nfqws2-lists/" 2>/dev/null
  fi
fi

# --- обновление содержимого кита из живого стека ---
# Кит собирался руками 27.11 и дальше только копировался на флешку: файлы в нём были
# старше самого стека, то есть после смерти USB восстановились бы древние скрипты.
if [ -d "$KIT" ]; then
  mkdir -p "$KIT/init.d" "$KIT/mihomo/www" "$KIT/nfqws2/lists"
  for f in S28mihomo S51nfqws2 S95restore-kit S96mihomo-watchdog \
           S97mihomo-autoupdate S98mihomo-ui S99mihomo; do
    [ -f "/opt/etc/init.d/$f" ] && cp -f "/opt/etc/init.d/$f" "$KIT/init.d/" 2>/dev/null
  done
  for f in "$SRC"/*.sh "$SRC"/*.py "$SRC"/*.yaml \
           "$SRC/ui.conf" "$SRC/sub.url" "$SRC/config.yaml" \
           "$SRC/VERSION" "$SRC/countries.txt" "$SRC/device-names.txt" \
           "$SRC/authorized_keys" "$SRC/omv-backup-key"; do
    [ -f "$f" ] && cp -f "$f" "$KIT/mihomo/" 2>/dev/null
  done
  chmod 600 "$KIT/mihomo/omv-backup-key" 2>/dev/null
  [ -d "$SRC/www" ] && cp -a "$SRC/www/." "$KIT/mihomo/www/" 2>/dev/null
  [ -f /opt/etc/nfqws2/nfqws2.conf ] && cp -f /opt/etc/nfqws2/nfqws2.conf "$KIT/nfqws2/" 2>/dev/null
  [ -d /opt/etc/nfqws2/lists ] && cp -f /opt/etc/nfqws2/lists/* "$KIT/nfqws2/lists/" 2>/dev/null
  # NDMS-хук netfilter.d — восстановление кита должно вернуть и его
  if [ -d /opt/etc/ndm/netfilter.d ]; then
    mkdir -p "$KIT/ndm-netfilter.d"
    cp -f /opt/etc/ndm/netfilter.d/* "$KIT/ndm-netfilter.d/" 2>/dev/null
  fi
  chmod 600 "$KIT/mihomo/ui.conf" "$KIT/mihomo/sub.url" 2>/dev/null
  (
    echo "Restore kit — Keenetic Hopper KN-3811"
    echo "Собрано: $(date '+%F %T')"
    echo
    cd "$KIT" && find . -type f ! -name 'MANIFEST.txt*' | sort | while read -r p; do
      printf "%8s  %s  %s\n" "$(wc -c < "$p")" "$(md5sum "$p" | cut -d' ' -f1)" "${p#./}"
    done
  ) > "$KIT/MANIFEST.txt.new" 2>/dev/null && mv -f "$KIT/MANIFEST.txt.new" "$KIT/MANIFEST.txt"
  echo "$(date '+%F %T') кит пересобран из /opt/etc/mihomo" >> $LOG
fi

# restore-kit: копируем через временный каталог, чтобы не потерять старый при сбое
KIT_KB=0
if [ -d "$KIT" ]; then
  rm -rf /storage/restore-kit.new
  if cp -a "$KIT" /storage/restore-kit.new 2>/dev/null; then
    rm -rf /storage/restore-kit.old
    [ -d /storage/restore-kit ] && mv /storage/restore-kit /storage/restore-kit.old
    mv /storage/restore-kit.new /storage/restore-kit
    rm -rf /storage/restore-kit.old
    KIT_KB=$(du -sk /storage/restore-kit 2>/dev/null | awk '{print $1}')
    echo "$(date '+%F %T') restore-kit: ${KIT_KB:-?} КБ" >> $LOG
  else
    rm -rf /storage/restore-kit.new
    echo "$(date '+%F %T') ОШИБКА: restore-kit не скопирован" >> $LOG
  fi
fi

# права: S95 и скрипты должны быть исполняемыми после копирования по SMB
chmod 755 /opt/etc/mihomo/*.sh /opt/etc/init.d/S9* /opt/etc/init.d/S28mihomo 2>/dev/null

# поднять суточный watcher, если он ещё не запущен (после первого запуска/перезагрузки)
[ -x /opt/etc/init.d/S95restore-kit ] && /opt/etc/init.d/S95restore-kit start >/dev/null 2>&1

{
  echo "date: $(date '+%F %T')"
  echo "restore-kit-kb: ${KIT_KB:-0}"
  echo "daily-kb: $(du -sk "$DST" 2>/dev/null | awk '{print $1}')"
  echo "storage: $(df -k /storage 2>/dev/null | tail -1)"
  echo "s95: $(ls -l /opt/etc/init.d/S95restore-kit 2>/dev/null | awk '{print $1}')"
  echo "backup-kit: $(ls -l /opt/etc/mihomo/backup-kit.sh 2>/dev/null | awk '{print $1}')"
  echo "s95-pid: $(cat /opt/var/run/restore-kit.pid 2>/dev/null)"
  KITOK=1; MISS=""
  for f in mihomo/ui.conf mihomo/sub.url mihomo/config.yaml mihomo/www/index.html MANIFEST.txt restore-files.sh; do
    [ -s "/storage/restore-kit/$f" ] || { KITOK=0; MISS="$MISS $f"; }
  done
  echo "integrity: $([ "$KITOK" = "1" ] && echo OK || echo "FAIL:$MISS")"
} > "$STATUS" 2>/dev/null

if [ "$(wc -l < $LOG 2>/dev/null || echo 0)" -gt 100 ]; then
  tail -n 30 $LOG > $LOG.tmp && mv $LOG.tmp $LOG
fi
