#!/usr/bin/env python3
"""Run the app's VPN Gate parser and probes through an isolated Mihomo."""
import argparse
from pathlib import Path
import platform
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("feed", type=Path, help="Saved VPN Gate official CSV")
    profile = parser.add_mutually_exclusive_group()
    profile.add_argument("--underlay-profile", type=Path, help="One native subscription profile")
    profile.add_argument("--wireguard-profile", type=Path, help="A dedicated WARP test identity")
    parser.add_argument("--path", default="both", choices=("direct", "native", "both"))
    parser.add_argument("--transport", default="both", choices=("tcp", "udp", "both"))
    parser.add_argument("--limit", type=int, default=3, metavar="N", help="Test candidates per route (0 tests the full list)")
    parser.add_argument("--download", action="store_true", help="Verify one isolated 4 MiB download per successful path")
    args = parser.parse_args()
    if args.limit < 0:
        parser.error("Choose a nonnegative candidate count")
    underlay = args.underlay_profile or args.wireguard_profile
    if args.path == "native" and underlay is None:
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
    subprocess.run([*swift, "build", "--product", "CodexHarbor", "--jobs", "2"], cwd=ROOT, check=True)
    build = Path(subprocess.check_output([*swift, "build", "--show-bin-path"], cwd=ROOT, text=True).strip())
    cyaml = ROOT / ".build/checkouts/Yams/Sources/CYaml/include"

    with tempfile.TemporaryDirectory(prefix="harbor-vpngate-live-") as state:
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
                                 "download" if args.download else "skip-download"], cwd=ROOT)
        raise SystemExit(result.returncode)


if __name__ == "__main__":
    main()
