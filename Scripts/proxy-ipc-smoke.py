#!/usr/bin/env python3
"""Temporary signed launchd/XPC fixture. Never installs the production job."""
import csv
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import uuid

ROOT = Path(__file__).resolve().parent.parent
FIXTURE = ROOT / ".build" / "debug" / "HarborProxyIPCFixture"


def run(args, timeout=15, check=True):
    result = subprocess.run([str(a) for a in args], capture_output=True, text=True, timeout=timeout)
    if check and result.returncode:
        raise RuntimeError(f"{args[0]} failed ({result.returncode}): {result.stderr[-800:]}")
    return result


def main():
    if not FIXTURE.is_file():
        raise RuntimeError("Build HarborProxyIPCFixture in debug configuration first")
    identity = os.environ.get("CODEX_HARBOR_SIGN_IDENTITY")
    keychain_args = []
    keychain = os.environ.get("CODEX_HARBOR_SIGN_KEYCHAIN")
    if keychain:
        if not identity or not Path(keychain).is_file():
            raise RuntimeError("Explicit signing keychain requires a file and identity")
        keychain_args = ["--keychain", keychain]
    profile = Path(os.environ.get("CODEX_HARBOR_SIGNING_PROFILE",
        str(Path.home() / "Library/Application Support/CodexHarbor/CodeSigning/profile.json")))
    if not identity and profile.is_file():
        run(["/usr/bin/swift", "-suppress-warnings", ROOT / "Scripts/unlock-local-signing.swift", profile], timeout=60)
        # Only the non-secret identity and keychain path are consumed here.
        values = json.loads(profile.read_text())
        identity = values["identity"]
        keychain = values["keychainPath"]
        keychain_args = ["--keychain", keychain]
    identities = run(["/usr/bin/security", "find-identity", "-v", "-p", "codesigning",
                      *([keychain] if keychain else [])]).stdout
    matches = re.findall(r'^\s*\d+\) ([A-F0-9]{40}) "([^"]+)"', identities, re.M)
    if not identity:
        local = [item for item in matches if item[1] == "Codex Harbor Local Code Signing"]
        if len(local) == 1:
            identity = local[0][0]
        elif len(matches) == 1:
            identity = matches[0][0]
        else:
            raise RuntimeError("Select a single persistent signing identity; no ad-hoc fallback")
    if identity == "-":
        raise RuntimeError("Persistent signing identity required")
    domain = f"gui/{os.getuid()}"
    if run(["/bin/launchctl", "print", domain], check=False).returncode != 0:
        domain = f"user/{os.getuid()}"
    label = "com.codexharbor.proxy-ipc-test." + str(uuid.uuid4())
    service = domain + "/" + label

    with tempfile.TemporaryDirectory(prefix="harbor-ipc-test-") as directory:
        root = Path(directory).resolve()
        root.chmod(0o700)
        server, client, wrong, adhoc = [root / name for name in ["server", "client", "wrong", "adhoc"]]
        for path, signer, identifier in [
            (server, identity, "com.codexharbor.proxy-agent"),
            (client, identity, "com.codexharbor.app"),
            (wrong, identity, "com.codexharbor.proxy-ipc-test.wrong"),
            (adhoc, "-", "com.codexharbor.app"),
        ]:
            shutil.copy2(FIXTURE, path)
            run(["/usr/bin/codesign", "--force", "--sign", signer,
                 *(keychain_args if signer != "-" else []), "--identifier", identifier, path], timeout=30)
            run(["/usr/bin/codesign", "--verify", "--strict", path])
        resident = "--resident" in sys.argv[1:]
        if resident:
            shutil.copy2(ROOT / "Resources" / "Mihomo" / "arm64" / "mihomo", root / "mihomo")
        for port in range(28000, 28996, 4):
            try:
                with socket.socket() as a, socket.socket() as b, socket.socket() as c:
                    a.bind(("127.0.0.1", port))
                    b.bind(("127.0.0.1", port + 1))
                    c.bind(("127.0.0.1", port + 2))
                break
            except OSError:
                continue
        else:
            raise RuntimeError("No isolated port pair")
        marker = root / "proxy-agent-active"
        plist = root / "fixture.plist"
        plist.write_bytes(plistlib.dumps({
            "Label": label,
            "ProgramArguments": [str(server), "server", label, str(root)],
            "MachServices": {label: True},
            "KeepAlive": {"SuccessfulExit": False} if resident else {"PathState": {str(marker): True}},
            "RunAtLoad": resident, "ProcessType": "Background", "ThrottleInterval": 1,
            "StandardOutPath": str(root / "stdout.log"),
            "StandardErrorPath": str(root / "stderr.log"),
        }))

        def rpc(binary, command, expected=True):
            result = run([binary, "client", label, root, command, str(port)], timeout=12, check=False)
            if expected:
                if result.returncode:
                    raise RuntimeError(f"Authenticated RPC failed: {result.returncode} {result.stdout[-400:]} {result.stderr[-400:]}")
                return json.loads(result.stdout)
            # macOS can terminate a peer that fails an XPC signing requirement
            # with SIGTRAP instead of returning an ordinary RPC error.
            # The caller also checks that the service remained unchanged.
            assert result.returncode in (2, 3, -signal.SIGTRAP), f"Unexpected rejection result: {result.returncode}"
            assert not result.stdout.lstrip().startswith("{"), "Rejected peer received a successful snapshot"
            print("Rejected fixture client status=" + str(result.returncode), flush=True)
            return result.stdout.strip()

        def pid():
            info = run(["/bin/launchctl", "print", service], check=False)
            found = re.search(r"^\s*pid = (\d+)\s*$", info.stdout, re.M)
            return int(found.group(1)) if found else None

        def listening():
            for p in [port, port + 1]:
                try:
                    with socket.create_connection(("127.0.0.1", p), timeout=0.3):
                        pass
                except OSError:
                    return False
            return True

        def quit_and_reopen():
            previous_pid = pid()
            assert previous_pid is not None
            rpc(client, "quit")
            deadline = time.monotonic() + 4
            while pid() is not None and time.monotonic() < deadline:
                time.sleep(0.1)
            assert pid() is None and not listening(), "The helper did not exit after its client disconnected"
            registration = run(["/bin/launchctl", "print", service]).stdout
            assert "last exit code = 0" in registration, "The helper did not exit normally"
            snapshot = rpc(client, "inspect")
            assert pid() not in (None, previous_pid) and snapshot.get("mihomoResident") is None
            assert not snapshot["gateways"]
            print("PASS: idle helper exited normally; the same registration started it again on demand", flush=True)

        registered = False
        try:
            run(["/bin/launchctl", "bootstrap", domain, plist])
            registered = True
            if resident:
                snapshot = rpc(client, "resident-start")
                state = snapshot["mihomoResident"]
                assert state["ready"] and state["selectedID"] == "a" and state["httpPort"] == port
                assert marker.is_file() and listening()
                core_pid = state["pid"]
                assert snapshot["supportsMihomoApplicationPolicy"]
                # The fixture uses the old Background job. Mihomo must open sockets
                # with normal network scheduling even under that registration.
                with socket.create_connection(("127.0.0.1", port), timeout=1):
                    stats = run(["/usr/bin/nettop", "-n", "-m", "tcp", "-p", str(core_pid),
                                 "-L", "1", "-J", "state,tc_mgt"]).stdout
                    local_flows = [row[2] for row in csv.reader(stats.splitlines())
                                   if len(row) >= 3 and row[1] == "Established" and f":{port}<->" in row[0]]
                assert local_flows and all(not policy.startswith("BG") for policy in local_flows), local_flows
                print("PASS: Mihomo uses normal socket scheduling under a Background LaunchAgent", flush=True)
                signature_a = state["selectedEndpointSignature"]
                revision = state["catalogRevision"]
                assert len(signature_a) == 64 and revision
                assert state["routingPolicy"] == {"ruleMode": False, "forcedDomains": [], "localHostAddresses": {}}
                old_pid = pid()
                assert old_pid is not None
                assert rpc(client, "quit", expected=False) == "AGENT_STILL_IN_USE"
                assert pid() == old_pid and listening()
                rpc(wrong, "resident-stop", expected=False)
                rpc(adhoc, "resident-stop", expected=False)
                assert rpc(client, "inspect")["mihomoResident"]["pid"] == core_pid
                state = rpc(client, "resident-select-b")["mihomoResident"]
                assert state["selectedID"] == "b" and state["pid"] == core_pid
                # Fixture a and b use the same endpoint, so the signature
                # is equal while the distinct internal IDs are still preserved.
                signature_b = state["selectedEndpointSignature"]
                assert signature_b == signature_a and state["catalogRevision"] == revision
                state = rpc(client, "resident-update")["mihomoResident"]
                assert state["selectedID"] == "b" and state["pid"] == core_pid
                assert state["selectedEndpointSignature"] == signature_b
                assert state["catalogRevision"] != revision
                updated_revision = state["catalogRevision"]
                print("PASS: authenticated resident XPC, rejected peers, same-core select and Provider update", flush=True)
                # Only the temporary fixture job is signalled.
                run(["/bin/launchctl", "kill", "SIGKILL", service])
                deadline = time.monotonic() + 25
                while time.monotonic() < deadline:
                    if pid() and pid() != old_pid and listening():
                        break
                    time.sleep(0.25)
                else:
                    raise RuntimeError("Resident fixture launchd recovery timed out")
                state = rpc(client, "inspect")["mihomoResident"]
                assert state["ready"] and state["selectedID"] == "b" and state["httpPort"] == port
                recovered_pid = state["pid"]
                assert state["selectedEndpointSignature"] == signature_b
                assert state["catalogRevision"] == updated_revision
                print("PASS: launchd restarted Agent, restored selected node and fixed entry; core "
                      + ("adopted" if recovered_pid == core_pid else "restarted"), flush=True)
                state = rpc(client, "resident-select-c")["mihomoResident"]
                assert state["selectedID"] == "c" and state["pid"] == recovered_pid
                snapshot = rpc(client, "resident-stop")
                assert snapshot.get("mihomoResident") is None and not marker.exists()
                assert not listening() and not (root / "mihomo-resident.json").exists()
                print("PASS: explicit resident stop released listeners and recovery journal", flush=True)
                recovery = root / "system-recovery.json"
                recovery.touch(mode=0o600)
                assert rpc(client, "quit", expected=False) == "AGENT_STILL_IN_USE"
                assert pid() is not None
                recovery.unlink()
                quit_and_reopen()
                return
            snapshot = rpc(client, "open")
            assert snapshot["gateways"][0]["port"] == port and snapshot["gateways"][0]["ready"]
            assert marker.is_file() and listening()
            old_pid = pid()
            assert old_pid is not None
            print("PASS: signed mutual XPC, journal and fixed listener creation", flush=True)
            rpc(wrong, "stop", expected=False)
            assert rpc(client, "inspect")["gateways"][0]["ready"] and listening() and marker.is_file()
            rpc(adhoc, "stop", expected=False)
            assert rpc(client, "inspect")["gateways"][0]["ready"] and listening() and marker.is_file()
            print("PASS: wrong signing identifier and ad-hoc client cannot stop fixture", flush=True)
            # Exact temporary job label only, never the production job.
            run(["/bin/launchctl", "kill", "SIGKILL", service])
            deadline = time.monotonic() + 25
            while time.monotonic() < deadline:
                new_pid = pid()
                if new_pid and new_pid != old_pid and listening():
                    break
                time.sleep(0.25)
            else:
                raise RuntimeError("Fixture launchd restart timed out")
            snapshot = rpc(client, "inspect")
            assert snapshot["gateways"][0]["ready"]
            assert not snapshot["gateways"][0]["healthy"]
            assert snapshot["gateways"][0].get("routingBackendID") is None
            print("PASS: launchd restarted killed fixture, signed XPC reconnected, fixed ports restored fail-closed", flush=True)

            def refresh():
                result = run([client, "refresh", label, root, domain], timeout=12, check=False)
                if result.returncode:
                    info = run(["/bin/launchctl", "print", service], check=False).stdout
                    paths = [line.strip() for line in info.splitlines()
                             if line.strip().startswith(("path = ", "program = "))]
                    raise RuntimeError(f"Helper refresh failed: {result.stdout.strip()} {paths}")
                return result.stdout.strip()

            running = pid()
            assert running is not None and refresh() == "current"
            replacement = root / "replacement"
            previous = root / "previous"
            shutil.copy2(FIXTURE, replacement)
            run(["/usr/bin/codesign", "--force", "--sign", identity, *keychain_args,
                 "--identifier", "com.codexharbor.proxy-agent", "--options", "restrict", replacement], timeout=30)
            os.link(server, previous)
            os.replace(replacement, server)
            assert refresh() == "deferred"
            assert pid() == running and listening(), "Upgrade disturbed the live service"
            os.replace(server, replacement)
            os.replace(previous, server)
            snapshot = rpc(client, "stop")
            assert not snapshot["gateways"] and not marker.exists()
            print("PASS: explicit stop removed listener ownership and keepalive marker", flush=True)
            os.replace(replacement, server)
            assert refresh() == "reloaded"
            assert not rpc(client, "inspect")["gateways"] and not listening()
            assert pid() is not None and pid() != running
            assert refresh() == "current"
            print("PASS: replaced on-disk helper deferred while active and reloaded once idle before XPC", flush=True)
            quit_and_reopen()
        finally:
            if registered:
                run(["/bin/launchctl", "bootout", service], check=False)
            info = run(["/bin/launchctl", "print", service], check=False)
            if info.returncode == 0:
                raise RuntimeError("Temporary job still registered: " + service)
            if resident:
                # Emergency cleanup only for the unique fixture executable
                # and its own private runtime directory, never production.
                def fixture_children():
                    processes = run(["/bin/ps", "-axww", "-o", "uid=", "-o", "pid=", "-o", "command="]).stdout
                    prefix = str(root / "mihomo") + " -d " + str(root / "resident-")
                    result = []
                    for line in processes.splitlines():
                        fields = line.split(maxsplit=2)
                        if len(fields) == 3 and fields[0] == str(os.getuid()) and fields[2].startswith(prefix):
                            result.append(int(fields[1]))
                    return result
                for _ in range(20):
                    children = fixture_children()
                    if not children:
                        break
                    time.sleep(0.1)
                else:
                    for child in fixture_children():
                        try:
                            os.kill(child, signal.SIGTERM)
                        except ProcessLookupError:
                            pass
                    for _ in range(20):
                        if not fixture_children():
                            break
                        time.sleep(0.1)
                    else:
                        raise RuntimeError("Temporary resident child still exists")
            print("PASS: temporary LaunchAgent unloaded; production job untouched", flush=True)


if __name__ == "__main__":
    main()
