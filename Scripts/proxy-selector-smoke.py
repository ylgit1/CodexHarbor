#!/usr/bin/env python3
"""Network Proxy 3.0 capability gate. Isolated loopback only; never changes
system proxy settings or reads user nodes/credentials. Not a live VPN test."""
import contextlib
import http.server
import json
import math
from pathlib import Path
import secrets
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


def main():
    with tempfile.TemporaryDirectory(prefix="harbor-selector-smoke-") as directory, contextlib.ExitStack() as stack:
        root = Path(directory)
        root.chmod(0o700)
        web = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Probe)
        stack.callback(web.server_close)
        threading.Thread(target=web.serve_forever, daemon=True).start()
        stack.callback(web.shutdown)
        upstream, http_port, socks, controller, auxiliary = fixture.free_ports(5)
        target = f"http://127.0.0.1:{web.server_port}/"
        credential = str(uuid.uuid4())
        secret = secrets.token_urlsafe(32)
        fixture.start_vless_fixture(stack, root, upstream, credential, socks_port=auxiliary)

        def node(name):
            return {"name": name, "type": "vless", "server": "127.0.0.1",
                    "port": upstream, "uuid": credential, "tls": False,
                    "udp": True, "network": "tcp"}

        def provider(names):
            # Atomic replacement, without ever writing any real credentials.
            new = fixture.config(root / "provider.tmp", {"proxies": [node(n) for n in names]})
            new.replace(root / "provider.json")

        provider(["fixture-a", "fixture-b"])
        configuration = fixture.config(root / "mihomo.json", {
            "port": http_port, "socks-port": socks, "bind-address": "127.0.0.1",
            "allow-lan": False, "mode": "rule", "log-level": "warning",
            "external-controller": f"127.0.0.1:{controller}", "secret": secret,
            "profile": {"store-selected": False},
            "proxies": [{"name": "fixture-socks", "type": "socks5",
                         "server": "127.0.0.1", "port": auxiliary, "udp": True}],
            "proxy-providers": {"fixture": {"type": "file", "path": "./provider.json",
                                            "health-check": {"enable": False}}},
            "proxy-groups": [{"name": "HARBOR-PROXY", "type": "select",
                              "proxies": ["fixture-socks"], "use": ["fixture"]}],
            "rules": ["MATCH,HARBOR-PROXY"]})
        core = fixture.start(stack, [fixture.MIHOMO, "-d", root, "-f", configuration],
                             root / "mihomo.log", [http_port, socks, controller])
        pid = core.pid
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

        def api(path, method="GET", payload=None, auth=True):
            headers = {"Content-Type": "application/json"}
            if auth:
                headers["Authorization"] = "Bearer " + secret
            body = None if payload is None else json.dumps(payload).encode()
            req = urllib.request.Request(f"http://127.0.0.1:{controller}{path}",
                                         data=body, headers=headers, method=method)
            with opener.open(req, timeout=6) as response:
                raw = response.read()
                return response.status, json.loads(raw) if raw else None

        def selected():
            return api("/proxies/HARBOR-PROXY")[1]["now"]

        def select(name):
            assert api("/proxies/HARBOR-PROXY", "PUT", {"name": name})[0] == 204

        try:
            api("/proxies", auth=False)
            raise AssertionError("Unauthenticated controller accepted")
        except urllib.error.HTTPError as error:
            assert error.code == 401, error.code
        print("PASS: controller rejects unauthenticated requests", flush=True)
        select("fixture-a")
        assert selected() == "fixture-a"
        fixture.request(http_port, "http", target)
        fixture.request(socks, "socks5h", target)
        select("fixture-socks")
        fixture.request(http_port, "http", target)
        fixture.request(socks, "socks5h", target)
        print("PASS: native Provider VLESS and Mihomo SOCKS auxiliary TCP path", flush=True)
        select("fixture-a")
        query = urllib.parse.urlencode({"url": target, "timeout": 5000})
        status, value = api("/providers/proxies/fixture/fixture-b/healthcheck?" + query)
        assert status == 200 and isinstance(value["delay"], int) and value["delay"] > 0
        assert selected() == "fixture-a"
        print("PASS: native Provider node delay, unchanged selector", flush=True)
        provider(["fixture-a", "fixture-b", "fixture-c"])
        assert api("/providers/proxies/fixture", "PUT")[0] == 204
        assert selected() == "fixture-a"
        select("fixture-c")
        assert selected() == "fixture-c"
        fixture.request(http_port, "http", target)
        print("PASS: file Provider hot update and newly loaded node", flush=True)
        timings = []
        for i in range(1000):
            name = ("fixture-a", "fixture-b")[i % 2]
            before = time.perf_counter_ns()
            select(name)
            timings.append((time.perf_counter_ns() - before) / 1e6)
        assert selected() == "fixture-b" and core.poll() is None and core.pid == pid
        fixture.request(http_port, "http", target)
        fixture.request(socks, "socks5h", target)
        timings.sort()
        percentile = lambda p: timings[math.ceil(len(timings) * p) - 1]
        print(f"PASS: 1000 selector PUTs, same PID and listeners; API P50={percentile(.5):.2f}ms P95={percentile(.95):.2f}ms", flush=True)
    print("PASS: fixture processes and private temporary directory released", flush=True)


if __name__ == "__main__":
    main()
