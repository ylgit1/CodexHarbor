#!/usr/bin/env python3
"""Bundled Mihomo parse/constructor capability audit (synthetic data).
Does not establish a remote tunnel; a successful -t is not proof of connectivity.
"""
import base64
import contextlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import uuid
from importlib import import_module

fixture = import_module("proxy-engine-smoke")


def main():
    with tempfile.TemporaryDirectory(prefix="harbor-protocol-capability-") as directory:
        root = Path(directory)
        root.chmod(0o700)
        cert = root / "certificate.pem"
        key = root / "private.pem"
        subprocess.run(["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                        "-keyout", str(key), "-out", str(cert), "-days", "1",
                        "-subj", "/CN=harbor-isolated-fixture"], check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        key.chmod(0o600)
        uid = str(uuid.uuid4())
        wg_key = lambda: base64.b64encode(os.urandom(32)).decode()
        reality_key = base64.urlsafe_b64encode(os.urandom(32)).decode().rstrip("=")
        base = {"server": "127.0.0.1", "port": 9, "udp": True}
        vless = {"type": "vless", "uuid": uid, "network": "tcp"}
        nodes = {
            "vless-tcp": vless,
            "vless-tls-ws": {**vless, "tls": True, "servername": "fixture.invalid",
                             "network": "ws", "ws-opts": {"path": "/fixture", "headers": {"Host": "fixture.invalid"}}},
            "vless-tls-grpc": {**vless, "tls": True, "servername": "fixture.invalid",
                               "network": "grpc", "grpc-opts": {"grpc-service-name": "fixture"}},
            "vless-reality": {**vless, "tls": True, "servername": "fixture.invalid",
                              "client-fingerprint": "chrome", "flow": "xtls-rprx-vision",
                              "reality-opts": {"public-key": reality_key, "short-id": "0123456789abcdef"}},
            "vless-http-upgrade": {**vless, "network": "ws", "ws-opts": {"path": "/", "v2ray-http-upgrade": True}},
            "vless-xhttp": {**vless, "network": "xhttp", "xhttp-opts": {"path": "/fixture", "mode": "auto"}},
            "vmess-tcp": {"type": "vmess", "uuid": uid, "alterId": 0, "cipher": "auto", "network": "tcp"},
            "shadowsocks": {"type": "ss", "cipher": "aes-128-gcm", "password": "synthetic-fixture"},
            "trojan": {"type": "trojan", "password": "synthetic-fixture", "sni": "fixture.invalid"},
            "hysteria2": {"type": "hysteria2", "password": "synthetic-fixture", "sni": "fixture.invalid"},
            "tuic": {"type": "tuic", "uuid": uid, "password": "synthetic-fixture", "sni": "fixture.invalid"},
            "socks5": {"type": "socks5", "username": "fixture", "password": "synthetic-fixture"},
            "http": {"type": "http", "username": "fixture", "password": "synthetic-fixture"},
            "wireguard": {"type": "wireguard", "ip": "10.10.0.2/32",
                          "private-key": wg_key(), "public-key": wg_key(), "reserved": [1, 2, 3]},
            "openvpn-tcp": {"type": "openvpn", "proto": "tcp", "dev": "tun",
                            "ca": cert.read_text(), "cert": cert.read_text(), "key": key.read_text(),
                            "cipher": "AES-128-CBC", "auth": "SHA1"},
            "openvpn-udp": {"type": "openvpn", "proto": "udp", "dev": "tun",
                            "ca": cert.read_text(), "cert": cert.read_text(), "key": key.read_text(),
                            "cipher": "AES-128-CBC", "auth": "SHA1"},
        }
        outcomes = {}
        for name, node in nodes.items():
            value = {"name": "fixture", **base, **node}
            path = root / "config.json"
            fixture.config(path, {"allow-lan": False, "bind-address": "127.0.0.1",
                                  "mode": "rule", "log-level": "warning",
                                  "proxies": [value], "rules": ["MATCH,fixture"]})
            result = subprocess.run([str(fixture.MIHOMO), "-t", "-d", str(root), "-f", str(path)],
                                    env=fixture.ENV, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=10)
            # Do not print core configuration or keys, even for synthetic data.
            outcomes[name] = result.returncode == 0
            print(f"{name}: {'PASS_CONFIG' if outcomes[name] else 'FAIL_CONFIG'}", flush=True)
        print("summary", json.dumps(outcomes), flush=True)


if __name__ == "__main__":
    main()
