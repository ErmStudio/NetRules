#!/bin/sh
PATH=/opt/bin:/opt/sbin:/bin:/sbin:/usr/bin:/usr/sbin
BASE=/opt/etc/mihomo
LOG=/opt/var/log/mihomo-tasks.log
PIDF=/opt/var/run/mihomo-tasks.pid
[ -f /opt/etc/mihomo/ui.conf ] && . /opt/etc/mihomo/ui.conf
MIHOMO_API="${MIHOMO_API:-http://127.0.0.1:9090}"
MIHOMO_SECRET="${MIHOMO_SECRET:-change-me}"
SPEEDTEST_EVERY_H="${SPEEDTEST_EVERY_H:-3}"
SPEEDTEST_EVERY_M="${SPEEDTEST_EVERY_M:-0}"
NODEHEALTH_EVERY_H="${NODEHEALTH_EVERY_H:-6}"
if [ -f $PIDF ] && kill -0 "$(cat $PIDF 2>/dev/null)" 2>/dev/null; then
  echo "tasks already running"
  exit 0
fi
echo $$ > $PIDF

# Ротация журналов, которые пишутся в файл без ограничения размера (tailscaled.log
# дорастал до 459 МБ на флешке). Пишем обратно в тот же inode через cat: mv сломал бы
# запись процессу, который держит файл открытым.
rotate_log() {
  f=$1; lim=$2
  [ -f "$f" ] || return 0
  sz=$(wc -c < "$f" 2>/dev/null || echo 0)
  case "$sz" in ''|*[!0-9]*) return 0 ;; esac
  [ "$sz" -le "$lim" ] && return 0
  tail -n 500 "$f" > /tmp/logrot.$$ 2>/dev/null
  [ -s /tmp/logrot.$$ ] && cat /tmp/logrot.$$ > "$f"
  rm -f /tmp/logrot.$$
}

while true; do
  H=$(date +%H)
  HN=$(echo $H | sed "s/^0//")
  D=$(date +%d%m%Y)
  W=$(date +%w)

  # каждый час — точка истории задержки
  HM2=$(date +%Y%m%d%H)
  if [ "$HM2" != "$(cat $BASE/.last_hist 2>/dev/null)" ]; then
    echo "$HM2" > $BASE/.last_hist
    /opt/etc/mihomo/delayhist.sh
  fi
  # ---------------------------------------------------------------------------
  # Расписание по ИНТЕРВАЛУ (epoch последнего запуска), а не по «минуте часа».
  # Цикл спит 300 с, но итерация после fullcheck/обновления подписки длится дольше,
  # поэтому фаза минут плывёт: условия вида MN = 00|20|40 / MN = 04 / MN = 30
  # пропускались на много часов (2027-01-02: проверки Gemini не шли с 03:01 до 12:02).
  # Файлы .last_*_ts хранят epoch; старое имя файла = «ещё не запускалось».
  # ---------------------------------------------------------------------------
  NOWTS=$(date +%s)
  due() {  # $1=файл, $2=интервал, с → 0 если пора запускать
    v=$(cat "$1" 2>/dev/null)
    case "$v" in ''|*[!0-9]*) v=0 ;; esac
    [ "$v" -eq 0 ] && return 0
    [ $((NOWTS - v)) -ge "$2" ]
  }

  # каждые 15 минут — снапшот трафика (устойчив к перезапускам mihomo)
  MN=$(date +%M)
  if due $BASE/.last_traffic_ts 900; then
    echo "$NOWTS" > $BASE/.last_traffic_ts
    /opt/etc/mihomo/traffic_snapshot.sh
  fi

  # обновление подписки: каждые AUTO_SUB_M минут (если задано) или AUTO_SUB_H часов
  ASH="${AUTO_SUB_H:-4}"
  SUBINT=0
  if [ "${AUTO_SUB_M:-0}" -gt 0 ]; then SUBINT=$((AUTO_SUB_M * 60)); else SUBINT=$((ASH * 3600)); fi
  if [ "${AUTO_SUB:-1}" = "1" ] && [ "$SUBINT" -gt 0 ] && due $BASE/.last_sub_ts "$SUBINT"; then
    echo "$NOWTS" > $BASE/.last_sub_ts
    echo "$(date '+%F %T') задача: обновление подписки" >> $LOG
    /opt/etc/mihomo/update.sh
  fi

  # вторая подписка (ITX, через неё ходит Gemini) — своя частота ITX_SUB_H часов (по умолчанию 6).
  # Отдельно от главной: апдейт ITX перезапускает xray (~40 с) и рвёт соединения Gemini.
  ITXH="${ITX_SUB_H:-6}"
  if [ -x /opt/etc/itx/update.sh ] && [ "$ITXH" -gt 0 ] && due $BASE/.last_itx_ts $((ITXH * 3600)); then
    echo "$NOWTS" > $BASE/.last_itx_ts
    echo "$(date '+%F %T') задача: обновление ITX" >> $LOG
    ( /opt/etc/itx/update.sh >/dev/null 2>&1 & )
  fi

  # каждые 20 минут — мягкая проверка Gemini на текущем узле ITX
  if [ -x /opt/etc/itx/gemini_watch.sh ] && due $BASE/.last_gemini_ts 1080; then
    echo "$NOWTS" > $BASE/.last_gemini_ts
    ( /opt/etc/itx/gemini_watch.sh >/dev/null 2>&1 & )
  fi

  # 05:10 ежедневно — бэкап конфигов
  if [ "$H" = "05" ] && [ "$D" != "$(cat $BASE/.last_backup 2>/dev/null)" ]; then
    echo "$D" > $BASE/.last_backup
    /opt/etc/mihomo/backup.sh
  fi

  # каждые 2 часа — замер скорости узлов и закрепление лучшего
  HM=$(date +%Y%m%d%H)
  RUNSPEED=0
  if [ "$SPEEDTEST_EVERY_M" -gt 0 ]; then
    [ $((MN % SPEEDTEST_EVERY_M)) -eq 0 ] && RUNSPEED=1
  elif [ "$SPEEDTEST_EVERY_H" -gt 0 ] && [ $((HN % SPEEDTEST_EVERY_H)) -eq 0 ]; then
    RUNSPEED=1
  fi
  if [ "$RUNSPEED" = "1" ] && [ "$HM" != "$(cat $BASE/.last_speed 2>/dev/null)" ]; then
    echo "$HM" > $BASE/.last_speed
    echo "$(date '+%F %T') задача: проверка узлов и замер скорости" >> $LOG
    /opt/etc/mihomo/fullcheck.sh
  fi
  # 05:00 по воскресеньям — обновление пакета mihomo
  if [ "$H" = "05" ] && [ "$W" = "0" ] && [ "$D" != "$(cat $BASE/.last_pkg 2>/dev/null)" ]; then
    echo "$D" > $BASE/.last_pkg
    echo "$(date '+%F %T') задача: обновление пакета mihomo" >> $LOG
    opkg update >/dev/null 2>&1
    BEFORE=$(opkg list-installed mihomo 2>/dev/null | awk '{print $3}')
    opkg upgrade mihomo >> $LOG 2>&1
    AFTER=$(opkg list-installed mihomo 2>/dev/null | awk '{print $3}')
    echo "$(date '+%F %T') версия: $BEFORE -> $AFTER" >> $LOG
    if [ "$BEFORE" != "$AFTER" ]; then
      /opt/etc/init.d/S99mihomo restart >> $LOG 2>&1
      sleep 8
      if netstat -ltn 2>/dev/null | grep -q ":7892"; then
        echo "$(date '+%F %T') после обновления mihomo работает" >> $LOG
      else
        echo "$(date '+%F %T') ВНИМАНИЕ: mihomo не поднялся после обновления пакета" >> $LOG
      fi
    fi
  fi

  # гигиена журналов (раз в 5 минут, дёшево: только wc -c)
  rotate_log /opt/var/log/tailscaled.log 3145728
  rotate_log /opt/var/log/mihomo.log 3145728
  rotate_log /opt/var/log/itx.log 3145728
  rotate_log /opt/var/log/nfqws2.log 3145728
  rotate_log /opt/var/log/mihomo-netfilter.log 2097152

  if [ "$(wc -l < $LOG 2>/dev/null || echo 0)" -gt 200 ]; then tail -n 50 $LOG > $LOG.tmp && mv $LOG.tmp $LOG; fi
  sleep 300
done