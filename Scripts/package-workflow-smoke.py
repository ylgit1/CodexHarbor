#!/usr/bin/env python3
"""Exercise local deployment and publishing without using the installed app or remotes."""

import hashlib
import importlib.util
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch


sys.dont_write_bytecode = True


def load_script(name):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).with_name(name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


installer = load_script("install-app")
publisher = load_script("publish-gitee-release")


class SigningWorkflowTests(unittest.TestCase):
    def stage(self, timeout, *argv):
        return subprocess.run(
            [sys.executable, str(Path(__file__).with_name("signing-command.py")),
             str(timeout), "fixture signing stage", *argv],
            capture_output=True, text=True, timeout=8,
        )

    def test_signing_command_success_and_failure(self):
        success = self.stage(3, sys.executable, "-c", "print('fixture-ok')")
        self.assertEqual(success.returncode, 0)
        self.assertIn("fixture-ok", success.stdout)
        failure = self.stage(3, sys.executable, "-c", "raise SystemExit(7)")
        self.assertEqual(failure.returncode, 6)
        self.assertIn("退出码 7", failure.stderr)
        self.assertIn("不会自动换签", failure.stderr)

    def test_signing_command_times_out(self):
        result = self.stage(1, sys.executable, "-c", "import time; time.sleep(30)")
        self.assertEqual(result.returncode, 124)
        self.assertIn("超时或取消", result.stderr)

    def test_signing_command_rejects_invalid_timeout(self):
        result = self.stage(0, sys.executable, "-c", "raise SystemExit(0)")
        self.assertEqual(result.returncode, 2)

    def test_unlock_is_after_build_and_resource_preparation(self):
        script = Path(__file__).with_name("build-app.sh").read_text()
        late_unlock = script.index("prepare_signing || exit 6")
        self.assertLess(script.index("swift build --disable-sandbox"), late_unlock)
        self.assertLess(script.index('echo "==> 已内置 Mihomo'), late_unlock)
        self.assertLess(script.index('echo "==> 已核对签名应用，复用'), late_unlock)
        self.assertLess(late_unlock, script.index('sign_component "私钥签名预检"'))
        self.assertLess(script.index('sign_component "私钥签名预检"'), script.index('sign_component "签名 Mihomo"'))
        self.assertLess(script.index('signing_command "完整应用验签"'), script.index('mv "$staging_app_path" "$app_path"'))


class PackagingWorkflowTests(unittest.TestCase):
    def application(self, path, revision):
        binary = path / "Contents/MacOS/CodexHarbor"
        binary.parent.mkdir(parents=True)
        binary.write_text(revision, encoding="utf-8")
        binary.chmod(0o755)
        with (path / "Contents/Info.plist").open("wb") as handle:
            plistlib.dump({
                "CFBundleIdentifier": installer.BUNDLE_ID, "CFBundleExecutable": binary.name,
                "CFBundleShortVersionString": "0.1.43", "CFBundleVersion": revision,
            }, handle)
        return path

    def test_install_rotates_one_backup_and_reuses_an_identical_install(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            installed = self.application(root / "Applications/Codex Harbor.app", "127")
            source = self.application(root / "Candidate.app", "129")
            later = self.application(root / "Later.app", "130")
            historical = self.application(installed.parent / ".Codex Harbor-v0.1.38.rollback.app", "108")
            original = installer.disk_identity(installed)
            with patch.object(installer, "verify"), patch.object(
                installer, "signing_info", side_effect=lambda app, *_: ("test signer", installer.bundle_metadata(app)[1])
            ):
                backup = installer.install(source, installed)
                self.assertEqual(installer.disk_identity(backup), original)
                self.assertEqual(installer.bundle_metadata(installed)[1], "129")
                self.assertIsNone(installer.install(source, installed))
                self.assertFalse(historical.exists())
                self.assertEqual(installer.install(later, installed), backup)
                self.assertEqual(installer.bundle_metadata(backup)[1], "129")
            self.assertEqual(list(installer.owned_backups(installed.parent)), [backup])

    def test_install_rolls_back_if_the_final_entry_fails_validation(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            installed = self.application(root / "Applications/Codex Harbor.app", "127")
            source = self.application(root / "Candidate.app", "129")
            original = installer.disk_identity(installed)
            read_metadata = installer.bundle_metadata

            def metadata(app):
                value = read_metadata(app)
                if app == installed and value[1] == "129":
                    raise installer.InstallError("fixture post-install error")
                return value

            with patch.object(installer, "verify"), patch.object(
                installer, "signing_info", side_effect=lambda app, *_: ("test signer", read_metadata(app)[1])
            ), patch.object(installer, "bundle_metadata", side_effect=metadata):
                with self.assertRaisesRegex(installer.InstallError, "fixture post-install error"):
                    installer.install(source, installed)
            self.assertEqual(installer.disk_identity(installed), original)
            self.assertEqual(installer.bundle_metadata(installed)[1], "127")

    def test_local_package_is_the_only_input_for_both_uploads(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            tag = "v0.1.43"
            name = f"Codex-Harbor-{tag}-local-arm64.dmg"
            image = root / "dist" / tag / name
            image.parent.mkdir(parents=True)
            image.write_bytes(b"local installer fixture")
            digest = hashlib.sha256(image.read_bytes()).hexdigest()
            seen = []
            started = threading.Barrier(2)

            def ship(tag, tag_oid, commit, assets, *unused):
                started.wait(timeout=4)
                seen.append((assets[0][0].read_bytes(), assets[0][1]))

            def run(*args, **unused):
                if args[:2] == ("gh", "api") and args[-1] == ".permissions.push":
                    return "true"
                if args[0] == "/bin/zsh" and args[1].endswith("verify-dmg.sh"):
                    return "verified local image"
                self.fail(f"unexpected command: {args}")

            with patch.dict(os.environ, {"GITHUB_ACTIONS": "false"}), \
                    patch.object(publisher, "ROOT", root), patch.object(publisher, "command", side_effect=run), \
                    patch.object(publisher, "get_local_source", return_value=("1" * 40, "2" * 40)), \
                    patch.object(publisher, "read_token", return_value="fixture token"), \
                    patch.object(publisher, "publish_github", side_effect=ship), \
                    patch.object(publisher, "publish_gitee", side_effect=ship), \
                    patch.object(sys, "argv", ["publish", "--both", "--tag", tag]):
                publisher.main()
                image.unlink()
                with self.assertRaisesRegex(publisher.PublishError, "未找到.*本机 DMG"):
                    publisher.main()
            self.assertEqual(seen, [(b"local installer fixture", digest)] * 2)


if __name__ == "__main__":
    unittest.main()
