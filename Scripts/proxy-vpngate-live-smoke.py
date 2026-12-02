#!/usr/bin/env python3
"""Run the app's VPN Gate parser and probes through an isolated Mihomo."""
import argparse
import hashlib
import json
import os
import stat
import uuid
from pathlib import Path
import platform
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent


def private_json(path, limit):
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW), "rb") as fp:
        meta = os.fstat(fp.fileno())
        if not stat.S_ISREG(meta.st_mode) or meta.st_uid != os.getuid() or meta.st_mode & 0o077 or meta.st_size > limit:
            raise ValueError("Unsafe resident state file")
        data = fp.read(limit + 1)
    if len(data) > limit:
        raise ValueError("Resident state exceeds limit")
    return json.loads(data)


def resident_underlay(root, destination):
    # Read only the selected ordinary outbound. Never print or persist it
    # outside the private TemporaryDirectory used by this diagnostic.
    journal = private_json(root / "mihomo-resident.json", 2_000_000)
    if journal.get("auxiliary") or journal.get("stopping") or not journal.get("selectedID"):
        raise ValueError("Select an ordinary resident node before the diagnostic")
    identifier = str(uuid.UUID(journal["directoryID"])).upper()
    name = "harbor-" + hashlib.sha256(journal["selectedID"].encode()).hexdigest()
    provider = private_json(root / ("resident-" + identifier) / "harbor-nodes.json", 16_000_000)
    matches = [proxy for proxy in provider["proxies"] if proxy.get("name") == name]
    if len(matches) != 1 or matches[0].get("type") in ("openvpn", "wireguard", "masque") or "dialer-proxy" in matches[0]:
        raise ValueError("Selected outbound is not an ordinary native profile")
    payload = json.dumps({"proxies": [{**matches[0], "name": "isolated-native-fixture"}]}).encode()
    if len(payload) > 64_000:
        raise ValueError("Profile exceeds fixture limit")
    with os.fdopen(os.open(destination, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600), "wb") as fp:
        fp.write(payload)
    return destination


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("feed", type=Path, help="Saved VPN Gate official CSV")
    profile = parser.add_mutually_exclusive_group()
    profile.add_argument("--underlay-profile", type=Path, help="One native subscription profile")
    profile.add_argument("--wireguard-profile", type=Path, help="A dedicated WARP test identity")
    profile.add_argument("--resident-root", type=Path, help="Read the active ordinary outbound from a private resident directory for isolated testing")
    parser.add_argument("--path", default="both", choices=("direct", "native", "both"))
    parser.add_argument("--transport", default="both", choices=("tcp", "udp", "both"))
    parser.add_argument("--limit", type=int, default=3, metavar="N", help="Test candidates per route (0 tests the full list)")
    parser.add_argument("--download", action="store_true", help="Verify one isolated 4 MiB download per successful path")
    parser.add_argument("--latency-only", action="store_true", help="Match the app's bulk VPN Gate latency test")
    parser.add_argument("--skip-build", action="store_true", help="Use the existing debug build after a successful Swift build")
    args = parser.parse_args()
    if args.limit < 0:
        parser.error("Choose a nonnegative candidate count")
    underlay = args.underlay_profile or args.wireguard_profile
    if args.path == "native" and underlay is None and args.resident_root is None:
        parser.error("The native path requires an explicit test profile")
    if not args.feed.is_file() or args.feed.stat().st_size > 2_000_000:
        parser.error("Provide an official VPN Gate CSV of at most 2 MB")
    if underlay and (not underlay.is_file() or underlay.stat().st_size > 64_000):
        parser.error("Provide a single profile of at most 64 kB")

    machine = platform.machine()
    mihomo = ROOT / "Resources" / "Mihomo" / machine / "mihomo"
    if not mihomo.is_file():
        parser.error("This checkout does not contain Mihomo for the current Mac")
    swift = ["/usr/bin/xcrun", "swift"]
    if args.skip_build:
        build = ROOT / ".build" / f"{machine}-apple-macosx" / "debug"
        if not (build / "CodexHarbor").is_file() or not (build / "Modules" / "CodexHarbor.swiftmodule").exists():
            parser.error("A successful debug build is required with --skip-build")
    else:
        subprocess.run([*swift, "build", "--product", "CodexHarbor", "--jobs", "4"], cwd=ROOT, check=True)
        build = Path(subprocess.check_output([*swift, "build", "--show-bin-path"], cwd=ROOT, text=True).strip())
    cyaml = ROOT / ".build/checkouts/Yams/Sources/CYaml/include"

    with tempfile.TemporaryDirectory(prefix="harbor-vpngate-live-") as state:
        if args.resident_root:
            try:
                underlay = resident_underlay(args.resident_root, Path(state) / "native-fixture.json")
            except (OSError, ValueError, KeyError, TypeError):
                parser.error("Could not safely read the active resident native profile")
        driver = Path(state) / "live-probe"
        subprocess.run(["/usr/bin/xcrun", "swiftc", "-target", f"{machine}-apple-macosx14.0",
                        "-parse-as-library", "-swift-version", "6", "-package-name", "codexharbor",
                        "-I", str(build / "Modules"), "-Xcc", f"-fmodule-map-file={cyaml / 'module.modulemap'}",
                        "-Xcc", "-I", "-Xcc", str(cyaml), str(ROOT / "Scripts/VPNGateLiveProbe.swift"),
                        "-Xlinker", "-filelist", "-Xlinker", str(build / "CodexHarbor.product/Objects.LinkFileList"),
                        "-o", str(driver)], cwd=ROOT, check=True)
        result = subprocess.run([str(driver), state, str(mihomo), str(args.feed.resolve()),
                                 args.path, args.transport, str(args.limit),
                                 str(underlay.resolve()) if underlay else "",
                                 "wireguard" if args.wireguard_profile else "subscription",
                                 "download" if args.download else "skip-download",
                                 "latency-only" if args.latency_only else "include-download-sample"], cwd=ROOT)
        raise SystemExit(result.returncode)


if __name__ == "__main__":
    main()
