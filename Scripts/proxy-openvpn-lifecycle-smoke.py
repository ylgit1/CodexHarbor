#!/usr/bin/env python3
"""Local OpenVPN provider removal lifecycle diagnostic, no valid remote peer."""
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
    with tempfile.TemporaryDirectory(prefix="harbor-ovpn-lifecycle-") as directory, contextlib.ExitStack() as stack:
        root = Path(directory)
        root.chmod(0o700)
        cert, key = root / "cert", root / "key"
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
        http, socks, ctl = f.free_ports(3)
        secret = secrets.token_urlsafe(32)
        ordinary = {"name": "ordinary", "type": "vless", "server": "127.0.0.1", "port": 9,
                    "uuid": str(uuid.uuid4()), "network": "tcp", "udp": True}
        relay = {"name": "relay", "type": "openvpn", "server": "127.0.0.1", "port": peer.getsockname()[1],
                 "proto": "udp", "dev": "tun", "ca": cert.read_text(), "cert": cert.read_text(),
                 "key": key.read_text(), "cipher": "AES-128-CBC", "auth": "SHA256", "handshake-timeout": 20}
        f.config(root / "provider.json", {"proxies": [ordinary, relay]})
        cfg = f.config(root / "config.json", {
            "port": http, "socks-port": socks, "allow-lan": False, "bind-address": "127.0.0.1",
            "mode": "rule", "log-level": "warning", "secret": secret,
            "external-controller": f"127.0.0.1:{ctl}", "profile": {"store-selected": False},
            "proxy-providers": {"fixture": {"type": "file", "path": "./provider.json", "health-check": {"enable": False}}},
            "proxy-groups": [{"name": "HARBOR-PROXY", "type": "select", "proxies": ["REJECT"], "use": ["fixture"]}],
            "rules": ["MATCH,HARBOR-PROXY"]})
        core = f.start(stack, [f.MIHOMO, "-d", root, "-f", cfg], root / "core.log", [http, socks, ctl])
        def api(path, method="GET", body=None):
            request = urllib.request.Request(f"http://127.0.0.1:{ctl}" + path, method=method,
                data=None if body is None else json.dumps(body).encode(),
                headers={"Authorization": "Bearer " + secret, "Content-Type": "application/json"})
            with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(request, timeout=8) as response:
                return response.status, response.read()
        deadline = time.monotonic() + 8
        while "relay" not in json.loads(api("/proxies/HARBOR-PROXY")[1]).get("all", []):
            assert time.monotonic() < deadline
            time.sleep(.05)
        assert api("/proxies/HARBOR-PROXY", "PUT", {"name": "ordinary"})[0] == 204
        time.sleep(.3)
        before = len(packets)
        assert api("/proxies/HARBOR-PROXY", "PUT", {"name": "relay"})[0] == 204
        time.sleep(.3)
        after_select = len(packets)
        assert api("/proxies/HARBOR-PROXY", "PUT", {"name": "ordinary"})[0] == 204
        query = urllib.parse.urlencode({"url": "http://192.0.2.1/", "timeout": 3000, "expected": 204})
        try:
            status = api("/providers/proxies/fixture/relay/healthcheck?" + query)[0]
        except urllib.error.HTTPError as error:
            status = error.code
        at_timeout = len(packets)
        time.sleep(5)
        after_timeout = len(packets)
        f.config(root / "provider.next", {"proxies": [ordinary]}).replace(root / "provider.json")
        assert api("/providers/proxies/fixture", "PUT")[0] == 204
        at_removal = len(packets)
        time.sleep(7)
        after_removal = len(packets)
        assert json.loads(api("/proxies/HARBOR-PROXY")[1])["now"] == "ordinary" and core.poll() is None
        f.stop(core)
        time.sleep(.3)
        stopped_count = len(packets)
        time.sleep(5)
        assert len(packets) == stopped_count
        assert before == 0 and after_select == 0 and status in (503, 504) and at_timeout > 0
        print(json.dumps({"startup_packets": before, "select_packets": after_select, "delay_status": status,
            "at_timeout": at_timeout, "5s_after_timeout": after_timeout, "at_removal": at_removal,
            "7s_after_removal": after_removal, "packets_after_stop": len(packets) - stopped_count,
            "real_handshake": False, "selector_unchanged": True}), flush=True)


if __name__ == "__main__":
    main()
