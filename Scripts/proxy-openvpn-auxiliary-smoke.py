#!/usr/bin/env python3
"""Real Mihomo auxiliary lifecycle with a synthetic OpenVPN UDP peer.
No production listeners, system proxy changes, or remote credentials.
"""
import contextlib
import importlib
import json
from pathlib import Path
import secrets
import socket
import subprocess
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

f = importlib.import_module("proxy-engine-smoke")


def main():
    with tempfile.TemporaryDirectory(prefix="harbor-relay-aux-") as d, contextlib.ExitStack() as stack:
        root = Path(d)
        root.chmod(0o700)
        inner = root / "relay-runtime"
        inner.mkdir(mode=0o700)
        cert, key = root / "cert.pem", root / "key.pem"
        subprocess.run(["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                        "-subj", "/CN=harbor-isolated", "-keyout", str(key), "-out", str(cert)],
                       check=True, capture_output=True)
        peer = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        peer.bind(("127.0.0.1", 0))
        peer.settimeout(.1)
        stack.callback(peer.close)
        stopped = threading.Event()
        packets = []

        def receive():
            while not stopped.is_set():
                try:
                    data, _ = peer.recvfrom(65536)
                    packets.append(len(data))
                except socket.timeout:
                    pass
                except OSError:
                    return

        thread = threading.Thread(target=receive, daemon=True)
        thread.start()
        stack.callback(lambda: (stopped.set(), thread.join(timeout=1)))
        http, socks, ctl, helper_port = f.free_ports(4)
        secret, user, password = (secrets.token_urlsafe(32) for _ in range(3))
        ordinary = {"name": "ordinary", "type": "vless", "server": "127.0.0.1", "port": 9,
                    "uuid": str(uuid.uuid4()), "network": "tcp", "udp": True}
        compat = {"name": "relay", "type": "socks5", "server": "127.0.0.1", "port": helper_port,
                  "username": user, "password": password, "udp": True}
        relay = {"name": "selected", "type": "openvpn", "server": "127.0.0.1", "port": peer.getsockname()[1],
                 "proto": "udp", "dev": "tun", "ca": cert.read_text(), "cert": cert.read_text(),
                 "key": key.read_text(), "cipher": "AES-128-CBC", "auth": "SHA256", "handshake-timeout": 20}

        def provider(nodes):
            f.config(root / "provider.next", {"proxies": nodes}).replace(root / "provider.json")

        provider([ordinary])
        main_config = f.config(root / "main.json", {
            "port": http, "socks-port": socks, "allow-lan": False, "bind-address": "127.0.0.1",
            "mode": "rule", "log-level": "warning", "external-controller": f"127.0.0.1:{ctl}",
            "secret": secret, "profile": {"store-selected": False},
            "proxy-providers": {"fixture": {"type": "file", "path": "./provider.json", "health-check": {"enable": False}}},
            "proxy-groups": [{"name": "HARBOR-PROXY", "type": "select", "proxies": ["REJECT"], "use": ["fixture"]}],
            "rules": ["MATCH,HARBOR-PROXY"]})
        main = f.start(stack, [f.MIHOMO, "-d", root, "-f", main_config], root / "main.log", [http, socks, ctl])
        original = main.pid

        def api(path, method="GET", body=None):
            request = urllib.request.Request(f"http://127.0.0.1:{ctl}" + path, method=method,
                data=None if body is None else json.dumps(body).encode(),
                headers={"Authorization": "Bearer " + secret, "Content-Type": "application/json"})
            with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(request, timeout=8) as result:
                return result.status, result.read()

        def selection():
            return json.loads(api("/proxies/HARBOR-PROXY")[1])

        deadline = time.monotonic() + 8
        while "ordinary" not in selection().get("all", []):
            assert time.monotonic() < deadline
            time.sleep(.05)
        assert api("/proxies/HARBOR-PROXY", "PUT", {"name": "ordinary"})[0] == 204
        assert not packets
        helper_config = f.config(root / "relay.json", {
            "socks-port": helper_port, "allow-lan": False, "bind-address": "127.0.0.1",
            "mode": "rule", "log-level": "warning", "authentication": [user + ":" + password],
            "skip-auth-prefixes": [], "proxies": [relay], "rules": ["MATCH,selected"]})
        helper = f.start(stack, [f.MIHOMO, "-d", inner, "-f", helper_config], root / "relay.log", [helper_port])
        with socket.create_connection(("127.0.0.1", helper_port), timeout=2) as unauthorized:
            unauthorized.sendall(b"\x05\x01\x00")
            response = unauthorized.recv(2)
            print("No-auth negotiation response:", response.hex(), flush=True)
            assert response in (b"\x05\xff", b"\x05\x02", b""), response
        with socket.create_connection(("127.0.0.1", helper_port), timeout=2) as wrong:
            wrong.sendall(b"\x05\x01\x02")
            assert wrong.recv(2) == b"\x05\x02"
            wrong.sendall(b"\x01\x01x\x01y")
            response = wrong.recv(2)
            print("Wrong-credential response:", response.hex(), flush=True)
            assert response in (b"", b"\x01\x01"), response
        provider([ordinary, compat])
        assert api("/providers/proxies/fixture", "PUT")[0] == 204
        assert selection()["now"] == "ordinary"
        assert api("/proxies/HARBOR-PROXY", "PUT", {"name": "relay"})[0] == 204
        assert not packets
        query = urllib.parse.urlencode({"url": "http://192.0.2.1/", "timeout": 3000, "expected": 204})
        try:
            status = api("/providers/proxies/fixture/relay/healthcheck?" + query)[0]
        except urllib.error.HTTPError as error:
            status = error.code
        assert status in (503, 504) and packets
        observed = len(packets)
        assert api("/proxies/HARBOR-PROXY", "PUT", {"name": "ordinary"})[0] == 204
        f.stop(helper)
        provider([ordinary])
        assert api("/providers/proxies/fixture", "PUT")[0] == 204
        time.sleep(.3)
        after = len(packets)
        time.sleep(7)
        assert len(packets) == after
        assert helper.poll() is not None and main.poll() is None and main.pid == original
        assert selection()["now"] == "ordinary" and "relay" not in selection()["all"]
        print(json.dumps({"unauthenticated_rejected": True, "handshake_packets": observed,
                          "delay_status": status, "post_retirement_packets": len(packets)-after,
                          "primary_pid_unchanged": True, "real_handshake": False}), flush=True)


if __name__ == "__main__":
    main()
