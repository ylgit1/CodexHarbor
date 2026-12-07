#!/usr/bin/env python3
"""Publish a verified local Codex Harbor installer to Gitee or both hosts."""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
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
TAG_PATTERN = r"v\d+\.\d+\.\d+"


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
        "prerelease": "false",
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
    if release.get("tag_name") != tag or release.get("prerelease") is not False:
        raise PublishError("Gitee 发行版须使用对应的正式版本标签。")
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


def get_local_source(tag):
    ref = f"refs/tags/{tag}"
    try:
        tag_oid = command("git", "rev-parse", "--verify", "--quiet", ref)
        commit = command("git", "rev-parse", "--verify", "--quiet", ref + "^{commit}")
    except subprocess.CalledProcessError as error:
        raise PublishError(f"缺少本地发布标签 {tag}。请先用该版本的源码准备安装包。") from error
    return tag_oid, commit


def find_installer(tag, directory):
    names = [f"Codex-Harbor-{tag}-local-arm64.dmg", f"Codex-Harbor-{tag}-arm64.dmg"]
    locations = [directory] if directory else [ROOT / "dist" / tag, ROOT / "dist"]
    for folder in locations:
        matching = [folder / name for name in names if (folder / name).is_file()]
        if len(matching) > 1:
            raise PublishError("同一目录有两个安装包，请通过 --asset 指定要发布的本机文件。")
        if matching:
            return matching[0]
    raise PublishError(f"未找到 {tag} 的本机 DMG。请先打包，或通过 --assets-dir 指定本机目录。")


def prepare_assets(tag, commit, installer, expected_sha256, stage):
    # Both platforms read the same private snapshot even if a new build
    # replaces the original file while an upload is running.
    image = stage / installer.name
    shutil.copyfile(installer, image)
    digest = file_sha256(image)
    if expected_sha256 and expected_sha256 != digest:
        raise PublishError("本机 DMG 的 SHA-256 校验值不符。")

    local_manifest = installer.with_name("SHA256SUMS")
    entries = []
    if local_manifest.is_file():
        entries = re.findall(r"^([0-9a-f]{64})[ \t]+\*?([^ \t\r\n]+)$",
                             local_manifest.read_text(encoding="utf-8"), re.M)
        saved = [value for value, name in entries if name == installer.name]
        if saved and saved != [digest]:
            raise PublishError("本机 DMG 与相邻的 SHA256SUMS 不符。")
        if not saved:
            entries = []  # An adjoining manifest can belong to another build.

    assets = [(image, digest)]
    seen = {image.name}
    for archive_digest, name in entries:
        if re.fullmatch(r"Mihomo-v[\d.]+-source\.tar\.gz", name):
            if name in seen:
                raise PublishError(f"校验清单有重名附件 {name}。")
            seen.add(name)
            archive = stage / name
            shutil.copyfile(installer.parent / name, archive)
            verify_local(archive, archive_digest)
            assets.append((archive, archive_digest))
    sums = stage / "SHA256SUMS"
    sums.write_text("".join(f"{value}  {asset.name}\n" for asset, value in assets), encoding="utf-8")
    assets.append((sums, file_sha256(sums)))

    verify_args = ["/bin/zsh", str(ROOT / "Scripts/verify-dmg.sh"), str(image)]
    if installer.name == f"Codex-Harbor-{tag}-arm64.dmg":
        verify_args.extend(("--notarized", "--static-only"))
    verify_env = dict(os.environ, CODEX_HARBOR_EXPECTED_VERSION=tag[1:],
                      CODEX_HARBOR_EXPECTED_COMMIT=commit[:12])
    print("正在核对 DMG 签名、版本和源码提交。", flush=True)
    verification = command(*verify_args, env=verify_env, timeout=180)
    print(verification.splitlines()[-1], flush=True)
    return assets


def have_commit(oid):
    return subprocess.run(["git", "cat-file", "-e", oid + "^{commit}"], cwd=ROOT,
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0


def is_ancestor(older, newer):
    result = subprocess.run(["git", "merge-base", "--is-ancestor", older, newer], cwd=ROOT)
    if result.returncode > 1:
        raise PublishError("无法核对远端主分支的提交关系。")
    return result.returncode == 0


def sync_refs(remote, platform, tag, tag_oid, commit, credential_args, env):
    ref = f"refs/tags/{tag}"
    main_ref = "refs/heads/main"
    refs = git_refs(remote, main_ref, ref, ref + "^{}")
    published_tag = refs.get(ref + "^{}", refs.get(ref))
    main = refs.get(main_ref)
    if published_tag and published_tag != commit:
        raise PublishError(f"{platform} 上的同名标签已指向另一个提交。")
    if not main:
        raise PublishError(f"无法找到 {platform} 主分支。")

    push_refs = []
    if main != commit:
        if not have_commit(main):
            command("git", "fetch", "--no-tags", "--no-write-fetch-head", remote, main_ref)
        if not is_ancestor(commit, main):
            if not is_ancestor(main, commit):
                raise PublishError(f"{platform} 主分支与发布提交已分叉。")
            push_refs.append(f"{commit}:{main_ref}")
    if not published_tag:
        push_refs.append(f"{tag_oid}:{ref}")
    if push_refs:
        command("git", "-c", "credential.helper=", *credential_args, "push", "--atomic", remote,
                *push_refs, env=env, timeout=180)
        refs = git_refs(remote, ref, ref + "^{}")
        if refs.get(ref + "^{}", refs.get(ref)) != commit:
            raise PublishError(f"{platform} 发布标签校验失败。")


def publish_gitee(tag, tag_oid, commit, assets, notes, token, stage):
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
    sync_refs(GITEE_REMOTE, "Gitee", tag, tag_oid, commit, (), env)
    publish_attachments(tag, commit, assets, notes, token)


def github_release(tag):
    result = subprocess.run(
        ["gh", "release", "view", tag, "--repo", GITHUB_REPOSITORY,
         "--json", "tagName,isDraft,isPrerelease,assets,url"],
        cwd=ROOT, capture_output=True, text=True, timeout=45,
    )
    if result.returncode:
        if "release not found" in result.stderr.lower():
            return None
        raise PublishError("无法读取 GitHub 发行版。请检查 GitHub 授权和网络。")
    return json.loads(result.stdout)


def missing_github_assets(release, tag, assets):
    if release.get("tagName") != tag or release.get("isPrerelease") is not False:
        raise PublishError("GitHub 上已有同名的非正式发行版。")
    missing = []
    for local_asset, digest in assets:
        matches = [item for item in release["assets"] if item["name"] == local_asset.name]
        if not matches:
            missing.append(local_asset)
        elif (len(matches) != 1 or matches[0].get("size") != local_asset.stat().st_size
              or matches[0].get("digest") != "sha256:" + digest
              or matches[0].get("state") != "uploaded"):
            raise PublishError(f"GitHub 已有内容不同的附件 {local_asset.name}。")
    return missing


def publish_github(tag, tag_oid, commit, assets, notes, stage):
    sync_refs(GITHUB_REMOTE, "GitHub", tag, tag_oid, commit,
              ("-c", "credential.helper=!gh auth git-credential"), os.environ)
    release = github_release(tag)
    if release is None:
        notes_file = stage / "release-notes.md"
        notes_file.write_text(notes, encoding="utf-8")
        command("gh", "release", "create", tag, *(str(path) for path, _ in assets),
                "--repo", GITHUB_REPOSITORY, "--verify-tag", "--latest",
                "--title", f"Codex Harbor {tag}", "--notes-file", str(notes_file), timeout=2400)
    else:
        missing = missing_github_assets(release, tag, assets)
        if missing:
            command("gh", "release", "upload", tag, *(str(path) for path in missing),
                    "--repo", GITHUB_REPOSITORY, timeout=2400)
        if release.get("isDraft"):
            command("gh", "release", "edit", tag, "--repo", GITHUB_REPOSITORY,
                    "--draft=false", "--latest")
    release = github_release(tag)
    if not release or release.get("isDraft") or missing_github_assets(release, tag, assets):
        raise PublishError("GitHub 正式发行版附件未完成核对。")
    print("GITHUB_RELEASE_URL=" + release["url"], flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--configure", action="store_true", help="Save a Gitee token in macOS Keychain")
    mode.add_argument("--tag", help="Local vX.Y.Z release tag")
    parser.add_argument("--both", action="store_true", help="Upload the local installer to GitHub and Gitee in parallel")
    parser.add_argument("--assets-dir", type=Path, help="Directory containing the local release files")
    parser.add_argument("--commit", help="Expected full source commit SHA")
    parser.add_argument("--asset", type=Path, help="Verified installer used by the original entry point")
    parser.add_argument("--sha256", help="Verified installer SHA-256 paired with --asset")
    parser.add_argument("--notes", type=Path, help="Local release notes")
    args = parser.parse_args()

    if os.environ.get("GITHUB_ACTIONS") == "true":
        raise PublishError("请在本机运行 Gitee 发布脚本。")
    if args.configure:
        configure_token()
        return
    if not re.fullmatch(TAG_PATTERN, args.tag):
        raise PublishError("请使用 vX.Y.Z 格式的正式版本标签，例如 v0.1.42。")
    if args.commit and not re.fullmatch(r"[0-9a-f]{40}", args.commit):
        raise PublishError("Expected a full source commit SHA.")
    if args.asset is not None and (args.assets_dir or args.asset.suffix.lower() != ".dmg"):
        raise PublishError("--asset expects a local DMG path.")
    if args.sha256 and not re.fullmatch(r"[0-9a-f]{64}", args.sha256):
        raise PublishError("Expected a lowercase SHA-256.")

    _, commit = get_local_source(args.tag)
    if args.commit and args.commit != commit:
        raise PublishError("本地发布标签与指定的源码提交不符。")
    installer = args.asset or find_installer(args.tag, args.assets_dir)

    token = require_token()
    # Pass the Mac's current proxy to tools that use environment proxy settings.
    for scheme, value in urllib.request.getproxies().items():
        if scheme in ("http", "https", "no"):
            os.environ.setdefault(scheme + "_proxy", value)

    os.environ["GIT_TERMINAL_PROMPT"] = "0"
    os.environ["GH_PROMPT_DISABLED"] = "1"
    if args.both:
        if command("gh", "api", f"repos/{GITHUB_REPOSITORY}", "--jq", ".permissions.push") != "true":
            raise PublishError("当前 GitHub 账号没有发布权限。")
    with tempfile.TemporaryDirectory(prefix="harbor-gitee-release-") as directory:
        stage = Path(directory)
        assets = prepare_assets(args.tag, commit, installer, args.sha256, stage)
        tag_oid, checked_commit = get_local_source(args.tag)
        if checked_commit != commit:
            raise PublishError("验包期间本地标签发生变化。")
        signing = ("使用 Developer ID 签名并经 Apple 公证。"
                   if installer.name == f"Codex-Harbor-{args.tag}-arm64.dmg"
                   else "使用本地证书签名，未经 Apple 公证。")
        notes = args.notes.read_text(encoding="utf-8") if args.notes else (
            f"Codex Harbor {args.tag}\n\n适用于 macOS 14 或更新版本的 Apple 芯片 Mac。{signing}\n\n"
            f"源码提交 {commit}\n\nDMG SHA-256 {assets[0][1]}\n"
        )
        if not args.both:
            publish_gitee(args.tag, tag_oid, commit, assets, notes, token, stage)
            return
        with ThreadPoolExecutor(max_workers=2) as executor:
            uploads = {
                "GitHub": executor.submit(publish_github, args.tag, tag_oid, commit, assets, notes, stage),
                "Gitee": executor.submit(publish_gitee, args.tag, tag_oid, commit, assets, notes, token, stage),
            }
            errors = []
            for platform, upload in uploads.items():
                try:
                    upload.result()
                except (PublishError, OSError, ValueError, subprocess.SubprocessError) as error:
                    errors.append(f"{platform}: {error}")
            if errors:
                raise PublishError("\n".join(errors))


if __name__ == "__main__":
    try:
        main()
    except (PublishError, OSError, ValueError, subprocess.SubprocessError) as error:
        print(f"发布未完成：{error}", file=sys.stderr)
        sys.exit(1)
