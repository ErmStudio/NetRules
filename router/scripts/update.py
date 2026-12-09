#!/opt/bin/python3
import json, sys, os, re, time
BASE = "/opt/etc/mihomo"

def q(v):
    s = str(v).replace('\\', '\\\\').replace('"', '\\"')
    return '"' + s + '"'

def secret_from_conf():
    """Секрет API живёт в ui.conf; в шаблоне лежит плейсхолдер #SECRET#."""
    try:
        for line in open(os.path.join(BASE, "ui.conf"), encoding="utf-8"):
            line = line.strip()
            if line.startswith("MIHOMO_SECRET="):
                return line.split("=", 1)[1].strip().strip('"').strip("'")
    except Exception:
        pass
    return ""

def load_proxies(path):
    data = json.load(open(path, encoding="utf-8"))
    ob = data[0].get("outbounds", []) if isinstance(data, list) else data.get("outbounds", [])
    out = []
    for o in ob:
        p = o.get("protocol")
        ss = o.get("streamSettings") or {}
        net = ss.get("network") or "tcp"
        if p not in ("vless", "trojan"):
            continue
        if net not in ("tcp", "grpc", "ws"):
            continue
        tag = o.get("tag") or "node"
        # Российские узлы/релеи из подписки не берём: выход из РФ ломает регион
        # Google/Gemini и может тихо подменить страну для всего прокси-трафика.
        if re.search(r"(?i)(russia|_relay|-relay)", tag):
            continue
        rs = ss.get("realitySettings") or {}
        ts = ss.get("tlsSettings") or {}
        sni = rs.get("serverName") or ts.get("serverName")
        fp = rs.get("fingerprint") or ts.get("fingerprint") or "chrome"
        d = {"name": tag}
        if p == "vless":
            v = o["settings"]["vnext"][0]
            u = v["users"][0]
            d.update(type="vless", server=v["address"], port=int(v["port"]),
                     uuid=u["id"], udp=True)
            if u.get("flow"):
                d["flow"] = u["flow"]
        else:
            s = o["settings"]["servers"][0]
            d.update(type="trojan", server=s["address"], port=int(s["port"]),
                     password=s["password"], udp=True)
        d["tls"] = True
        if sni:
            d["servername"] = sni
        if fp:
            d["client-fingerprint"] = fp
        if ss.get("security") == "reality":
            ro = {"public-key": rs.get("publicKey") or ""}
            if rs.get("shortId"):
                ro["short-id"] = rs["shortId"]
            d["reality-opts"] = ro
        if net == "grpc":
            d["network"] = "grpc"
            gs = ss.get("grpcSettings") or {}
            d["grpc-opts"] = {"grpc-service-name": gs.get("serviceName") or ""}
        elif net == "ws":
            d["network"] = "ws"
            ws = ss.get("wsSettings") or {}
            wo = {"path": ws.get("path") or "/"}
            h = (ws.get("headers") or {}).get("Host")
            if h:
                wo["headers"] = {"Host": h}
            d["ws-opts"] = wo
        out.append(d)
    return out

def emit(px):
    L = []
    for d in px:
        L.append("  - name: " + q(d["name"]))
        L.append("    type: " + d["type"])
        L.append("    server: " + q(d["server"]))
        L.append("    port: %d" % d["port"])
        if d["type"] == "vless":
            L.append("    uuid: " + q(d["uuid"]))
            if d.get("flow"):
                L.append("    flow: " + d["flow"])
        else:
            L.append("    password: " + q(d["password"]))
        L.append("    udp: true")
        L.append("    tls: true")
        if d.get("servername"):
            L.append("    servername: " + q(d["servername"]))
        if d.get("client-fingerprint"):
            L.append("    client-fingerprint: " + d["client-fingerprint"])
        ro = d.get("reality-opts")
        if ro:
            L.append("    reality-opts:")
            L.append("      public-key: " + q(ro.get("public-key", "")))
            if ro.get("short-id"):
                L.append("      short-id: " + q(ro["short-id"]))
        if d.get("network") == "grpc":
            L.append("    network: grpc")
            L.append("    grpc-opts:")
            L.append("      grpc-service-name: " + q(d["grpc-opts"].get("grpc-service-name", "")))
        elif d.get("network") == "ws":
            L.append("    network: ws")
            L.append("    ws-opts:")
            L.append("      path: " + q(d["ws-opts"].get("path", "/")))
            h = d["ws-opts"].get("headers")
            if h:
                L.append("      headers:")
                L.append("        Host: " + q(h["Host"]))
    return "\n".join(L)

def claude_geo_cache():
    try:
        data = json.load(open(os.path.join(BASE, "claude-geo.json"), encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}

def claude_country_groups(px):
    """Emit Claude country groups using measured egress for primary and ITX nodes."""
    primary = {}
    itx = {}
    now = int(time.time())
    geo = claude_geo_cache()
    for d in px:
        record = geo.get(d["name"], {})
        code = record.get("country", "")
        try:
            age = now - int(record.get("checked", 0))
            valid = (re.fullmatch(r"[A-Z]{2}", code)
                     and record.get("server") == d["server"]
                     and int(record.get("port", -1)) == int(d["port"])
                     and 0 <= age <= 43200)
        except (TypeError, ValueError):
            valid = False
        if valid:
            primary.setdefault(code, []).append(d["name"])
    itx_path = os.path.join(BASE, "itx-proxies.yaml")
    try:
        for line in open(itx_path, encoding="utf-8"):
            row = re.search(r'name:\s*"ITX-(\d+)\s+([A-Z]{2})\s+[^"]*".*port:\s*(\d+)', line)
            if row:
                num, code, port = row.groups()
                alias = "NR-CLAUDE-ITX-%s-%s" % (num, code)
                itx.setdefault(code, []).append((alias, int(port)))
    except OSError:
        pass
    by_country = sorted(set(primary) | set(itx))
    country_counts = {c: len(set(primary.get(c, []))) for c in by_country}
    for c in itx:
        country_counts[c] += len(itx[c])
    preferred = ""
    try:
        preferred = open(os.path.join(BASE, "claude-country"), encoding="utf-8").read().strip().upper()
    except OSError:
        pass
    if re.fullmatch(r"[A-Z]{2}", preferred):
        if preferred not in by_country:
            by_country.append(preferred)
            by_country.sort()
            country_counts[preferred] = 0
    else:
        preferred = ""
    if not preferred:
        # Prefer Finland when present; otherwise start with the largest pool
        # instead of an arbitrary alphabetically first country.
        preferred = ("FI" if "FI" in by_country else
                     max(by_country, key=lambda c: country_counts[c]) if by_country else "")
    if not by_country:
        with open(os.path.join(BASE, "claude-countries.json"), "w", encoding="utf-8") as f:
            json.dump({}, f)
        return ('      - "CLAUDE-UNAVAILABLE"',
                '  - name: "CLAUDE-UNAVAILABLE"\n    type: select\n    proxies:\n      - REJECT',
                [], "")
    country_info = {c: {"name": ISO.get(c, c), "nodes": country_counts[c]} for c in by_country}
    with open(os.path.join(BASE, "claude-countries.json"), "w", encoding="utf-8") as f:
        json.dump(country_info, f, ensure_ascii=False)
    order = [preferred] + [c for c in by_country if c != preferred]
    root = "\n".join('      - "CLAUDE-%s"' % c for c in order)
    groups = []
    proxy_lines = []
    for c in order:
        names = sorted(set(primary.get(c, [])))
        for alias, port in itx.get(c, []):
            names.append(alias)
            proxy_lines.extend(['  - name: ' + q(alias), '    type: socks5',
                                '    server: "127.0.0.1"', '    port: %d' % port,
                                '    udp: false'])
        items = "\n".join("      - " + q(n) for n in sorted(names))
        lines = ['  - name: "CLAUDE-%s"' % c]
        if items:
            lines.append('    type: url-test')
            lines.extend(['    proxies:', items])
            lines.extend(['    url: http://www.gstatic.com/generate_204',
                          '    interval: 900', '    tolerance: 50', '    lazy: true'])
        else:
            lines.extend(['    type: select', '    proxies:', '      - REJECT'])
        groups.append("\n".join(lines))
    return root, "\n".join(groups), order, "\n".join(proxy_lines)

ISO = {
    "PL": "Польша", "DE": "Германия", "FI": "Финляндия", "IT": "Италия",
    "NL": "Нидерланды", "MD": "Молдова", "SE": "Швеция", "EE": "Эстония",
    "RU": "Россия", "EU": "Европа", "US": "США", "GB": "Британия",
    "FR": "Франция", "LV": "Латвия", "LT": "Литва", "TR": "Турция",
    "KZ": "Казахстан", "CH": "Швейцария", "AT": "Австрия", "ES": "Испания",
    "IL": "Израиль",
    "CZ": "Чехия", "RO": "Румыния", "BG": "Болгария", "HU": "Венгрия",
    "SG": "Сингапур", "JP": "Япония", "HK": "Гонконг", "CA": "Канада",
}

ISO_CODE = {name: code for code, name in ISO.items()}


def country_of(remark):
    if not remark:
        return "?"
    m = re.search("([\U0001F1E6-\U0001F1FF]{2})", remark)
    if m:
        code = "".join(chr(ord(ch) - 0x1F1E6 + ord("A")) for ch in m.group(1))
        name = ISO.get(code, code)
    else:
        name = "?"
    if "LTE" in remark:
        name = name + " LTE"
    return name


def country_codes(data):
    out = {}
    for e in data[1:]:
        code = ""
        m = re.search("([\U0001F1E6-\U0001F1FF]{2})", e.get("remarks") or "")
        if m:
            code = "".join(chr(ord(ch) - 0x1F1E6 + ord("A")) for ch in m.group(1))
        for o in e.get("outbounds", []):
            tag = o.get("tag")
            if tag and o.get("protocol") in ("vless", "trojan") and tag not in out:
                out[tag] = code
    return out


def write_countries():
    data = json.load(open(os.path.join(BASE, "sub.json"), encoding="utf-8"))
    m = {}
    codes = country_codes(data)
    for tag, code in codes.items():
        m[tag] = ISO.get(code, code or "?")
    with open(os.path.join(BASE, "countries.txt"), "w", encoding="utf-8") as f:
        for k in sorted(m):
            f.write("%s|%s\n" % (k, m[k]))
    print("countries=%d" % len(m), file=sys.stderr)
    return codes

def main():
    px = load_proxies(os.path.join(BASE, "sub.json"))
    if len(px) < 5:
        print("too few nodes: %d" % len(px))
        return 1
    names = [d["name"] for d in px]
    all_flow = "[" + ", ".join(q(n) for n in names) + "]"
    all_lines = "\n".join("      - " + q(n) for n in names)
    claude_root, claude_groups, claude_codes, claude_itx = claude_country_groups(px)
    tpl = open(os.path.join(BASE, "template.yaml"), encoding="utf-8").read()
    cfg = (tpl.replace("#PROXIES#", emit(px)).replace("#ALL#", all_flow)
           .replace("#ALL_PROXY#", all_lines).replace("#CLAUDE_COUNTRIES#", claude_root)
           .replace("#CLAUDE_GROUPS#", claude_groups).replace("#CLAUDE_ITX_PROXIES#", claude_itx))
    cfg = cfg.replace("#SECRET#", secret_from_conf() or "change-me")
    cfg_path = os.path.join(BASE, "config.yaml")
    if os.path.exists(cfg_path):
        os.rename(cfg_path, cfg_path + ".bak")
    open(cfg_path, "w", encoding="utf-8").write(cfg)
    print("ok, nodes=%d" % len(px))
    write_countries()
    print("claude country groups=" + ",".join(claude_codes))
    return 0

if __name__ == "__main__":
    sys.exit(main())
