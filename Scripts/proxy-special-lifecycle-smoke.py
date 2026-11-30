#!/usr/bin/env python3
"""Characterize bundled WireGuard adapter lifecycle without real credentials.

This is a diagnostic, not an assertion that a native delay timeout releases
the tunnel. The local UDP fixture intentionally never completes a handshake.
"""
import base64
import contextlib
import importlib
import json
import os
from pathlib import Path
import secrets
import socket
import threading
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

fixture = importlib.import_module("proxy-engine-smoke")


def main():
    with tempfile.TemporaryDirectory(prefix="harbor-wg-lifecycle-") as directory, contextlib.ExitStack() as stack:
        root = Path(directory)
        root.chmod(0o700)
        peer = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        peer.bind(("127.0.0.1", 0))
        peer.settimeout(.15)
        stack.callback(peer.close)
        packets = []
        stopped = threading.Event()

        def listen():
            while not stopped.is_set():
                try:
                    data, _ = peer.recvfrom(4096)
                    packets.append(len(data))
                except socket.timeout:
                    pass
                except OSError:
                    return

        thread = threading.Thread(target=listen, daemon=True)
        thread.start()
        stack.callback(lambda: (stopped.set(), thread.join(timeout=1)))
        http, socks, ctl = fixture.free_ports(3)
        secret = secrets.token_urlsafe(32)

        def key():
            return base64.b64encode(os.urandom(32)).decode()

        ordinary = {"name": "ordinary", "type": "vless", "server": "127.0.0.1",
                    "port": 9, "uuid": str(uuid.uuid4()), "network": "tcp", "udp": True}
        warp = {"name": "warp", "type": "wireguard", "server": "127.0.0.1",
                "port": peer.getsockname()[1], "ip": "10.0.0.2/32",
                "private-key": key(), "public-key": key(),
                "persistent-keepalive": 5, "udp": True}
        fixture.config(root / "provider.json", {"proxies": [ordinary, warp]})
        config = fixture.config(root / "config.json", {
            "port": http, "socks-port": socks, "bind-address": "127.0.0.1",
            "allow-lan": False, "mode": "rule", "log-level": "warning",
            "external-controller": f"127.0.0.1:{ctl}", "secret": secret,
            "proxy-providers": {"fixture": {"type": "file", "path": "./provider.json",
                                            "health-check": {"enable": False}}},
            "proxy-groups": [{"name": "HARBOR-PROXY", "type": "select",
                              "proxies": ["REJECT"], "use": ["fixture"]}],
            "rules": ["MATCH,HARBOR-PROXY"],
        })
        core = fixture.start(stack, [fixture.MIHOMO, "-d", root, "-f", config],
                             root / "mihomo.log", [http, socks, ctl])

        def api(path, method="GET", body=None):
            opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
            request = urllib.request.Request(f"http://127.0.0.1:{ctl}" + path,
                headers={"Authorization": "Bearer " + secret, "Content-Type": "application/json"},
                data=None if body is None else json.dumps(body).encode(), method=method)
            with opener.open(request, timeout=8) as response:
                return response.status, response.read()

        def current():
            return json.loads(api("/proxies/HARBOR-PROXY")[1])

        def select(name):
            assert api("/proxies/HARBOR-PROXY", "PUT", {"name": name})[0] == 204

        deadline = time.monotonic() + 8
        while "warp" not in current().get("all", []):
            assert time.monotonic() < deadline
            time.sleep(.05)
        select("ordinary")
        time.sleep(.5)
        startup = len(packets)
        select("warp")
        time.sleep(.5)
        selection = len(packets)
        select("ordinary")
        query = urllib.parse.urlencode({"url": "http://192.0.2.1/", "timeout": 1000, "expected": 204})
        try:
            status = api("/providers/proxies/fixture/warp/healthcheck?" + query)[0]
        except urllib.error.HTTPError as error:
            status = error.code
        immediate = len(packets)
        time.sleep(7)
        later = len(packets)
        assert current()["now"] == "ordinary" and core.poll() is None
        assert startup == 0 and selection == 0
        assert status == 504 and immediate > 0
        # A provider replacement may orphan an initialized L3 adapter until
        # Go's finalizer runs. Observe rather than assume a cleanup guarantee.
        fixture.config(root / "provider.next", {"proxies": [ordinary]}).replace(root / "provider.json")
        assert api("/providers/proxies/fixture", "PUT")[0] == 204
        deadline = time.monotonic() + 8
        while "warp" in current().get("all", []):
            assert time.monotonic() < deadline
            time.sleep(.05)
        removed = len(packets)
        time.sleep(7)
        after_removal = len(packets)
        assert current()["now"] == "ordinary" and core.poll() is None
        fixture.stop(core)
        time.sleep(.3)
        end = len(packets)
        time.sleep(6)
        assert len(packets) == end
        print(json.dumps({"startup_packets": startup, "selection_packets": selection,
            "delay_http_status": status, "packets_at_timeout": immediate,
            "packets_7s_after_timeout": later, "packets_at_provider_removal": removed,
            "packets_7s_after_removal": after_removal, "packets_after_process_stop": end,
            "selector_unchanged": True, "real_handshake": False}), flush=True)
        print("PASS: synthetic fixture process stopped; native timeout/removal observations above", flush=True)


if __name__ == "__main__":
    main()
