#!/usr/bin/env python3
"""Publish a verified Codex Harbor installer to Gitee from this Mac."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

GITEE_API = "https://gitee.com/api/v5"
REPOSITORY = "yangxiaoyong01/CodexHarbor"
GITHUB_REPOSITORY = "ylgit1/CodexHarbor"
GITEE_REMOTE = f"https://gitee.com/{REPOSITORY}.git"
GITHUB_REMOTE = f"https://github.com/{GITHUB_REPOSITORY}.git"
TOKEN_SERVICE = "com.codexharbor.gitee-release"
GITEE_ACCOUNT = REPOSITORY.split("/", 1)[0]
ROOT = Path(__file__).resolve().parent.parent
TAG_PATTERN = r"v\d+\.\d+\.\d+(?:-preview)?"


class PublishError(RuntimeError):
    pass


def command(*args, env=None, timeout=90):
    return subprocess.check_output(args, cwd=ROOT, env=env, text=True, timeout=timeout).strip()


def read_token():
    if token := os.environ.get("GITEE_TOKEN", "").strip():
        return token
    if sys.platform == "darwin":
        result = subprocess.run(
            ["/usr/bin/security", "find-generic-password", "-s", TOKEN_SERVICE,
             "-a", GITEE_ACCOUNT, "-w"],
            capture_output=True, text=True, timeout=75,
        )
        if result.returncode == 0:
            return result.stdout.strip()
    return ""


def require_token():
    token = read_token()
    if not token:
        raise PublishError(
            "请在 Gitee 创建具有 projects 权限的私人令牌，然后运行 "
            "python3 Scripts/publish-gitee-release.py --configure 在本机保存。\n"
            "https://gitee.com/profile/personal_access_tokens"
        )
    return token


def configure_token():
    if sys.platform != "darwin":
        raise PublishError("请通过 GITEE_TOKEN 提供 Gitee 发布令牌。")
    prompt = (
        'text returned of (display dialog '
        '"请输入你为 Codex Harbor 创建的 Gitee 私人令牌。" '
        'default answer "" with hidden answer buttons {"取消", "保存"} '
        'default button "保存" cancel button "取消" with title "Gitee 发布授权")'
    )
    result = subprocess.run(
        ["/usr/bin/osascript", "-e", prompt], capture_output=True, text=True,
        timeout=300,
    )
    if result.returncode != 0:
        raise PublishError("Gitee 发布授权已取消。")
    token = result.stdout.strip()
    if not re.fullmatch(r"[A-Za-z0-9_.~-]+", token):
        raise PublishError("请输入有效的 Gitee 私人令牌。")
    request = urllib.request.Request(f"{GITEE_API}/user", headers={"Authorization": f"Bearer {token}"})
    try:
        with urllib.request.urlopen(request, timeout=25) as reply:
            login = json.load(reply).get("login")
    except (urllib.error.URLError, TimeoutError, ValueError) as error:
        raise PublishError("Gitee 令牌验证失败，请核对令牌和网络连接。") from error
    if login != GITEE_ACCOUNT:
        raise PublishError(f"请使用 {GITEE_ACCOUNT} 账号的发布令牌。")

    # Use a dedicated item and stdin so the token stays out of process arguments.
    result = subprocess.run(
        ["/usr/bin/security", "-i"],
        input=(f"add-generic-password -U -s {TOKEN_SERVICE} -a {GITEE_ACCOUNT} "
               f'-l "Codex Harbor Gitee Release" -T /usr/bin/security -w {token}\n'),
        text=True, capture_output=True, timeout=75,
    )
    saved = subprocess.run(
        ["/usr/bin/security", "find-generic-password", "-s", TOKEN_SERVICE,
         "-a", GITEE_ACCOUNT, "-w"], capture_output=True, text=True, timeout=75,
    )
    if result.returncode or saved.returncode or saved.stdout.strip() != token:
        raise PublishError("本机未能保存 Gitee 发布令牌。")
    print("Gitee 发布令牌已保存，后续发布会自动读取。")


def api(path: str, *, token: str, method: str = "GET",
        data: bytes | None = None, content_type: str | None = None):
    headers = {
        "Authorization": f"Bearer {token}",
        "User-Agent": "CodexHarbor-DualReleasePublisher",
        "Accept": "application/json",
    }
    if content_type:
        headers["Content-Type"] = content_type
    request = urllib.request.Request(
        f"{GITEE_API}/repos/{REPOSITORY}/{path}",
        data=data, method=method, headers=headers,
    )
    try:
        with urllib.request.urlopen(request, timeout=210) as response:
            return json.load(response)
    except urllib.error.HTTPError as error:
        if error.code == 404:
            return None
        if error.code in (401, 403):
            raise PublishError(
                f"Gitee 发布授权失败（HTTP {error.code}）。"
                "请核对令牌的 projects 权限，必要时用 --configure 重新保存。"
            ) from error
        # Do not print the response or request: they may contain a token.
        raise PublishError(f"Gitee API {method} {path}: HTTP {error.code}") from error
    except urllib.error.URLError as error:
        raise PublishError(
            f"Gitee API {method} {path}: network error ({type(error.reason).__name__})"
        ) from error


def get_release(tag: str, token: str):
    return api(f"releases/tags/{urllib.parse.quote(tag)}", token=token)


def list_attachments(release_id: int, token: str):
    data = api(f"releases/{release_id}/attach_files?per_page=100", token=token)
    if not isinstance(data, list):
        raise PublishError("Gitee API returned an unexpected attachment list.")
    return data


def create_release(tag: str, sha: str, token: str, notes: str, title=None):
    # Gitee OpenAPI v5 declares the release fields as formData.
    fields = {
        "access_token": token,
        "tag_name": tag,
        "name": title or f"Codex Harbor {tag}",
        "body": notes,
        "target_commitish": sha,
        "prerelease": "true" if tag.endswith("-preview") else "false",
    }
    response = api(
        "releases", token=token, method="POST",
        data=urllib.parse.urlencode(fields).encode("utf-8"),
        content_type="application/x-www-form-urlencoded",
    )
    if not isinstance(response, dict) or not response.get("id"):
        raise PublishError("Gitee did not confirm release creation.")
    return response


def upload_attachment(release_id: int, asset: Path, token: str, attempt: int = 0):
    # Stream the multipart file directly instead of buffering the installer.
    #
    # Pass the secret in curl's stdin config, never in argv, a URL or logs.
    def config_quote(value: str) -> str:
        return '"' + value.replace('\\', '\\\\').replace('"', '\\"') + '"'

    endpoint = f"{GITEE_API}/repos/{REPOSITORY}/releases/{release_id}/attach_files"
    config = (
        f"url = {config_quote(endpoint)}\n"
        f"header = {config_quote('Authorization: Bearer ' + token)}\n"
        f"form = {config_quote('file=@' + str(asset.resolve()))}\n"
    )
    # On some routes the HTTP/1.1 Expect: 100-continue handshake can finish
    # without the upstream accepting the body. Try HTTP/1.1 first.
    protocol = "--http1.1" if attempt == 0 else "--http2"
    upload_timeout = 2400
    try:
        result = subprocess.run(
            [
                "curl", "-q", "--config", "-", protocol,
                "--header", "Expect:",
                "--silent", "--show-error", "--fail",
                "--connect-timeout", "40", "--max-time", str(upload_timeout),
                "--speed-limit", "10240", "--speed-time", "90",
                "--output", "/dev/null",
                "--write-out",
                "HTTP=%{http_code} uploaded=%{size_upload} speed=%{speed_upload} total=%{time_total}",
            ],
            input=config, text=True, capture_output=True, timeout=upload_timeout + 20,
            check=False,
        )
    except subprocess.TimeoutExpired as error:
        raise PublishError("Gitee multipart upload exceeded its process timeout.") from error
    if result.returncode:
        details = result.stdout.strip() or "no HTTP response"
        raise PublishError(
            f"Gitee multipart upload failed ({protocol}, curl exit={result.returncode}, "
            f"{details})."
        )
    print(f"Gitee multipart response ({protocol}): {result.stdout.strip()}", flush=True)


def file_sha256(asset):
    if not asset.is_file():
        raise PublishError(f"Missing installer: {asset}")
    h = hashlib.sha256()
    with asset.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def verify_local(asset: Path, expected_sha256: str):
    if file_sha256(asset) != expected_sha256:
        raise PublishError(f"附件 {asset.name} 的 SHA-256 与预期值不符。")
    return asset.stat().st_size


def attachment_url(release_id, tag, asset, size, token):
    matching = [entry for entry in list_attachments(release_id, token)
                if entry.get("name") == asset.name]
    if not matching:
        return None
    if len(matching) != 1 or int(matching[0].get("size", -1)) != size:
        raise PublishError(f"Gitee has a conflicting attachment for {asset.name}.")
    url = f"https://gitee.com/{REPOSITORY}/releases/download/{tag}/{urllib.parse.quote(asset.name)}"
    if matching[0].get("browser_download_url") != url:
        raise PublishError("Gitee did not return the expected download URL.")
    return url


def publish_attachment(release_id, tag, asset, checksum, token):
    size = verify_local(asset, checksum)
    for attempt in range(2):
        if url := attachment_url(release_id, tag, asset, size, token):
            return url
        print(f"从本机上传 {asset.name}（{size:,} 字节）到 Gitee，尝试 {attempt + 1}/2", flush=True)
        try:
            upload_attachment(release_id, asset, token, attempt=attempt)
        except PublishError as error:
            print(f"{error} 正在核对是否已收到附件。", file=sys.stderr, flush=True)
            time.sleep(5)
        if url := attachment_url(release_id, tag, asset, size, token):
            return url
    raise PublishError(f"Gitee 未确认附件 {asset.name}。可以从本机重试。")


def publish_attachments(tag, commit, assets, notes, token, title=None):
    release = get_release(tag, token) or create_release(tag, commit, token, notes, title)
    if release.get("tag_name") != tag or release.get("prerelease") is not tag.endswith("-preview"):
        raise PublishError("Gitee 发行版的标签或发布类型与目标不符。")
    target = release.get("target_commitish") or ""
    if re.fullmatch(r"[0-9a-f]{40}", target) and target != commit:
        raise PublishError("Gitee 发行版对应的源码提交与目标不符。")

    release_id = int(release["id"])
    for asset, digest in assets:
        url = publish_attachment(release_id, tag, asset, digest, token)
        if asset.suffix == ".dmg":
            print("GITEE_ASSET_URL=" + url)
            print("INSTALLER_SHA256=" + digest)
            print("GITEE_ATTACHMENT_SIZE=" + str(asset.stat().st_size))
        elif asset.name == "SHA256SUMS":
            remote_sums = command("curl", "-q", "-fsSL", "--connect-timeout", "12",
                                  "--max-time", "30", url, timeout=35)
            if remote_sums != asset.read_text(encoding="utf-8").strip():
                raise PublishError("Gitee 上的校验清单与本机发布文件不符。")
    print(f"GITEE_RELEASE_URL=https://gitee.com/{REPOSITORY}/releases/tag/{tag}")


def git_refs(remote, *patterns):
    listing = command("git", "ls-remote", remote, *patterns)
    return {name: oid for oid, name in (line.split("\t") for line in listing.splitlines())}


def get_github_source(tag):
    ref = f"refs/tags/{tag}"
    refs = git_refs(GITHUB_REMOTE, ref, ref + "^{}")
    tag_oid = refs.get(ref)
    commit = refs.get(ref + "^{}", tag_oid)
    if not tag_oid or not re.fullmatch(r"[0-9a-f]{40}", commit):
        raise PublishError("GitHub 上没有对应的发布标签。")
    return tag_oid, commit


def prepare_assets(tag, commit, local_dir, stage):
    release = json.loads(command("gh", "api", f"repos/{GITHUB_REPOSITORY}/releases/tags/{tag}"))
    preview = tag.endswith("-preview")
    if (release.get("tag_name") != tag or release.get("draft") is not False
            or release.get("prerelease") is not preview):
        raise PublishError("GitHub 发行版的标签或发布类型与目标不符。")

    version_tag = tag.removesuffix("-preview")
    dmg_pattern = re.escape(f"Codex-Harbor-{version_tag}") + (
        r"(?:-local|-preview)?-arm64\.dmg" if preview else r"-arm64\.dmg"
    )
    entries = [entry for entry in release["assets"] if entry.get("state") == "uploaded"]
    installers = [entry for entry in entries if re.fullmatch(dmg_pattern, entry["name"])]
    sums = [entry for entry in entries if entry["name"] == "SHA256SUMS"]
    if len(installers) != 1 or len(sums) != 1:
        raise PublishError("GitHub 发行版须包含一份对应版本的 DMG 和 SHA256SUMS。")
    sources = [entry for entry in entries if re.fullmatch(r"Mihomo-v[\d.]+-source\.tar\.gz", entry["name"])]
    selected = installers + sums + sources
    if len({entry["name"] for entry in selected}) != len(selected):
        raise PublishError("GitHub 发行版有重名附件。")

    assets = []
    for entry in selected:
        name = entry["name"]
        local_asset = local_dir / name
        staged_asset = stage / name
        remote_digest = entry.get("digest")
        if (remote_digest and local_asset.is_file()
                and remote_digest == "sha256:" + file_sha256(local_asset)):
            shutil.copyfile(local_asset, staged_asset)
        else:
            command("gh", "release", "download", tag, "--repo", GITHUB_REPOSITORY,
                    "--pattern", name, "--dir", str(stage), timeout=600)
        digest = file_sha256(staged_asset)
        if (staged_asset.stat().st_size != entry["size"]
                or (remote_digest and remote_digest != "sha256:" + digest)):
            raise PublishError(f"附件 {name} 与 GitHub 发行版记录不符。")
        assets.append((staged_asset, digest))

    installer, digest = assets[0]
    manifest = (stage / "SHA256SUMS").read_text(encoding="utf-8")
    matches = [value for value, name in re.findall(r"^([0-9a-f]{64})\s+\*?(\S+)$", manifest, re.M)
               if name == installer.name]
    if matches != [digest]:
        raise PublishError("DMG 与 GitHub 发行版的 SHA256SUMS 不符。")

    verify_args = ["/bin/zsh", str(ROOT / "Scripts/verify-dmg.sh"), str(installer)]
    if not preview:
        verify_args.extend(("--notarized", "--static-only"))
    verify_env = dict(os.environ, CODEX_HARBOR_EXPECTED_VERSION=version_tag[1:],
                      CODEX_HARBOR_EXPECTED_COMMIT=commit[:12])
    print("正在核对 DMG 签名、版本和源码提交。", flush=True)
    verification = command(*verify_args, env=verify_env, timeout=180)
    print(verification.splitlines()[-1], flush=True)
    return assets, release.get("body") or "", release.get("name")


def have_commit(oid):
    return subprocess.run(["git", "cat-file", "-e", oid + "^{commit}"], cwd=ROOT,
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0


def is_ancestor(older, newer):
    result = subprocess.run(["git", "merge-base", "--is-ancestor", older, newer], cwd=ROOT)
    if result.returncode > 1:
        raise PublishError("无法核对 Gitee 主分支的提交关系。")
    return result.returncode == 0


def sync_gitee_refs(tag, tag_oid, commit, token, stage):
    ref = f"refs/tags/{tag}"
    main_ref = "refs/heads/main"
    refs = git_refs(GITEE_REMOTE, main_ref, ref, ref + "^{}")
    gitee_tag = refs.get(ref + "^{}", refs.get(ref))
    gitee_main = refs.get(main_ref)
    if gitee_tag and gitee_tag != commit:
        raise PublishError("Gitee 上的同名标签已指向另一个提交。")
    if not gitee_main:
        raise PublishError("无法找到 Gitee 主分支。")

    push_refs = []
    if not have_commit(commit) or not gitee_tag:
        command("git", "fetch", "--no-tags", "--no-write-fetch-head", GITHUB_REMOTE, ref)
    if gitee_main != commit:
        if not have_commit(gitee_main):
            command("git", "fetch", "--no-tags", "--no-write-fetch-head", GITEE_REMOTE, main_ref)
        if not is_ancestor(commit, gitee_main):
            if not is_ancestor(gitee_main, commit):
                raise PublishError("Gitee 主分支与发布提交已分叉。")
            push_refs.append(f"{commit}:{main_ref}")
    if not gitee_tag:
        push_refs.append(f"{tag_oid}:{ref}")
    if push_refs:
        askpass = stage / "gitee-askpass"
        askpass.write_text(
            '#!/bin/sh\ncase "$1" in\n'
            '  *Username*) printf "%s\\n" "$GITEE_ACCOUNT" ;;\n'
            '  *Password*) printf "%s\\n" "$GITEE_TOKEN" ;;\n'
            'esac\n', encoding="utf-8",
        )
        askpass.chmod(0o700)
        env = dict(os.environ, GIT_ASKPASS=str(askpass), GIT_TERMINAL_PROMPT="0",
                   GITEE_ACCOUNT=GITEE_ACCOUNT, GITEE_TOKEN=token, LC_ALL="C")
        command("git", "-c", "credential.helper=", "push", "--atomic", GITEE_REMOTE,
                *push_refs, env=env, timeout=180)
    refs = git_refs(GITEE_REMOTE, ref, ref + "^{}")
    if refs.get(ref + "^{}", refs.get(ref)) != commit:
        raise PublishError("Gitee 发布标签校验失败。")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--configure", action="store_true", help="Save a Gitee token in macOS Keychain")
    mode.add_argument("--tag", help="Published vX.Y.Z or vX.Y.Z-preview GitHub Release tag")
    parser.add_argument("--assets-dir", type=Path, help="Directory containing the local release files")
    parser.add_argument("--commit", help="Expected full source commit SHA")
    parser.add_argument("--asset", type=Path, help="Verified installer used by the original entry point")
    parser.add_argument("--sha256", help="Verified installer SHA-256 paired with --asset")
    parser.add_argument("--notes", type=Path, help="Release notes paired with --asset")
    args = parser.parse_args()

    if os.environ.get("GITHUB_ACTIONS") == "true":
        raise PublishError("请在本机运行 Gitee 发布脚本。")
    if args.configure:
        configure_token()
        return
    if not re.fullmatch(TAG_PATTERN, args.tag):
        raise PublishError("Expected a version tag like v0.1.42 or v0.1.42-preview.")
    if args.commit and not re.fullmatch(r"[0-9a-f]{40}", args.commit):
        raise PublishError("Expected a full source commit SHA.")
    if args.asset is not None and (not args.commit or not args.sha256
            or not re.fullmatch(r"[0-9a-f]{64}", args.sha256) or args.asset.suffix.lower() != ".dmg"):
        raise PublishError("--asset requires a DMG, --commit, and --sha256.")
    if not args.asset and (args.sha256 or args.notes):
        raise PublishError("--sha256 and --notes require --asset.")

    token = require_token()
    # Pass the Mac's current proxy to tools that use environment proxy settings.
    for scheme, value in urllib.request.getproxies().items():
        if scheme in ("http", "https", "no"):
            os.environ.setdefault(scheme + "_proxy", value)

    if args.asset:
        verify_local(args.asset, args.sha256)
        notes = args.notes.read_text(encoding="utf-8") if args.notes else (
            f"Codex Harbor {args.tag}\n\nSource commit {args.commit}\n\nDMG SHA-256 {args.sha256}\n"
        )
        publish_attachments(args.tag, args.commit, [(args.asset, args.sha256)], notes, token)
        return

    tag_oid, commit = get_github_source(args.tag)
    if args.commit and args.commit != commit:
        raise PublishError("GitHub 发布标签与指定的源码提交不符。")
    local_dir = args.assets_dir or ROOT / "dist"
    if not args.assets_dir and args.tag.endswith("-preview"):
        local_dir /= "preview-" + args.tag.removesuffix("-preview")
    with tempfile.TemporaryDirectory(prefix="harbor-gitee-release-") as directory:
        stage = Path(directory)
        assets, notes, title = prepare_assets(args.tag, commit, local_dir, stage)
        sync_gitee_refs(args.tag, tag_oid, commit, token, stage)
        publish_attachments(args.tag, commit, assets, notes, token, title)


if __name__ == "__main__":
    try:
        main()
    except (PublishError, OSError, ValueError, subprocess.SubprocessError) as error:
        print(f"Gitee publishing failed: {error}", file=sys.stderr)
        sys.exit(1)
