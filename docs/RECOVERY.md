# Восстановление после поломки диска

Система состоит из двух слоёв, и восстанавливаются они по-разному.

| Слой | Где живёт | Как восстановить |
|---|---|---|
| Код проекта (панель, скрипты, установщик) | GitHub `ErmStudio/NetRules` | скачать заново |
| Настройки и данные (секрет API, ссылка подписки, чёрный список ITX) | флешка роутера `/storage` + OMV (NAS) | из бэкапа |

**Три копии настроек:**
1. `/storage/mihomo-backup/<дата>/` — ежедневный бэкап на флешку роутера (переживает смерть USB-диска, 7 копий).
2. `/storage/restore-kit/` — аварийный комплект на той же флешке: скрипты, панель, init.d, `ui.conf`, ключи.
3. **OMV (NAS, 192.168.1.10)** — `/srv/dev-disk-by-uuid-60787e4b-e712-4b78-933f-7527b282757d/netrules-backup/`:
   архив `netrules-all-<дата>-<время>.tgz` (флешка роутера целиком) + распаковка `latest/`.
   Роутер шлёт его по ssh (пользователь `netbak`, forced command `netbak-receive`, история 30 архивов).

## 1. Что делать сразу после замены/переустановки USB

1. Установить Entware на новый накопитель.
2. Восстановить доступ по SSH (ключ `authorized_keys` есть в бэкапе).
3. Скачать проект:

```sh
cd /tmp
wget -O netrules.tar.gz https://github.com/ErmStudio/NetRules/archive/refs/heads/main.tar.gz
tar xzf netrules.tar.gz
cd NetRules-main/router
```

4. Установить базовую версию:

```sh
sh install.sh
```

5. Вернуть настройки из бэкапа (`/storage/mihomo-backup/<дата>/` — если флешка жива):

```sh
BK=/storage/mihomo-backup/20261128
cp -f $BK/ui.conf $BK/sub.url $BK/config.yaml $BK/template.yaml \
      $BK/rules-proxy.yaml $BK/rules-itx.yaml $BK/rules-ads.yaml \
      $BK/countries.txt $BK/device-names.txt /opt/etc/mihomo/
chmod 600 /opt/etc/mihomo/ui.conf
[ -f $BK/omv-backup-key ] && cp -f $BK/omv-backup-key /opt/etc/mihomo/omv-backup-key && chmod 600 /opt/etc/mihomo/omv-backup-key
```

> Внутренняя флешка `/storage` переживает смерть USB — там лежат и ежедневный бэкап, и `restore-kit`.

## 1а. Если флешка роутера тоже пуста — берём с OMV (NAS)

С любого хоста, у которого есть доступ к OMV (например, с самого OMV):

```sh
D=/srv/dev-disk-by-uuid-60787e4b-e712-4b78-933f-7527b282757d/netrules-backup
ls -la $D/latest/                # распакованная копия флешки: mihomo-backup/, netrules-backup/, restore-kit/
BK=$D/latest/mihomo-backup/20261128   # выбрать нужную дату
```

Дальше скопировать `ui.conf`, `sub.url`, `config.yaml`, `template.yaml`, `rules-*.yaml`,
`countries.txt`, `device-names.txt`, `omv-backup-key` на роутер в `/opt/etc/mihomo/`
(например, по ssh или через флешку) — и продолжить с шага 2 ниже.

## 2. Если была вторая подписка (ITX)

```sh
sh install.sh --itx          # ставит xray-core и init-скрипт
opkg install xray-core
mkdir -p /opt/etc/itx
cp -f $BK/itx/sub.url $BK/itx/blocklist.txt $BK/itx/*.py /opt/etc/itx/
wget -O /opt/etc/itx/update.sh https://raw.githubusercontent.com/ErmStudio/NetRules/main/router/itx/update.sh
sh /opt/etc/itx/update.sh    # скачает подписку, проверит страны, соберёт конфиг
```

`sub.json` в бэкап не кладётся намеренно — он большой и всегда скачивается заново по `sub.url`.

## 3. Проверка после восстановления

```sh
/opt/etc/mihomo/rules.sh apply
/opt/bin/wget -qO- 'http://127.0.0.1:8090/cgi-bin/api.cgi?action=status'
/opt/bin/wget -qO- 'http://127.0.0.1:8090/cgi-bin/api.cgi?action=config'
```

Ожидаемо: `mihomo:1`, `vpn:1`, `zapret:1`, при второй подписке `itx:1`, `itx_available:1`.

## 4. Что бэкапится автоматически

Ежедневно в 05:10 в `/storage/mihomo-backup/<дата>/` (флешка роутера):

- конфиги: `config.yaml`, `template.yaml`, `rules-proxy.yaml`, `rules-itx.yaml`, `rules-ads.yaml`, `sub.url`, `ui.conf`, `VERSION`, `countries.txt`, `device-names.txt`, `omv-backup-key`;
- списки zapret (`nfqws2-lists/`);
- скрипты (`scripts/`), панель (`scripts/www/`), автозапуск (`S95itx`…`S99mihomo`);
- расширение ITX (`itx/`: `sub.url`, `blocklist.txt`, скрипты, готовый `config.json`);
- `authorized_keys` для SSH.

Обновляется `restore-kit` на флешке, и всё это (`mihomo-backup` + `netrules-backup` + `restore-kit`)
уезжает одним архивом на OMV (`omv_backup.sh`, вызывается из `backup.sh` и после обновления NetRules).
