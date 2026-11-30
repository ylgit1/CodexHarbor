#!/usr/bin/env python3
"""Isolated Mihomo Provider scale benchmark with synthetic VLESS nodes.

The fixture uses local destinations and private temporary files only.
It measures the native control plane, not WAN speed, SwiftUI or XPC.
"""
import concurrent.futures
import contextlib
import http.server
import json
import math
import os
from pathlib import Path
import secrets
import subprocess
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from importlib import import_module

fixture = import_module("proxy-engine-smoke")


class Probe(fixture.Handler):
    def do_HEAD(self):
        self.send_response(204)
        self.end_headers()

    def do_GET(self):
        if self.path == "/delay":
            self.send_response(204)
            self.end_headers()
        else:
            super().do_GET()


def resource_snapshot(pid):
    ps = subprocess.run(["/bin/ps", "-p", str(pid), "-o", "rss=,pcpu="],
                        capture_output=True, text=True, check=True).stdout.split()
    result = {"rss_kib": int(ps[0]), "cpu_percent": float(ps[1])}
    lsof = subprocess.run(["/usr/sbin/lsof", "-nP", "-a", "-p", str(pid), "-Ff"],
                          capture_output=True, text=True)
    if lsof.returncode == 0:
        result["fd_count"] = sum(line[1:].isdigit() for line in lsof.stdout.splitlines() if line.startswith("f"))
    return result


def main():
    with tempfile.TemporaryDirectory(prefix="harbor-provider-scale-") as directory, contextlib.ExitStack() as stack:
        root = Path(directory)
        root.chmod(0o700)
        web = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Probe)
        web.request_queue_size = 64
        stack.callback(web.server_close)
        threading.Thread(target=web.serve_forever, daemon=True).start()
        stack.callback(web.shutdown)
        upstream, http_port, socks, controller = fixture.free_ports(4)
        target = f"http://127.0.0.1:{web.server_port}/delay"
        credential = str(uuid.uuid4())
        secret = secrets.token_urlsafe(32)
        fixture.start_vless_fixture(stack, root, upstream, credential)

        def write_provider(count):
            data = {"proxies": [
                {"name": f"fixture-{i}", "type": "vless", "server": "127.0.0.1",
                 "port": upstream, "uuid": credential, "tls": False, "udp": True, "network": "tcp"}
                for i in range(count)
            ]}
            pending = fixture.config(root / "provider.tmp", data)
            pending.replace(root / "provider.json")

        write_provider(100)
        config = fixture.config(root / "mihomo.json", {
            "port": http_port, "socks-port": socks, "bind-address": "127.0.0.1",
            "allow-lan": False, "mode": "rule", "log-level": "warning",
            "external-controller": f"127.0.0.1:{controller}", "secret": secret,
            "profile": {"store-selected": False},
            "proxy-providers": {"fixture": {"type": "file", "path": "./provider.json",
                                            "health-check": {"enable": False}}},
            "proxy-groups": [{"name": "HARBOR-PROXY", "type": "select", "proxies": ["REJECT"], "use": ["fixture"]}],
            "rules": ["MATCH,HARBOR-PROXY"]})
        core = fixture.start(stack, [fixture.MIHOMO, "-d", root, "-f", config],
                             root / "mihomo.log", [http_port, socks, controller])

        def api(path, method="GET", payload=None):
            # Each worker owns its own opener; no system proxy is inherited.
            opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
            request = urllib.request.Request(
                f"http://127.0.0.1:{controller}{path}",
                headers={"Authorization": "Bearer " + secret, "Content-Type": "application/json"},
                data=None if payload is None else json.dumps(payload).encode(), method=method)
            with opener.open(request, timeout=8) as response:
                body = response.read()
                return response.status, json.loads(body) if body else None

        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            group = api("/proxies/HARBOR-PROXY")[1]
            if "fixture-0" in group.get("all", []):
                break
            time.sleep(0.05)
        else:
            raise RuntimeError("Provider not loaded: " + str(group.get("all", [])[:3]))
        assert api("/proxies/HARBOR-PROXY", "PUT", {"name": "fixture-0"})[0] == 204
        query = urllib.parse.urlencode({"url": target, "timeout": 5000, "expected": 204})

        def delay(i):
            try:
                status, result = api(f"/providers/proxies/fixture/fixture-{i}/healthcheck?" + query)
                if status == 200 and result["delay"] > 0:
                    tested = api(f"/providers/proxies/fixture/fixture-{i}")[1]["extra"][target]
                    if tested["alive"] and tested["history"][-1]["delay"] == result["delay"]:
                        return "success"
                return "invalid_result"
            except urllib.error.HTTPError as error:
                return f"HTTP_{error.code}"
            except (OSError, urllib.error.URLError):
                return "transport_error"

        switches = []
        for i in range(100):
            name = f"fixture-{i % 2}"
            started = time.monotonic()
            assert api("/proxies/HARBOR-PROXY", "PUT", {"name": name})[0] == 204
            assert api("/proxies/HARBOR-PROXY")[1]["now"] == name
            switches.append((time.monotonic() - started) * 1000)
        switches.sort()
        assert api("/proxies/HARBOR-PROXY", "PUT", {"name": "fixture-0"})[0] == 204
        print(json.dumps({"selection_count": len(switches),
            "p50_ms": round(switches[49], 2), "p95_ms": round(switches[94], 2),
            "max_ms": round(switches[-1], 2), "kept_pid": core.poll() is None}), flush=True)

        for count in [100, 500, 1000]:
            if count != 100:
                started = time.monotonic()
                write_provider(count)
                assert api("/providers/proxies/fixture", "PUT")[0] == 204
                update_ms = round((time.monotonic() - started) * 1000, 2)
            else:
                update_ms = None
            assert api("/proxies/HARBOR-PROXY")[1]["now"] == "fixture-0"
            assert core.poll() is None
            before = resource_snapshot(core.pid)
            started = time.monotonic()
            # Bounded in-flight requests; workers pull the next node
            # immediately. All test connections are to a controlled server.
            with concurrent.futures.ThreadPoolExecutor(max_workers=12) as executor:
                results = list(executor.map(delay, range(count)))
            seconds = round(time.monotonic() - started, 3)
            assert len(results) == count
            assert api("/proxies/HARBOR-PROXY")[1]["now"] == "fixture-0"
            assert core.poll() is None
            time.sleep(1)
            after = resource_snapshot(core.pid)
            outcomes = {key: results.count(key) for key in sorted(set(results))}
            assert outcomes == {"success": count}, outcomes
            print(json.dumps({"nodes": count, "outcomes": outcomes, "seconds": seconds,
                              "provider_update_ms": update_ms, "before": before, "after": after}), flush=True)
        print("PASS: 100/500/1000 nodes attempted, one PID, 12 workers, unchanged selector; see outcomes for delay failures", flush=True)
    print("PASS: fixture resources released", flush=True)


if __name__ == "__main__":
    main()
