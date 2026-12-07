#!/bin/zsh
# Create a versioned compressed DMG from the signed application bundle.
set -euo pipefail
project_root="${0:A:h:h}"
app="$project_root/dist/Codex Harbor.app"
[[ -d "$app" ]] || { echo "Missing packaged app: $app" >&2; exit 2; }
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")"
commit="$(/usr/libexec/PlistBuddy -c 'Print :HarborGitCommit' "$app/Contents/Info.plist")"
if [[ "${CODEX_HARBOR_EXPECTED_VERSION:-$version}" != "$version" ||
      "${CODEX_HARBOR_EXPECTED_COMMIT:-$commit}" != "$commit" ]]; then
  echo "签名 App 的版本或提交与打包目标不符。" >&2
  exit 3
fi
arch="$(uname -m)"
tag="$(git -C "$project_root" describe --tags --exact-match --match 'v[0-9]*' 2>/dev/null || true)"
head_commit="$(git -C "$project_root" rev-parse --short=12 HEAD 2>/dev/null || true)"
signature="$(/usr/bin/codesign --display --verbose=4 "$app" 2>&1)"
verify_options=()
if [[ "$signature" == *"Authority=Developer ID Application:"* || "${CODEX_HARBOR_REQUIRE_DEVELOPER_ID:-0}" == 1 ]]; then
  verify_options=(--developer-id)
fi
if [[ "$tag" =~ '^v[0-9]+\.[0-9]+\.[0-9]+$' && "$tag" == "v$version" && "$commit" == "$head_commit" \
  && -z "$(git -C "$project_root" status --porcelain)" ]]; then
  label="v$version"
  if (( ${#verify_options[@]} == 0 )); then label="$label-local"; fi
else
  label="dev-$commit"
fi
dmg="$project_root/dist/Codex-Harbor-${label}-${arch}.dmg"
if [[ "${1:-}" == "--print-path" ]]; then
  print -r -- "$dmg"
  exit 0
fi
if [[ $# -ne 0 ]]; then
  echo "用法：$0 [--print-path]" >&2
  exit 2
fi
compression="${CODEX_HARBOR_DMG_COMPRESSION:-6}"
[[ "$compression" == [1-9] ]] || { echo "Invalid DMG compression level" >&2; exit 2; }
app_digest="$(python3 "$project_root/Scripts/package-digest.py" "$app")"
recipe_digest="$(python3 "$project_root/Scripts/package-digest.py" "$0" "$project_root/Scripts/verify-dmg.sh")"
receipt_dir="$project_root/.build/harbor-packaging/created-dmgs"
receipt_key="$(printf '%s\n' "$label" "$arch" "$compression" "$app_digest" "$recipe_digest" "${verify_options[@]}" \
  | /usr/bin/shasum -a 256 | /usr/bin/awk '{print $1}')"
receipt="$receipt_dir/$receipt_key"
if [[ -f "$dmg" && -f "$receipt" ]] &&
   [[ "$(LC_ALL=C /usr/bin/shasum -a 256 "$dmg" | /usr/bin/awk '{print $1}')" == "$(cat "$receipt")" ]]; then
  echo "==> 复用已生成并验证的 DMG：$dmg"
  exit 0
fi
stage="$(/usr/bin/mktemp -d "/tmp/codex-harbor-dmg.XXXXXX")"
output_stage=""
trap '/bin/rm -rf -- "$stage"; if [[ -n "$output_stage" ]]; then /bin/rm -rf -- "$output_stage"; fi' EXIT
output_stage="$(/usr/bin/mktemp -d "$project_root/dist/.dmg-build.XXXXXX")"
pending_dmg="$output_stage/installer.dmg"
/usr/bin/ditto "$app" "$stage/Codex Harbor.app"
if [[ "$(python3 "$project_root/Scripts/package-digest.py" "$stage/Codex Harbor.app")" != "$app_digest" ]]; then
  echo "准备镜像时签名 App 已变化，请重新打包。" >&2
  exit 3
fi
/bin/ln -s /Applications "$stage/Applications"
/bin/cp "$app/Contents/Resources/AppIcon.icns" "$stage/.VolumeIcon.icns"
if /usr/bin/xcrun --find SetFile >/dev/null 2>&1; then
  /usr/bin/xcrun SetFile -a C "$stage" || true
fi
# Retrying a transient disk image error must not repeat the Swift build.
# Keep the previous verified installer until its replacement is verified.
for attempt in 1 2 3; do
  if /usr/bin/hdiutil create -ov -format UDZO -imagekey "zlib-level=$compression" \
      -volname "Codex Harbor" -srcfolder "$stage" "$pending_dmg" >"$output_stage/create.log" 2>&1; then
    /bin/cat "$output_stage/create.log"
    break
  fi
  /bin/cat "$output_stage/create.log" >&2
  if [[ "$attempt" == 3 ]] ||
     ! /usr/bin/grep -Eqi 'Resource (busy|temporarily unavailable)|资源暂时不可用|资源忙' "$output_stage/create.log"; then
    exit 1
  fi
  echo "==> 磁盘映像资源暂忙，重试 $((attempt + 1))/3" >&2
  /bin/rm -f -- "$pending_dmg"
  /bin/sleep "$((attempt * 5))"
done
CODEX_HARBOR_EXPECTED_VERSION="$version" CODEX_HARBOR_EXPECTED_COMMIT="$commit" \
  /bin/zsh "$project_root/Scripts/verify-dmg.sh" "$pending_dmg" "${verify_options[@]}"
/bin/mv -f -- "$pending_dmg" "$dmg"
checksum_line="$(LC_ALL=C /usr/bin/shasum -a 256 "$dmg")"
/bin/mkdir -p "$receipt_dir"
echo "${checksum_line%% *}" > "$output_stage/receipt"
/bin/mv -f "$output_stage/receipt" "$receipt"
echo "$checksum_line"
/bin/ls -lh "$dmg"
