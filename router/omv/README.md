# Приёмник бэкапов на OMV (NAS)

`netbak-receive` — forced command для пользователя `netbak` на OMV (192.168.1.10).
Роутер шлёт сюда tar.gz через `omv_backup.sh` (dbclient → ssh).

Настройка на OMV:

```sh
B=/srv/dev-disk-by-uuid-60787e4b-e712-4b78-933f-7527b282757d/netrules-backup
useradd -r -d $B -s /bin/bash netbak
usermod -aG _ssh netbak        # AllowGroups root _ssh в sshd_config
cp netbak-receive /usr/local/bin/netbak-receive && chmod 755 /usr/local/bin/netbak-receive
mkdir -p $B/.ssh && chown -R netbak:netbak $B/.ssh $B
echo 'command="/usr/local/bin/netbak-receive",no-agent-forwarding,no-port-forwarding,no-pty,no-X11-forwarding <ПУБКЛЮЧ РОУТЕРА dropbearkey -y>' > $B/.ssh/authorized_keys
chown netbak:netbak $B/.ssh/authorized_keys && chmod 600 $B/.ssh/authorized_keys
```

Приёмник только принимает архивы (имя из SSH_ORIGINAL_COMMAND, история 30 штук) и
атомарно обновляет распаковку `latest/` — частичных состояний не бывает.
