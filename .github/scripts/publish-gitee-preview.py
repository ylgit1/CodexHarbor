"""Mirror verified preview attachments by using the repository's Gitee publisher."""

import os
from pathlib import Path
import runpy
import sys
import time
import urllib.parse

publisher = runpy.run_path("Scripts/publish-gitee-release.py")
PublishError = publisher["PublishError"]


def confirm_attachment(release_id, asset, size, token):
    for attempt in range(3):
        matches = [entry for entry in publisher["list_attachments"](release_id, token)
                   if entry.get("name") == asset.name]
        if matches:
            if len(matches) != 1 or int(matches[0].get("size", -1)) != size:
                raise PublishError(f"Gitee attachment {asset.name} has a conflicting size.")
            url = matches[0].get("browser_download_url")
            if not isinstance(url, str) or not url.startswith(
                    "https://gitee.com/yangxiaoyong01/CodexHarbor/releases/download/"):
                raise PublishError("Gitee did not return the official attachment link.")
            print(f"Verified {size}-byte attachment {asset.name} at {url}", flush=True)
            return
        if attempt == 2:
            raise PublishError(f"Gitee has not confirmed {asset.name}.")
        print(f"Uploading {asset.name} ({size} bytes), attempt {attempt + 1}", flush=True)
        try:
            publisher["upload_attachment"](release_id, asset, token, attempt=attempt)
        except PublishError as error:
            print(f"Upload returned {error}; checking the attachment before retrying.", file=sys.stderr, flush=True)
            time.sleep(5)


def main():
    token = os.environ.get("GITEE_TOKEN", "").strip()
    if not token:
        raise PublishError("GITEE_TOKEN is unavailable to this workflow.")
    tag = os.environ["PREVIEW_TAG"]
    commit = os.environ["SOURCE_COMMIT"]
    root = Path(os.environ["RUNNER_TEMP"]) / "harbor-preview"
    names = (os.environ["ASSET_NAME"], "SHA256SUMS", "Mihomo-v1.19.33-source.tar.gz")
    digests = tuple(os.environ[key] for key in ("EXPECTED_SHA256", "CHECKSUM_FILE_SHA256", "SOURCE_ARCHIVE_SHA256"))
    files = [(root / name, publisher["verify_local"](root / name, digest)) for name, digest in zip(names, digests)]
    notes = (root / "release-notes.md").read_text(encoding="utf-8")
    if commit not in notes or digests[0] not in notes:
        raise PublishError("Preview notes do not name the exact source and installer digest.")

    release = publisher["get_release"](tag, token)
    if release is None:
        fields = urllib.parse.urlencode({
            "access_token": token, "tag_name": tag,
            "name": f"Codex Harbor {tag.removesuffix('-preview')} 预览版", "body": notes,
            "target_commitish": commit, "prerelease": "true",
        }).encode("utf-8")
        release = publisher["api"](
            "releases", token=token, method="POST", data=fields,
            content_type="application/x-www-form-urlencoded",
        )
    if (not release or release.get("tag_name") != tag or release.get("target_commitish") != commit
            or release.get("prerelease") is not True):
        raise PublishError("Gitee did not confirm the expected preview release.")
    release_id = int(release["id"])
    print(f"Gitee preview release ID {release_id}.", flush=True)
    for path, size in files:
        confirm_attachment(release_id, path, size, token)
    print(f"INSTALLER_SHA256={digests[0]}", flush=True)


if __name__ == "__main__":
    try:
        main()
    except (PublishError, OSError, ValueError) as error:
        print(f"Gitee preview upload failed: {error}", file=sys.stderr)
        sys.exit(1)
