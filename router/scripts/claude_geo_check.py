#!/opt/bin/python3
"""Probe main-subscription egress countries in a temporary, isolated Mihomo."""
import json
import math
import os
import re
import secrets
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from collections import Counter

import update as generator

BASE = "/opt/etc/mihomo"
WORKERS = 8
PORT0 = 17901
CONTROLLER = 19190
GEO_URL = "https://www.cloudflare.com/cdn-cgi/trace"
CACHE_TTL = 6 * 60 * 60


def secret():
    try:
        for line in open(os.path.join(BASE, "ui.conf"), encoding="utf-8"):
            if line.strip().startswith("MIHOMO_SECRET="):
                return line.split("=", 1)[1].strip().strip('"').strip("'")
    except OSError:
        pass
    return "change-me"


def curl(args, timeout):
    try:
        p = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                           text=True, timeout=timeout)
        return p.stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        return ""


def port_busy(port):
    with socket.socket() as s:
        return s.connect_ex(("127.0.0.1", port)) == 0


def worker(index, candidates, api, auth):
    group = "CLAUDE-GEO-TEST-%d" % (index + 1)
    proxy_port = PORT0 + index
    found = {}
    stats = {"select_ok": 0, "select_fail": 0, "trace_fail": 0}
    for node in candidates:
        body = json.dumps({"name": node["name"]}, separators=(",", ":"))
        code = curl([
            "/opt/bin/curl", "-s", "-o", "/dev/null", "-w", "%{http_code}",
            "--max-time", "8", "-X", "PUT", "-H", auth,
            "-H", "Content-Type: application/json", "-d", body,
            api + "/proxies/" + group,
        ], 9)
        if not code.startswith("2"):
            stats["select_fail"] += 1
            continue
        stats["select_ok"] += 1
        trace = curl([
            "/opt/bin/curl", "-fsS", "--connect-timeout", "3", "--max-time", "12",
            "--proxy", "http://127.0.0.1:%d" % proxy_port, GEO_URL,
        ], 13)
        values = dict(line.split("=", 1) for line in trace.splitlines() if "=" in line)
        country, ip = values.get("loc", ""), values.get("ip", "")
        if not re.fullmatch(r"[A-Z]{2}", country) or not ip:
            stats["trace_fail"] += 1
            continue
        found[node["name"]] = {
            "country": country, "ip": ip, "server": node["server"],
            "port": int(node["port"]), "checked": int(time.time()),
        }
    return found, stats


def make_config(nodes, token, workdir):
    names = [node["name"] for node in nodes]
    lines = [
        "mode: rule", "log-level: error", "allow-lan: false", "ipv6: false",
        "external-controller: 127.0.0.1:%d" % CONTROLLER,
        "secret: %s" % generator.q(token), "proxies:",
        generator.emit(nodes),
        "listeners:",
    ]
    for i in range(1, WORKERS + 1):
        lines.extend([
            '  - name: "claude-geo-%d"' % i, "    type: mixed",
            "    port: %d" % (PORT0 + i - 1), '    listen: "127.0.0.1"',
            '    proxy: "CLAUDE-GEO-TEST-%d"' % i,
        ])
    lines.append("proxy-groups:")
    for i in range(1, WORKERS + 1):
        lines.extend(['  - name: "CLAUDE-GEO-TEST-%d"' % i, "    type: select", "    proxies:"])
        lines.extend("      - " + generator.q(name) for name in names)
    lines.extend(["rules:", "  - MATCH,DIRECT", ""])
    path = os.path.join(workdir, "config.yaml")
    with open(path, "w", encoding="utf-8") as f:
        f.write("\n".join(lines))
    return path


def main():
    source = os.path.join(BASE, "sub.json")
    target = os.path.join(BASE, "claude-geo.json")
    lock = "/tmp/claude-geo-check.lock"
    try:
        os.mkdir(lock)
    except OSError:
        print("another Claude geo-check is already running", file=sys.stderr)
        return 1
    try:
        return run_check(source, target)
    finally:
        shutil.rmtree(lock, ignore_errors=True)


def run_check(source, target):
    try:
        nodes = generator.load_proxies(source)
    except Exception as exc:
        print("cannot read primary subscription: %s" % exc, file=sys.stderr)
        return 1
    if len(nodes) < 5:
        print("no primary nodes to geo-check", file=sys.stderr)
        return 1
    try:
        old = json.load(open(target, encoding="utf-8"))
        if not isinstance(old, dict):
            old = {}
    except Exception:
        old = {}
    now = int(time.time())
    results = {}
    due = []
    for node in nodes:
        item = old.get(node["name"], {})
        try:
            age = now - int(item.get("checked", 0))
            fresh = (item.get("server") == node["server"]
                     and int(item.get("port", -1)) == int(node["port"])
                     and re.fullmatch(r"[A-Z]{2}", item.get("country", ""))
                     and item.get("ip") and 0 <= age < CACHE_TTL)
        except (TypeError, ValueError):
            fresh = False
        if fresh:
            results[node["name"]] = item
        else:
            due.append(node)
    if not due:
        print("geo-cache fresh: %d primary nodes" % len(results))
        return 0
    ports = [CONTROLLER] + [PORT0 + i for i in range(WORKERS)]
    if any(port_busy(port) for port in ports):
        print("temporary geo-check port is already in use", file=sys.stderr)
        return 1

    workdir = tempfile.mkdtemp(prefix="claude-geo-")
    process = None
    workers = []
    try:
        token = secrets.token_hex(16)
        token_path = os.path.join(workdir, "api.token")
        with open(token_path, "w", encoding="ascii") as f:
            f.write(token)
        os.chmod(token_path, 0o600)
        config = make_config(due, token, workdir)
        check = subprocess.run([
            "/opt/bin/mihomo", "-t", "-d", workdir, "-f", config,
        ], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=20)
        if check.returncode != 0:
            print("temporary Mihomo config validation failed", file=sys.stderr)
            return 1
        log = open(os.path.join(workdir, "mihomo.log"), "w", encoding="utf-8")
        process = subprocess.Popen([
            "/opt/bin/mihomo", "-d", workdir, "-f", config,
        ], stdout=log, stderr=subprocess.STDOUT, cwd=workdir)
        api = "http://127.0.0.1:%d" % CONTROLLER
        auth = "Authorization: Bearer " + token
        ready = False
        for _ in range(20):
            if process.poll() is not None:
                break
            result = curl(["/opt/bin/curl", "-s", "--max-time", "1",
                           "-H", auth, api + "/version"], 2)
            if result:
                ready = True
                break
            time.sleep(0.5)
        if not ready:
            print("temporary Mihomo did not start", file=sys.stderr)
            return 1

        outputs = []
        shards = [due[i::WORKERS] for i in range(WORKERS)]
        for i, shard in enumerate(shards):
            if not shard:
                continue
            inp = os.path.join(workdir, "worker-%d-in.json" % i)
            out = os.path.join(workdir, "worker-%d-out.json" % i)
            err = os.path.join(workdir, "worker-%d.err" % i)
            with open(inp, "w", encoding="utf-8") as f:
                json.dump(shard, f, ensure_ascii=False)
            err_file = open(err, "w", encoding="utf-8")
            child = subprocess.Popen([
                "/opt/bin/python3", os.path.abspath(__file__), "--worker",
                str(i), api, token_path, inp, out,
            ], stdout=subprocess.DEVNULL, stderr=err_file, cwd=workdir)
            workers.append(child)
            outputs.append((child, out, err, err_file))

        measured = {}
        totals = Counter({"select_ok": 0, "select_fail": 0, "trace_fail": 0})
        worker_errors = []
        for child, out, err, err_file in outputs:
            try:
                rc = child.wait(timeout=900)
                err_file.close()
                if rc == 0:
                    result = json.load(open(out, encoding="utf-8"))
                    measured.update(result.get("found", {}))
                    for key in totals:
                        totals[key] += result.get("stats", {}).get(key, 0)
                else:
                    worker_errors.append(open(err, encoding="utf-8").read().strip())
            except Exception:
                try:
                    err_file.close()
                except Exception:
                    pass
                if child.poll() is None:
                    child.terminate()

        minimum = min(len(due), 10, max(3, math.ceil(len(due) * 0.10)))
        if len(measured) < minimum:
            print("geo-check inconclusive: %d/%d due; selected=%d select-failed=%d trace-failed=%d" %
                  (len(measured), len(due), totals["select_ok"],
                   totals["select_fail"], totals["trace_fail"]), file=sys.stderr)
            for message in worker_errors:
                if message:
                    print("worker: " + message[-180:], file=sys.stderr)
            return 1
        results.update(measured)

        if os.path.exists(target):
            try:
                shutil.copy2(target, target + ".bak")
            except OSError:
                pass
        tmp = target + ".tmp.%d" % os.getpid()
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(results, f, ensure_ascii=False, separators=(",", ":"))
            f.write("\n")
        os.replace(tmp, target)
        counts = Counter(item["country"] for item in results.values())
        print("geo-checked=%d/%d due, fresh=%d countries=%s" %
              (len(measured), len(due), len(results),
               ",".join("%s:%d" % x for x in sorted(counts.items()))))
        return 0
    except Exception as exc:
        print("geo-check failed: %s" % exc, file=sys.stderr)
        return 1
    finally:
        for child in workers:
            if child.poll() is None:
                child.terminate()
        for child in workers:
            if child.poll() is None:
                try:
                    child.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    child.kill()
        if process is not None and process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=8)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
        shutil.rmtree(workdir, ignore_errors=True)


def worker_main():
    try:
        index = int(sys.argv[2])
        api, token_path, inp, out = sys.argv[3:7]
        token = open(token_path, encoding="ascii").read().strip()
        nodes = json.load(open(inp, encoding="utf-8"))
        found, stats = worker(index, nodes, api, "Authorization: Bearer " + token)
        with open(out, "w", encoding="utf-8") as f:
            json.dump({"found": found, "stats": stats}, f, ensure_ascii=False, separators=(",", ":"))
        return 0
    except Exception:
        import traceback
        traceback.print_exc(file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(worker_main() if len(sys.argv) > 1 and sys.argv[1] == "--worker" else main())
