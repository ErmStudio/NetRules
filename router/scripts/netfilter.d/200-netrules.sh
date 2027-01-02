#!/bin/sh
# NDMS вызывает скрипты из /opt/etc/ndm/netfilter.d/ при каждой пересборке netfilter
# (продление DHCP по WAN, rekey IPsec/L2TP) и передаёт $table и $type.
# Пересборка затирает mangle-цепочку MH_MARK (метка 0x40000000, по которой zapret2
# пропускает трафик, уходящий в mihomo). Возвращаем правила сразу — не дожидаясь
# watchdog, который проверяет раз в 15 секунд.
PATH=/opt/sbin:/opt/bin:/opt/usr/sbin:/opt/usr/bin:/usr/sbin:/usr/bin:/sbin:/bin

[ "$type" = "iptables" ] || exit 0
case "$table" in
  mangle|nat) ;;
  *) exit 0 ;;
esac
[ -x /opt/etc/mihomo/rules.sh ] || exit 0

# Никаких параллельных запусков: NDMS может дёрнуть хук несколько раз подряд.
LOCK=/tmp/netrules-hook.lock
if mkdir "$LOCK" 2>/dev/null; then
  echo $$ > "$LOCK/pid"
else
  PID=$(cat "$LOCK/pid" 2>/dev/null)
  if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then
    exit 0
  fi
  rm -rf "$LOCK"
  mkdir "$LOCK" 2>/dev/null || exit 0
  echo $$ > "$LOCK/pid"
fi
trap 'rm -rf "$LOCK"' EXIT

/bin/sh /opt/etc/mihomo/rules.sh apply >/dev/null 2>&1
exit 0
