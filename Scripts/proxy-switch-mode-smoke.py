#!/usr/bin/env python3
"""Verify immediate and smooth native Selector changes on isolated TCP flows."""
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


def run():
    with tempfile.TemporaryDirectory(prefix="harbor-switch-mode-") as d, contextlib.ExitStack() as stack:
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
        upstream = f.start_vless_fixture(stack, root, remote, credential, hosts={"fixture.invalid": "127.0.0.1"})
        node = {"name": "native", "type": "vless", "server": "127.0.0.1", "port": remote,
                "uuid": credential, "network": "tcp", "udp": True}
        f.config(root / "provider.json", {"proxies": [node, dict(node, name="native-b")]})
        doc = {"port": http, "socks-port": socks, "allow-lan": False, "bind-address": "127.0.0.1",
               "mode": "rule", "log-level": "warning", "external-controller": f"127.0.0.1:{ctl}",
               "secret": secret, "profile": {"store-selected": False},
               "proxy-providers": {"fixture": {"type": "file", "path": "./provider.json", "health-check": {"enable": False}}},
               "proxy-groups": [{"name": "HARBOR-PROXY", "type": "select", "proxies": ["REJECT"], "use": ["fixture"]}],
               "rules": ["DOMAIN,fixture.invalid,HARBOR-PROXY", "IP-CIDR,127.0.0.0/8,DIRECT,no-resolve", "MATCH,HARBOR-PROXY"]}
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
        while not {"native", "native-b"}.issubset(selected()["all"]):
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
        hostname = b"fixture.invalid"
        domain = b"\x03" + bytes([len(hostname)]) + hostname
        flow = connect(local)
        routed = connect(domain)
        for client in (flow, routed):
            client.sendall(b"before")
            assert read_exact(client, 6) == b"before"
        connections = json.loads(api("/connections")[1])["connections"]
        assert any("native" in c["chains"] for c in connections), connections
        assert any("DIRECT" in c["chains"] for c in connections), connections

        # Smooth: native Selector PUT alone. Existing A and DIRECT
        # streams continue, new streams use B.
        assert api("/proxies/HARBOR-PROXY", "PUT", {"name": "native-b"})[0] == 204
        def echo(client, payload):
            client.sendall(payload)
            assert read_exact(client, len(payload)) == payload
        echo(flow, b"direct-smooth")
        echo(routed, b"old-smooth")
        new = connect(domain)
        echo(new, b"new-smooth")
        connections = json.loads(api("/connections")[1])["connections"]
        assert any("native" in c["chains"] and "HARBOR-PROXY" in c["chains"] for c in connections)
        assert any("native-b" in c["chains"] and "HARBOR-PROXY" in c["chains"] for c in connections)
        # Immediate: same chain filter as HarborMihomoController.
        assert api("/proxies/HARBOR-PROXY", "PUT", {"name": "native"})[0] == 204
        closed = 0
        for c in json.loads(api("/connections")[1])["connections"]:
            if "HARBOR-PROXY" in c["chains"] and "native" not in c["chains"]:
                assert api("/connections/" + c["id"], "DELETE")[0] == 204
                closed += 1
        assert closed == 1, closed
        try:
            echo(new, b"should-close")
        except (OSError, EOFError):
            pass
        else:
            raise AssertionError("Old B connection remained usable")
        echo(flow, b"direct-immediate")
        echo(routed, b"current-immediate")
        fresh = connect(domain)
        echo(fresh, b"new-immediate")
        assert selected()["now"] == "native" and core.poll() is None
        print(json.dumps({"smooth_old_proxy_survived": True,
            "smooth_new_proxy_selected": True, "immediate_old_proxy_closed": closed,
            "direct_flow_survived_both": True, "current_proxy_preserved": True,
            "same_primary_pid": True}), flush=True)


if __name__ == "__main__":
    run()
