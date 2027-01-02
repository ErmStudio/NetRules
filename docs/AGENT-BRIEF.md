# AGENT-BRIEF — быстрый вход для нового агента

Краткая карта проекта: как устроено, где что лежит, как внести правку и как проверить.
Полное описание — `docs/HANDOVER.md`. Здесь только то, что нужно, чтобы не сломать.

---

## 0. В двух абзацах

Keenetic Hopper, Entware на USB. Весь LAN-трафик 80/443 заворачивается в **mihomo** (redir, `:7892`),
он по правилам решает: `DIRECT` / `PROXY` / `GEMINI` / `REJECT`. **zapret (nfqws2)** отдельно
обрабатывает то, что пошло `DIRECT` — поэтому YouTube на ПК открывается мгновенно и без рекламы.
QUIC (UDP 443) к Google перекрыт, чтобы браузеры не уходили мимо правил.

Правила — это три YAML-файла `rules-*.yaml` (подключаются как `RULE-SET`) плюс голова списка `rules:`
в `config.yaml`. Панель `:8090` — тонкий UI над `api.cgi` и API mihomo `:9090`.

---

## 1. Доступ

```sh
ssh -p 222 root@192.168.1.1          # ключ ~/.ssh/id_ed25519_netrules уже в authorized_keys
```

| Что | Где |
|---|---|
| Панель | http://192.168.1.1:8090 (без пароля, только LAN) |
| mihomo API | http://192.168.1.1:9090, `Authorization: Bearer <секрет>` |
| Секрет API | `/opt/etc/mihomo/ui.conf` → `MIHOMO_SECRET` (**не хардкодить, не публиковать**) |
| Рабочий каталог | `/opt/etc/mihomo` |
| Логи | `/opt/var/log/mihomo*.log`, `itx.log` |
| Бэкапы | `/storage/mihomo-backup/<дата>/` (флешка), `/storage/netrules-backup/`, `/storage/restore-kit/`; ночью всё уезжает архивом на OMV `/srv/…/netrules-backup/` (см. `docs/RECOVERY.md`) |
| Репозиторий | github.com/ErmStudio/NetRules, push тем же ключом |

Получить секрет для API:
```sh
sed -n 's/^MIHOMO_SECRET="\(.*\)"/\1/p' /opt/etc/mihomo/ui.conf
```

---

## 2. Порядок правил (важен!)

```
(голова config.yaml)  DoH/DNS → DIRECT      ← не удалять, иначе падение узла = нет DNS
rules-ads.yaml        → REJECT              реклама/трекеры
rules-itx.yaml        → GEMINI              вся сессия Gemini и Google-аккаунта
rules-proxy.yaml      → PROXY               ChatGPT, Telegram, видео
MATCH                 → DIRECT              всё остальное
```

Первый совпавший выигрывает. Источники правды — файлы в `/opt/etc/mihomo`, а **не** `config.yaml`
(он перегенерируется из `template.yaml` при каждом обновлении подписки).

---

## 3. Gemini — самое тонкое

Google считает регион по **набору** служебных хостов. Если хоть один уходит напрямую с российского IP —
получаем «Gemini не поддерживается в вашей стране», даже когда страница открылась.

| Канал | Хосты (все в `rules-itx.yaml`) |
|---|---|
| веб: страница, история | `gemini.google.com`, `bard.google.com` |
| **веб: сам запрос и стрим** | `geminiweb-pa.clients6.google.com` (WebChannel) |
| приложение: текст | `robinfrontend-pa.googleapis.com` |
| приложение: realtime / Live | `pubsub.googleapis.com` |
| файлы, AI Studio, телеметрия | `content-push.googleapis.com`, `alkalimakersuite-pa.clients6.google.com`, `firebaselogging-pa.googleapis.com` |
| аккаунт и сессия | `accounts`, `myaccount`, `ogs`, `apis`, `consent`, `scone-pa`, `googleusercontent`, `photoslibrary` |
| AI Studio / NotebookLM | `aistudio.google.com`, `notebooklm.google.com`, `generativelanguage.googleapis.com` |

Симптомы: «страница есть, отправка падает» → смотреть `geminiweb-pa`; «в приложении не поддерживается
страна» → `robinfrontend-pa`.

**Не проксировать** (иначе падение узла = нет пушей и нет Play): `mtalk.google.com`,
`fcm.googleapis.com`, `play.googleapis.com`, `android.googleapis.com`, `people.googleapis.com`.

Группа: `GEMINI = fallback [ITX, ITXFAST, PROXY]` — падение ITX не уводит Gemini в случайную страну.

**Терпение:** после изменения маршрута Google пересчитывает вердикт не мгновенно (в нашем случае
приложение заработало через пару часов, голос — ещё через два). Не менять правила каждые 10 минут.

---

## 4. YouTube

| Хосты | Куда | Почему |
|---|---|---|
| `googlevideo.com`, `youtubei.googleapis.com` | `PROXY` | видео и InnerTube-API |
| `www.youtube.com`, `i.ytimg.com`, `yt3.ggpht.com` | `DIRECT` | отвечают напрямую, лишний трафик не нужен |

`youtubei.googleapis.com` с РФ-IP открывает TCP, но **не отдаёт ни байта** (`download = 0`) — приложение
показывает серые формы и не листается. Оба хоста — в блоке `# === VIDEO-BEGIN ===` в `rules-proxy.yaml`,
тумблер «Видео Google» в панели включает/выключает их парой (`toggle_video` в `api.cgi`).

---

## 5. Как внести правку

**a) Сайт → через VPN** (типовой случай, ничего не перезапускает):
```sh
curl "http://192.168.1.1:8090/cgi-bin/api.cgi?action=add_rule&host=example.com&policy=proxy"
```

**b) Хост → в GEMINI** (Gemini/Google-сессия):
```sh
python3 - <<'PY'
p='/opt/etc/mihomo/rules-itx.yaml'; s=open(p).read().rstrip('\n')
open(p,'w').write(s+'\n  - DOMAIN-SUFFIX,new-host.googleapis.com\n')
PY
. /opt/etc/mihomo/ui.conf
curl -X PUT -H "Authorization: Bearer $MIHOMO_SECRET" http://127.0.0.1:9090/providers/rules/itx-rules
```

**c) Хост → строго DIRECT** (обязательно напрямую):
```sh
curl "http://192.168.1.1:8090/cgi-bin/api.cgi?action=add_rule&host=example.com&policy=direct"
```
Пишет в `config.yaml` и `template.yaml` (чтобы не потерялось при обновлении) и делает hot-reload.

**После любой правки проверить:**
```sh
curl "http://192.168.1.1:8090/cgi-bin/api.cgi?action=route_check&host=example.com"
```
`route_check` — мини-матчер правил, работает без сети, отдаёт `policy`/`rule`/`ok`.

---

## 6. Как проверить, куда реально ушло соединение

```sh
curl -s -H "Authorization: Bearer $MIHOMO_SECRET" http://127.0.0.1:9090/connections \
 | python3 -c "import sys,json;[print(c['metadata']['sniffHost'],c['rule'],'>'.join(c['chains']),c['metadata']['sourceIP']) for c in json.load(sys.stdin)['connections']]"
```

- имя хоста — **`metadata.sniffHost`**, а не `metadata.host` (последнее часто пустое);
- `chains` — реальный путь, `DIRECT` или `PROXY[узел]`;
- по `sourceIP` видно, с какого устройства.

Для детального лога: `PATCH /configs {"log-level":"info"}` (без перезагрузки), потом вернуть `warning`.

---

## 7. Грабли, на которых уже стояли

- **QUIC обходит правила.** Редирект в mihomo только по TCP, поэтому UDP:443 блокируется (`quic_block.sh`) для Google и Cloudflare. Если новый проксируемый сервис живёт за другим CDN и жалуется на страну/регион — скорее всего он открылся по HTTP/3: добавить подсети CDN в `quic_block.sh`.
- **`secret` не применяется горячей перезагрузкой.** `PUT /configs` вернёт 204, но контроллер продолжит
  требовать старый. Менять только через `S99mihomo restart`, и сразу перезапускать `S96`/`S97`
  (watchdog и планировщик держат секрет в переменных).
- **Hot-reload сбрасывает выбор в `PROXY`** на узел, которого может не быть → трафик висит.
  Лечится `ensure_pin.sh` (вызывается из `update.sh` и watchdog).
- **`update.sh` обязан сам читать `ui.conf`**, иначе при ручном запуске `MIHOMO_SECRET` пуст, reload
  получает 401, а скрипт рапортует успех.
- **Имена узлов ITX содержат пробелы** (`ITX-28 NL 269ms`) → таблицы и JSON только с `|`.
- **`awk` печатает большие числа в экспоненте** (`7.58e+06`), `sort -n` их не понимает → `printf "%.0f"`.
- **Lock-файлы** `/tmp/mh-fullcheck`, `/tmp/mh-checking` — с отметкой времени, снимаются через 30 минут.
- **Метки стран в подписке врут** (узел «Финляндия» выходил из Бразилии). Проверять страну
  выхода **через туннель**. `ipinfo.io` для этого не годится: на общих IP отдаёт 429
  `Rate limit hit`. Watchdog берёт `ifconfig.co/json` (`country_iso`) — он в правилах `PROXY`;
  `www.cloudflare.com` не матчится ни одним правилом → DIRECT → видит IP роутера (Россия).
- **Российские узлы** из подписки отбрасываются в `update.py` — не возвращать.
- **NDMS сам пересобирает netfilter** на событиях интерфейсов: rekey IPsec/L2TP
  (`IpSec::Netfilter: start reloading netfilter configuration`) и продление DHCP по WAN.
  При этом сносится **только** mangle-цепочка `MH_MARK`; nat-цепочка `MH_REDIR` остаётся,
  то есть проксированию это не мешает — но пропадает метка `0x40000000`, по которой zapret2
  пропускает трафик, уходящий в mihomo (mihomo копирует метку входящего соединения на свой
  выход — проверено: помеченные пакеты уходят с eth3). Происходит ~85 раз в сутки.
  **Возврат — NDMS-хук `/opt/etc/ndm/netfilter.d/200-netrules.sh`** (в репо
  `router/scripts/netfilter.d/`): Keenetic вызывает скрипты из этого каталога при
  пересборке netfilter с `$table` и `$type`; хук на `mangle|nat` сразу запускает
  `rules.sh apply`. Ставится `install.sh` и `netrules_update.sh`, входит в бэкап и кит.
  Watchdog остаётся страховкой (раз в 15 с; в Telegram пишет только при сбое).
  Проверка: `ls /opt/etc/ndm/netfilter.d/`, `cat /opt/var/log/netfilter-hook.log` (пробник).
  `ndmc -c "show log" | grep -i netfilter`.
- **Расписание в `tasks.sh` — только по интервалу (`.last_*_ts`), не по «минуте часа».**
  Цикл спит 300 с, а после `fullcheck.sh`/обновления подписки итерация длится дольше —
  фаза минут плывёт, и `case "$MN" in 00|20|40)` может не сработать часами
  (2027-01-02: проверки Gemini не шли с 03:01 до 12:02). Новые периодические задачи —
  через `due <файл> <секунд>` (epoch последнего запуска).
- **`ITX_PIN` нельзя хранить полным именем узла.** Имя содержит задержку и меняется при
  каждом обновлении подписки (`ITX-08 DE 89ms` → `ITX-08 PL 77ms`), поэтому `PUT` уходил
  на несуществующий узел, группа оставалась на ITX-01, а watchdog повторял попытку каждые
  15 секунд (≈5 тыс. строк в лог за сутки). Watchdog теперь ищет узел по префиксу
  (`ITX-08`) и переписывает `ITX_PIN`.
- **`google_itx_on` в `api.cgi` не должен перезаписывать `rules-itx.yaml`.** Раньше он
  писал туда огрызок из 7 доменов, и `geminiweb-pa.clients6.google.com` уезжал в DIRECT —
  Gemini начинал ругаться на страну. Теперь тумблер только дополняет список.
- **`restore-kit` лежит по путям `mihomo/*`**, а не `ui.conf`/`scripts/www`. Проверка в
  `backup.sh` смотрела старые пути и каждый день в 05:10 слала «restore-kit неполный».
- **`S96mihomo-watchdog` не знал `restart`** — команда молча ничего не делала, старый
  процесс продолжал работать, и правки `watchdog.sh` не подхватывались. Добавлено.
- **Проверка Gemini по флагу `45631641` умерла.** Google переверстал стартовую страницу —
  флага нет ни у рабочих, ни у заблокированных узлов, `gemini_check.sh` всегда возвращал
  `unknown`. Теперь: HTTP 200 на `gemini.google.com` + страна выхода по Cloudflare trace
  (200 Google отдаёт и из неподдерживаемых стран). 403/429 = blocked. Плюс ITX-узел, который
  числится в подписке, но не отвечает (ITX-01), ловится watchdog раз в 5 минут по истории
  `ITXFAST` и переключается на живой — раньше `GEMINI` уходил в fallback на узел, который Google блокирует.
- **Уведомления о рутине не шлём.** Восстановление mangle-цепочек и перезапуск `tailscaled`
  случаются несколько раз в сутки — только журнал; в Telegram — лишь когда восстановить не удалось.
- **Релизы на `git.gtahub.st` — это только 302.** Файл отдаёт `lucia.best` (`location:
  https://lucia.best/git/...`). Правило на `gtahub.st` бесполезно: страница открывается,
  а сам файл идёт по другому хосту через `MATCH → DIRECT` и качается по 0.5 КБ/с или
  рвётся (`unexpected EOF or 0 bytes from the transport stream`). Проксировать надо
  хост из `location`. Проверять так: `curl -D - -o /dev/null <url>` и смотреть `location`.

---

## 8. Автоматика (что не надо трогать руками)

| Когда | Что |
|---|---|
| каждую минуту | watchdog: порт 7892, nat-правила, страна выхода, мёртвый ли закреплённый узел |
| каждые 15 мин | снапшот трафика |
| раз в час | замер скорости (закрепляет лучший стабильный узел) |
| каждые 2 часа | обновление основной подписки + ITX |
| каждые 20 минут (:00/:20/:40) | проверка узла Gemini (заморозка нерабочих на 6 часов) |
| 05:10 | бэкап на внутреннюю флешку |

---

## 9. Откат

1. `cp /opt/etc/mihomo/config.yaml.bak /opt/etc/mihomo/config.yaml` + restart;
2. или файл из `/storage/mihomo-backup/<дата>/` (или OMV `latest/`, см. docs/RECOVERY.md);
3. правила — из `/storage/netrules-backup/` или `git checkout` в репозитории;
4. версия — `VERSION` + тег в GitHub, панель «Обновить» тянет с GitHub (копирует только `*.sh`,
   `update.py`, `www/`; **YAML-правила и `template.yaml` панель не раздаёт** — их править на месте).

---

## 10. Что считалось «сделано» (стабильная версия 2.3.0)

- Gemini: веб + приложение + Live работают, вся сессия из одной страны.
- YouTube: ПК через DPI (zapret, без рекламы и быстро), телефон — через прокси по InnerTube.
- DoH Google/Cloudflare всегда `DIRECT` — падение любого узла не может убить резолв.
- Замер скорости показывает список и закрепляет реально быстрый и стабильный узел.
- Секрет API сгенерирован (старый `dshsecret` недействителен), легаси-CGI удалены.
