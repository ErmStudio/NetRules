#!/opt/bin/python3
# -*- coding: utf-8 -*-
"""Проверка реальной страны выхода туннеля PROXY и подбор узла.

Подписи стран в подписке (flags) не всегда совпадают с реальным выходом:
часть узлов «Германия/Эстония» реально выходит через RU. Поэтому страну
меряем через сам туннель (ifconfig.co/json через mixed-port 7890) и
запоминаем в node_country.json. Узлы с выходом RU/BY/KZ помечаются
плохими: speedtest.sh их больше не закрепляет, а этот скрипт при
обнаружении плохого выхода переключает PROXY на проверенный хороший.

Вывод (одна строка, поля через |):
  OK|<cc>|<узел>
  SWITCHED|<было>|<стало>|<новый cc>|<плохой cc>
  NOGOOD|<плохой cc>|<сколько проверено>
  ERROR|<причина>
"""
import json
import os
import re
import subprocess
import sys
import time

BASE = "/opt/etc/mihomo"
UI = os.path.join(BASE, "ui.conf")
CACHE = os.path.join(BASE, "node_country.json")
SPEED = os.path.join(BASE, "speedtest.json")
BAD = ("RU", "BY", "KZ")
GROUPS = ("AUTO", "PROXY", "TEST", "ITX", "ITXFAST", "GEMINI", "DIRECT", "REJECT", "REJECT-DROP", "PASS")


def conf():
    d = {}
    try:
        for line in open(UI, encoding="utf-8"):
            m = re.match(r'^\s*([A-Za-z_][A-Za-z0-9_]*)=(.*)$', line)
            if not m:
                continue
            v = m.group(2).strip()
            if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
                v = v[1:-1]
            d[m.group(1)] = v
    except OSError:
        pass
    return d


CFG = conf()
API = (CFG.get("MIHOMO_API") or "http://127.0.0.1:9090").rstrip("/")
SECRET = CFG.get("MIHOMO_SECRET", "change-me")


def api(path, method="GET", data=None):
    """Запрос к mihomo API через /opt/bin/curl (в entware-python нет urllib)."""
    cmd = ["/opt/bin/curl", "-s", "--max-time", "8", "-X", method,
           "-H", "Authorization: Bearer " + SECRET]
    if data is not None:
        cmd += ["-H", "Content-Type: application/json", "-d", json.dumps(data)]
    cmd.append(API + path)
    out = subprocess.run(cmd, capture_output=True, text=True, timeout=12).stdout
    return json.loads(out) if out.strip() else {}


def load_cache():
    try:
        d = json.load(open(CACHE, encoding="utf-8"))
        if isinstance(d, dict) and isinstance(d.get("nodes"), dict):
            return d
    except Exception:
        pass
    return {"nodes": {}}


def save_cache(d):
    tmp = CACHE + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(d, f, ensure_ascii=False, sort_keys=True)
    os.replace(tmp, CACHE)


def mark(cache, node, cc):
    if node and cc:
        cache["nodes"][node] = {"cc": cc, "ts": int(time.time())}
        save_cache(cache)


def cached_cc(cache, node):
    v = cache["nodes"].get(node)
    if isinstance(v, dict):
        return v.get("cc") or ""
    if isinstance(v, str):
        return v
    return ""


def probe():
    """Страна выхода через текущий PROXY (правило ifconfig.co -> PROXY)."""
    try:
        out = subprocess.run(
            ["/opt/bin/curl", "-s", "--max-time", "8", "--proxy", "http://127.0.0.1:7890",
             "https://ifconfig.co/json"],
            capture_output=True, text=True, timeout=12).stdout
        cc = (json.loads(out).get("country_iso") or "").strip().upper()
        return cc if cc else ""
    except Exception:
        return ""


def effective_node():
    """Реальный узел, через который сейчас идёт PROXY (с раскрытием групп)."""
    try:
        proxies = api("/proxies").get("proxies", {})
    except Exception:
        return ""
    name = (proxies.get("PROXY") or {}).get("now") or ""
    seen = set()
    while name in proxies and (proxies[name].get("all") is not None) and name not in seen:
        seen.add(name)
        name = (proxies[name].get("now") or "")
        if not name:
            return ""
    return name


def candidates(cache, cur):
    order = []
    try:
        d = json.load(open(SPEED, encoding="utf-8"))
        res = sorted(d.get("results") or [], key=lambda r: float(r.get("mbps") or 0), reverse=True)
        for r in res:
            n = r.get("node") or ""
            if n and n not in order:
                order.append(n)
    except Exception:
        pass
    try:
        for n in (api("/proxies/AUTO").get("all") or []):
            if n and n not in order:
                order.append(n)
    except Exception:
        pass
    out = []
    for n in order:
        if n == cur or n in GROUPS or n.startswith("ITX-"):
            continue
        if cached_cc(cache, n) in BAD:
            continue
        out.append(n)
    return out


def main():
    cache = load_cache()
    cur = effective_node()
    cc = probe()
    if not cc:
        print("ERROR|проба страны не удалась")
        return 0
    mark(cache, cur, cc)
    if cc not in BAD:
        print("OK|%s|%s" % (cc, cur))
        return 0

    tried = 0
    for n in candidates(cache, cur)[:5]:
        tried += 1
        try:
            api("/proxies/PROXY", "PUT", {"name": n})
        except Exception:
            continue
        time.sleep(2)
        ncc = probe()
        if ncc:
            mark(cache, n, ncc)
        if ncc and ncc not in BAD:
            print("SWITCHED|%s|%s|%s|%s" % (cur, n, ncc, cc))
            return 0

    # хорошего узла не нашли — оставляем авто-выбор (как раньше)
    try:
        api("/proxies/PROXY", "PUT", {"name": "AUTO"})
    except Exception:
        pass
    print("NOGOOD|%s|%d" % (cc, tried))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as e:
        print("ERROR|%s" % e)
        sys.exit(0)
