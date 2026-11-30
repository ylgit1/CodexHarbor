#!/usr/bin/env python3
"""Observe native OpenVPN transport through each explicit underlay.
Disposable local peers deliberately do not complete an OpenVPN handshake.
This verifies transport selection and no direct fallback, not public exit IP.
"""
import base64
import contextlib
import importlib
import json
import os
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

fixture = importlib.import_module("proxy-engine-smoke")


def peer(stack, proto):
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM if proto == "tcp" else socket.SOCK_DGRAM)
    sock.bind(("127.0.0.1", 0))
    sock.settimeout(.1)
    if proto == "tcp":
        sock.listen(8)
    stack.callback(sock.close)
    packets = []
    stopped = threading.Event()

    def listen():
        while not stopped.is_set():
            try:
                if proto == "tcp":
                    client, _ = sock.accept()
                    packets.append(1)
                    client.close()
                else:
                    data, _ = sock.recvfrom(65536)
                    packets.append(len(data))
            except socket.timeout:
                pass
            except OSError:
                return

    thread = threading.Thread(target=listen, daemon=True)
    thread.start()
    stack.callback(lambda: (stopped.set(), thread.join(timeout=1)))
    return sock.getsockname()[1], packets


def check(root, cert, key, proto, route):
    root.mkdir(mode=0o700)
    with contextlib.ExitStack() as stack:
        relay_port, relay_packets = peer(stack, proto)
        wg_port, wg_packets = peer(stack, "udp")
        incoming, control, helper_port = fixture.free_ports(3)
        secret = secrets.token_urlsafe(32)
        credential = str(uuid.uuid4())
        access = root / "access.log"
        upstream = None
        helper = None
        username, password = secrets.token_hex(24), secrets.token_hex(24)
        if route in ("vless", "native-socks"):
            upstream = fixture.start_vless_fixture(stack, root, incoming, credential, access_log=access)
            if route == "native-socks":
                helper_config = fixture.config(root / "helper.json", {
                    "allow-lan": False, "bind-address": "127.0.0.1", "socks-port": helper_port,
                    "skip-auth-prefixes": [], "authentication": [f"{username}:{password}"],
                    "mode": "rule", "log-level": "warning",
                    "proxies": [{"name": "upstream", "type": "vless", "server": "127.0.0.1",
                                 "port": incoming, "uuid": credential, "network": "tcp", "udp": True}],
                    "rules": ["MATCH,upstream"]})
                helper = fixture.start(stack, [fixture.MIHOMO, "-d", root, "-f", helper_config],
                                       root / "helper.log", [helper_port])

        relay = {"name": "relay", "type": "openvpn",
                 "server": "192.0.2.2" if route == "wireguard" else "127.0.0.1",
                 "port": relay_port, "proto": proto, "dev": "tun",
                 "ca": cert, "cert": cert, "key": key, "cipher": "AES-128-CBC",
                 "auth": "SHA256", "handshake-timeout": 20}
        proxies = [relay]
        if route == "vless":
            relay["dialer-proxy"] = "underlay"
            proxies.append({"name": "underlay", "type": "vless", "server": "127.0.0.1",
                            "port": incoming, "uuid": credential, "network": "tcp", "udp": True})
        elif route == "native-socks":
            relay["dialer-proxy"] = "underlay"
            proxies.append({"name": "underlay", "type": "socks5", "server": "127.0.0.1",
                            "port": helper_port, "username": username, "password": password, "udp": True})
        elif route == "wireguard":
            relay["dialer-proxy"] = "underlay"
            proxies.append({"name": "underlay", "type": "wireguard",
                "server": "127.0.0.1", "port": wg_port, "ip": "10.0.0.2/32",
                "private-key": base64.b64encode(os.urandom(32)).decode(),
                "public-key": base64.b64encode(os.urandom(32)).decode(), "udp": True})

        config = fixture.config(root / "mihomo.json", {
            "allow-lan": False, "bind-address": "127.0.0.1", "mode": "rule",
            "log-level": "warning", "external-controller": f"127.0.0.1:{control}",
            "secret": secret, "proxies": proxies, "rules": ["MATCH,REJECT"]
        })

        def launch():
            core = fixture.start(stack, [fixture.MIHOMO, "-d", root, "-f", config],
                                 root / "mihomo.log", [control])
            # The REST listener may open before its outbound table is ready.
            # Wait only for local metadata, never perform a preflight probe.
            deadline = time.monotonic() + 5
            opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
            request = urllib.request.Request(f"http://127.0.0.1:{control}/proxies/relay",
                headers={"Authorization": "Bearer " + secret})
            while time.monotonic() < deadline:
                try:
                    with opener.open(request, timeout=1) as result:
                        if json.load(result).get("name") == "relay":
                            return core
                except OSError:
                    pass
                time.sleep(.05)
            raise RuntimeError("Local relay outbound metadata not ready")

        def delay():
            query = urllib.parse.urlencode({"url": "http://192.0.2.1/", "timeout": 1500, "expected": 204})
            request = urllib.request.Request(f"http://127.0.0.1:{control}/proxies/relay/delay?{query}",
                                              headers={"Authorization": "Bearer " + secret})
            try:
                with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(request, timeout=6) as result:
                    return result.status
            except urllib.error.HTTPError as error:
                return error.code

        core = launch()
        status = delay()
        assert status in (503, 504), (proto, route, status)
        fixture.stop(core)
        time.sleep(.2)
        evidence = {"transport": proto, "underlay": route, "delay_status": status,
                    "relay_packets": len(relay_packets), "wireguard_packets": len(wg_packets)}
        if route == "direct":
            assert relay_packets and not wg_packets
        elif route == "wireguard":
            assert wg_packets and not relay_packets
        else:
            assert relay_packets and not wg_packets
            assert any(f"127.0.0.1:{relay_port}" in line and f"[{proto.upper()}]" in line
                       for line in access.read_text().splitlines())
            # Fresh client after the fixture underlay has stopped. No stale
            # connection or previous handshake can hide a direct retry.
            fixture.stop(helper if helper is not None else upstream)
            before = len(relay_packets)
            core = launch()
            assert delay() in (503, 504)
            fixture.stop(core)
            time.sleep(.2)
            assert len(relay_packets) == before, "unexpected direct fallback"
            evidence["underlay_loss_direct_packets"] = len(relay_packets) - before
        print(json.dumps(evidence), flush=True)


def main():
    with tempfile.TemporaryDirectory(prefix="harbor-chain-transport-") as directory:
        root = Path(directory)
        root.chmod(0o700)
        cert, key = root / "cert.pem", root / "key.pem"
        subprocess.run(["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048",
                        "-nodes", "-days", "1", "-subj", "/CN=harbor-test",
                        "-keyout", str(key), "-out", str(cert)], check=True, capture_output=True)
        for proto in ("tcp", "udp"):
            for route in ("direct", "vless", "wireguard", "native-socks"):
                check(root / (proto + "-" + route), cert.read_text(), key.read_text(), proto, route)
        print("PASS: eight synthetic transport paths; VLESS and SOCKS underlay loss fails closed. No real VPN handshake.", flush=True)


if __name__ == "__main__":
    main()
