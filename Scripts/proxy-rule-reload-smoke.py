#!/usr/bin/env python3
"""Characterize native config reload on a disposable main core.
Reports behavior; not an assertion of transactional live rule support.
"""
import contextlib
import importlib
import json
from pathlib import Path
import secrets
import socket
import socketserver
import struct
import tempfile
import threading
import time
import urllib.request
import uuid

f = importlib.import_module("proxy-engine-smoke")


class Echo(socketserver.BaseRequestHandler):
    def handle(self):
        while True:
            data = self.request.recv(4096)
            if not data:
                return
            self.request.sendall(data)


def read_exact(sock, count):
    result = b""
    while len(result) < count:
        chunk = sock.recv(count - len(result))
        if not chunk:
            raise EOFError()
        result += chunk
    return result


def run(store_selected):
    with tempfile.TemporaryDirectory(prefix="harbor-rule-reload-") as d, contextlib.ExitStack() as stack:
        root = Path(d)
        root.chmod(0o700)
        server = socketserver.ThreadingTCPServer(("127.0.0.1", 0), Echo)
        server.daemon_threads = True
        stack.callback(server.server_close)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        stack.callback(server.shutdown)
        http, socks, ctl, remote = f.free_ports(4)
        secret = secrets.token_urlsafe(32)
        credential = str(uuid.uuid4())
        upstream = f.start_vless_fixture(stack, root, remote, credential)
        node = {"name": "native", "type": "vless", "server": "127.0.0.1", "port": remote,
                "uuid": credential, "network": "tcp", "udp": True}
        f.config(root / "provider.json", {"proxies": [node]})
        doc = {"port": http, "socks-port": socks, "allow-lan": False, "bind-address": "127.0.0.1",
               "mode": "rule", "log-level": "warning", "external-controller": f"127.0.0.1:{ctl}",
               "secret": secret, "profile": {"store-selected": store_selected},
               "proxy-providers": {"fixture": {"type": "file", "path": "./provider.json", "health-check": {"enable": False}}},
               "proxy-groups": [{"name": "HARBOR-PROXY", "type": "select", "proxies": ["REJECT"], "use": ["fixture"]}],
               "rules": ["DOMAIN,localhost,HARBOR-PROXY", "IP-CIDR,127.0.0.0/8,DIRECT,no-resolve", "MATCH,HARBOR-PROXY"]}
        config = f.config(root / "config.json", doc)
        core = f.start(stack, [f.MIHOMO, "-d", root, "-f", config], root / "main.log", [http, socks, ctl])

        def api(path, method="GET", body=None):
            q = urllib.request.Request(f"http://127.0.0.1:{ctl}" + path, method=method,
                data=None if body is None else json.dumps(body).encode(),
                headers={"Authorization": "Bearer " + secret, "Content-Type": "application/json"})
            with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(q, timeout=8) as r:
                return r.status, r.read()

        def selected():
            return json.loads(api("/proxies/HARBOR-PROXY")[1])

        deadline = time.monotonic() + 8
        while "native" not in selected()["all"]:
            assert time.monotonic() < deadline
            time.sleep(.05)
        assert api("/proxies/HARBOR-PROXY", "PUT", {"name": "native"})[0] == 204
        def connect(target):
            flow = stack.enter_context(socket.create_connection(("127.0.0.1", socks), timeout=2))
            flow.sendall(b"\x05\x01\x00")
            assert read_exact(flow, 2) == b"\x05\x00"
            flow.sendall(b"\x05\x01\x00" + target + struct.pack("!H", server.server_address[1]))
            header = read_exact(flow, 4)
            assert header[:2] == b"\x05\x00", header
            size = 4 if header[3] == 1 else 16 if header[3] == 4 else read_exact(flow, 1)[0]
            read_exact(flow, size + 2)
            return flow
        local = b"\x01" + socket.inet_aton("127.0.0.1")
        domain = b"\x03\x09localhost"
        flow = connect(local)
        routed = connect(domain)
        for client in (flow, routed):
            client.sendall(b"before")
            assert read_exact(client, 6) == b"before"
        connections = json.loads(api("/connections")[1])["connections"]
        assert any("native" in c["chains"] for c in connections), connections
        assert any("DIRECT" in c["chains"] for c in connections), connections

        halt = threading.Event()
        samples = []
        def listener_probe():
            while not halt.is_set():
                try:
                    with socket.create_connection(("127.0.0.1", socks), timeout=.1):
                        samples.append(True)
                except OSError:
                    samples.append(False)
                time.sleep(.005)
        sampler = threading.Thread(target=listener_probe, daemon=True)
        sampler.start()
        try:
            doc["rules"].insert(0, "DOMAIN,fixture.invalid,DIRECT")
            f.config(root / "next.json", doc).replace(config)
            start = time.monotonic()
            status = api("/configs?force=true", "PUT", {"path": str(config)})[0]
            elapsed = round((time.monotonic() - start) * 1000, 2)
            choice = selected()["now"]
            def survived(client):
                try:
                    client.sendall(b"after")
                    return read_exact(client, 5) == b"after"
                except (OSError, EOFError):
                    return False
            survives = survived(flow)
            proxy_survives = survived(routed)
            time.sleep(.2)
        finally:
            halt.set()
            sampler.join(timeout=2)
        rules = json.loads(api("/rules")[1])["rules"]
        # Existing flows are not reclassified. A new forced-proxy flow
        # must fail closed when the upstream disappears.
        f.stop(upstream)
        leaked = False
        if store_selected:
            try:
                refused = connect(domain)
                refused.sendall(b"should-not-echo")
                leaked = read_exact(refused, 15) == b"should-not-echo"
            except (OSError, EOFError, AssertionError):
                pass
            assert not leaked, "Forced route fell back to DIRECT"
        fresh = connect(local)
        fresh.sendall(b"direct")
        assert read_exact(fresh, 6) == b"direct"
        print(json.dumps({"store_selected": store_selected, "reload_status": status, "reload_ms": elapsed,
            "selected_after": choice, "main_pid_unchanged": core.poll() is None,
            "direct_flow_survived": survives, "proxy_flow_survived": proxy_survives, "listener_samples": len(samples),
            "listener_connect_failures": samples.count(False),
            "new_rule_present": any(r.get("payload") == "fixture.invalid" for r in rules)}), flush=True)


if __name__ == "__main__":
    for enabled in (False, True):
        run(enabled)
