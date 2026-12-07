#!/usr/bin/env python3
"""Replace a signed Harbor app in one operation. The running app owns its shutdown."""

import argparse
from contextlib import contextmanager
import ctypes
from datetime import datetime
import fcntl
import os
from pathlib import Path
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parent.parent
INSTALLED_APP = Path("/Applications/Codex Harbor.app")
BUNDLE_ID = "com.codexharbor.app"
BACKUP_NAME = ".Codex Harbor.previous.app"
LEGACY_BACKUP_APP = re.compile(
    r"\.Codex Harbor(?:\.previous-v[\d.]+-[0-9a-f]+|-v[\d.]+\.rollback(?:-\d+)?)\.app"
)
LEGACY_BACKUP_DIRECTORY = re.compile(
    r"\.codex-harbor-(?:backup-\d{8}-\d{6}-|[\d.]+-\d+-|upgrade\.)[A-Za-z0-9_]+"
    r"|\.Codex-Harbor-before-(?:proxy-3\.0|vpngate)\.[A-Za-z0-9_]+"
)
AT_FDCWD = -2
RENAME_SWAP = 0x00000002
RENAME_EXCL = 0x00000004


class InstallError(RuntimeError):
    pass


def read_info(app):
    if app.is_symlink() or not app.is_dir():
        raise InstallError(f"无效的应用目录：{app}")
    with (app / "Contents/Info.plist").open("rb") as handle:
        info = plistlib.load(handle)
    if not isinstance(info, dict):
        raise InstallError(f"无效的应用元数据：{app}")
    return info


def bundle_metadata(app):
    info = read_info(app)
    version = info.get("CFBundleShortVersionString")
    build = info.get("CFBundleVersion")
    executable = app / "Contents/MacOS/CodexHarbor"
    if (info.get("CFBundleIdentifier") != BUNDLE_ID or not version or not build
            or info.get("CFBundleExecutable") != executable.name or not os.access(executable, os.X_OK)):
        raise InstallError(f"无法确认 Codex Harbor 应用和版本：{app}")
    return version, build


def check_destination(installed):
    if not installed.parent.is_dir() or not os.access(installed.parent, os.W_OK | os.X_OK):
        raise InstallError(f"无法写入应用程序目录：{installed.parent}")
    if os.path.lexists(installed):
        bundle_metadata(installed)
    return disk_identity(installed)


def disk_identity(path):
    try:
        info = path.lstat()
    except FileNotFoundError:
        return None
    return info.st_dev, info.st_ino


def signing_info(app, require_certificate=True):
    result = subprocess.run(
        ["/usr/bin/codesign", "--display", "--verbose=4", "--requirements", "-", app],
        check=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
    )

    def field(prefix):
        return next((line[len(prefix):] for line in result.stdout.splitlines() if line.startswith(prefix)), "")

    certificate = field("Authority=")
    requirement = field("designated => ") if certificate else ""
    code_hash = field("CDHash=")
    if (field("Identifier=") != BUNDLE_ID or not code_hash
            or ((require_certificate or certificate) and not requirement)):
        raise InstallError(f"代理助手需要使用固定签名：{app}")
    return requirement, code_hash


def verify(app):
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app], check=True)


def rename(first, second, flags):
    operation = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True).renameatx_np
    operation.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
    operation.restype = ctypes.c_int
    if operation(AT_FDCWD, os.fsencode(first), AT_FDCWD, os.fsencode(second), flags) != 0:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), str(second))


@contextmanager
def locked_destination(installed):
    check_destination(installed)
    descriptor = os.open(installed.parent / ".codex-harbor-install.lock",
                         os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    with os.fdopen(descriptor, "rb") as lock:
        info = os.fstat(lock.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_nlink != 1:
            raise InstallError("应用安装锁的归属无效")
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise InstallError("已有一个 Codex Harbor 安装正在运行") from error
        yield


def install(source, installed):
    version, build = bundle_metadata(source)
    with locked_destination(installed):
        return replace(source, installed, version, build)


def owned_backups(parent):
    """Find the fixed rollback slot and directories used by earlier installers."""
    for entry in parent.iterdir():
        if entry.name == BACKUP_NAME or LEGACY_BACKUP_APP.fullmatch(entry.name):
            app = entry
        elif LEGACY_BACKUP_DIRECTORY.fullmatch(entry.name) and not entry.is_symlink():
            app = entry / "Codex Harbor.app"
        else:
            continue
        try:
            if app.lstat().st_uid == os.getuid() and read_info(app).get("CFBundleIdentifier") == BUNDLE_ID:
                yield app
                continue
        except (InstallError, OSError, ValueError):
            pass
        if entry.name == BACKUP_NAME:
            raise InstallError(f"回滚目录归属无法确认：{entry}")


def ensure_inactive(bundles):
    paths = tuple(os.fsencode(bundle.resolve()) + b"/" for bundle in bundles)
    if not paths:
        return
    libproc = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
    libproc.proc_listpids.argtypes = [ctypes.c_uint, ctypes.c_uint, ctypes.c_void_p, ctypes.c_int]
    libproc.proc_pidpath.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint]
    proc_all_pids = 1
    size = libproc.proc_listpids(proc_all_pids, 0, None, 0)
    if size <= 0:
        raise InstallError("无法核对旧 App 的运行状态。")
    pids = (ctypes.c_int * (size // ctypes.sizeof(ctypes.c_int) + 1024))()
    count = libproc.proc_listpids(proc_all_pids, 0, pids, ctypes.sizeof(pids))
    if count <= 0 or count >= ctypes.sizeof(pids):
        raise InstallError("无法核对旧 App 的运行状态。")
    executable = ctypes.create_string_buffer(4096)
    for pid in pids[:count // ctypes.sizeof(ctypes.c_int)]:
        if pid > 0 and libproc.proc_pidpath(pid, executable, len(executable)) > 0:
            if executable.value.startswith(paths):
                raise InstallError("更早的 Harbor 安装备份仍在运行，退出该进程后再更新或清理。")


def newest_usable(backups):
    def updated(app):
        return max(app.stat().st_ctime, app.parent.stat().st_ctime if app.name != BACKUP_NAME
                   and LEGACY_BACKUP_DIRECTORY.fullmatch(app.parent.name) else 0)

    for app in sorted(backups, key=updated, reverse=True):
        try:
            bundle_metadata(app)
            verify(app)
            return app
        except (InstallError, OSError, ValueError, subprocess.CalledProcessError):
            continue
    if backups:
        raise InstallError("现存的安装备份未通过验证。")
    return None


def retain_backup(installed, keep, backups):
    """Put the previous verified bundle in the single slot, then discard old copies."""
    slot = installed.with_name(BACKUP_NAME)
    discard = [app for app in backups if app != keep]
    ensure_inactive(discard)
    if keep and keep != slot:
        if slot in discard:
            rename(keep, slot, RENAME_SWAP)
            discard.remove(slot)
            discard.append(keep)
        else:
            rename(keep, slot, RENAME_EXCL)
    ensure_inactive(discard)
    for app in discard:
        if app.lstat().st_uid != os.getuid() or read_info(app).get("CFBundleIdentifier") != BUNDLE_ID:
            raise InstallError(f"清理时安装备份的归属已变化：{app}")
        shutil.rmtree(app)
        if app.parent != installed.parent and not any(app.parent.iterdir()):
            app.parent.rmdir()
    if keep and keep.parent != installed.parent and keep.parent.exists() and not any(keep.parent.iterdir()):
        keep.parent.rmdir()
    return (slot if keep else None), len(discard)


def prune_backups(installed):
    with locked_destination(installed):
        backups = list(owned_backups(installed.parent))
        slot, removed = retain_backup(installed, newest_usable(backups), backups)
        print(f"已清理 {removed} 份历史安装备份")
        if slot:
            version, build = bundle_metadata(slot)
            print(f"保留 Codex Harbor v{version}（{build}）：{slot}")


def replace(source, installed, version, build):
    previous = check_destination(installed)
    backups = list(owned_backups(installed.parent))
    original_requirement, original_hash = signing_info(installed, False) if previous else ("", "")
    candidate_requirement, candidate_hash = signing_info(source)
    if original_requirement and original_requirement != candidate_requirement:
        raise InstallError("安装包与已安装应用的签名不同，请使用原签名构建")
    if previous and original_hash == candidate_hash:
        try:
            verify(installed)
        except subprocess.CalledProcessError:
            pass  # The verified candidate can repair a damaged copy of the same build.
        else:
            print(f"Codex Harbor v{version}（{build}）已经安装。")
            if len(backups) > 1:
                retain_backup(installed, newest_usable(backups), backups)
            return None

    # Older rollback copies must be idle before we can retire them. The
    # currently installed app is the one that can keep running during swap.
    ensure_inactive(backups)
    keep = None
    if previous:
        try:
            verify(installed)
        except subprocess.CalledProcessError:
            ensure_inactive([installed])
        else:
            keep = installed
    if keep is None:
        keep = newest_usable(backups)

    stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
    staging = Path(tempfile.mkdtemp(prefix=f".codex-harbor-backup-{stamp}-", dir=installed.parent))
    candidate = staging / installed.name
    candidate_identity = None
    try:
        subprocess.run(["/usr/bin/ditto", source, candidate], check=True)
        verify(candidate)
        if bundle_metadata(candidate) != (version, build) or signing_info(candidate) != (
                candidate_requirement, candidate_hash):
            raise InstallError("安装副本的版本或签名已变化")
        candidate_identity = disk_identity(candidate)
        if check_destination(installed) != previous or (previous and signing_info(installed, False) != (
                original_requirement, original_hash)):
            raise InstallError("编译或复制期间已安装的应用发生变化，请重新部署")

        rename(candidate, installed, RENAME_SWAP if previous else RENAME_EXCL)
        try:
            if (disk_identity(installed) != candidate_identity
                    or disk_identity(candidate) != previous
                    or bundle_metadata(installed) != (version, build)):
                raise InstallError("替换后未找到已验签的应用副本")
        except (InstallError, OSError, ValueError):
            if disk_identity(installed) == candidate_identity:
                if previous:
                    rename(candidate, installed, RENAME_SWAP)
                else:
                    rename(installed, candidate, RENAME_EXCL)
            raise
        if keep == installed:
            keep = candidate
        elif previous:
            backups.append(candidate)
        try:
            slot, removed = retain_backup(installed, keep, backups)
        except (InstallError, OSError) as error:
            raise InstallError(f"新版已替换，安装备份暂未整理：{error}") from error
        print(f"已安装 Codex Harbor v{version}（{build}）：{installed}")
        if slot:
            print(f"上一版应用：{slot}")
        if removed:
            print(f"已清理 {removed} 份历史安装备份")
        print("退出当前应用后，从「应用程序」手动打开新版。")
        return slot
    finally:
        # After the atomic swap, this directory contains the old app.
        # Preserve it even if the installer is interrupted just after rename.
        if staging.exists() and (not candidate_identity or disk_identity(candidate) in (None, candidate_identity)):
            shutil.rmtree(staging)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", nargs="?", type=Path, default=ROOT / "dist/Codex Harbor.app")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--preflight", action="store_true", help="只检查应用程序目录")
    mode.add_argument("--prune-backups", action="store_true", help="核对并仅保留最近可用的安装备份")
    args = parser.parse_args()
    try:
        if args.preflight:
            check_destination(INSTALLED_APP)
        elif args.prune_backups:
            prune_backups(INSTALLED_APP)
        else:
            install(args.app.expanduser().absolute(), INSTALLED_APP)
    except (InstallError, OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))


if __name__ == "__main__":
    main()
