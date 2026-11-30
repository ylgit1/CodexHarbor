#!/usr/bin/env python3
"""Run deployment preflight against a temporary HOME, never the real network."""
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent

def main():
    with tempfile.TemporaryDirectory(prefix="harbor-deploy-guard-") as directory:
        root = Path(directory) / "Library/Application Support/CodexHarbor/NetworkProxy"
        root.mkdir(parents=True)
        env = {**os.environ, "HOME": directory}

        def check(expected):
            result = subprocess.run(
                ["/bin/zsh", "-c", "source Scripts/proxy-deployment-guard.sh; proxy_runtime_quiescent"],
                cwd=ROOT, env=env, capture_output=True, timeout=5,
            )
            assert (result.returncode == 0) == expected, result.stderr.decode(errors="replace")

        check(True)
        for name in ["mihomo-resident.json", "active-process.json", "proxy-agent-active",
                     "legacy-migration.json", "system-recovery.json"]:
            path = root / name
            path.touch()
            check(False)
            path.unlink()
            path.symlink_to(root / "missing")
            check(False)
            path.unlink()

        journal = root / "proxy-agent-journal.json"
        journal.write_text('{"version":1,"ports":[],"routes":{},"engines":{}}')
        check(True)
        for contents in [
            '{"version":1,"ports":[7890],"routes":{},"engines":{}}',
            '{"version":1,"ports":[],"routes":{},"engines":{},"pendingLaunches":["fixture"]}',
            '{"version":1,"ports":[],"routes":{},"engines":{},"pendingRestarts":["fixture"]}',
            '{"version":1,"ports":[],"routes":{},"engines":{},"suspendedPorts":[7890]}',
            '{"version":2,"ports":[],"routes":{},"engines":{}}',
            '{"version":1,"ports":[],"routes":{}}',
            'corrupt',
        ]:
            journal.write_text(contents)
            check(False)
        journal.unlink()
        check(True)
        print("PASS: deployment guard rejects all active/recovery records and validates quiescent JSON")

if __name__ == "__main__":
    main()
