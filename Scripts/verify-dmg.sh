#!/bin/zsh
# Verify the actual distribution image without touching /Applications or system proxy settings.
set -euo pipefail

if [[ $# -lt 1 || $# -gt 3 || ! -f "$1" ||
      ( $# -ge 2 && "$2" != "--developer-id" && "$2" != "--notarized" ) ||
      ( $# -eq 3 && ( "$2" != "--notarized" || "$3" != "--static-only" ) ) ]]; then
  echo "用法：$0 <Codex-Harbor.dmg> [--developer-id|--notarized [--static-only]]" >&2
  exit 2
fi

dmg="${1:A}"
project_root="${0:A:h:h}"
mode="${2:-local}"
check_expected_build() {
  if [[ ( -n "${CODEX_HARBOR_EXPECTED_VERSION:-}" && "$1" != "$CODEX_HARBOR_EXPECTED_VERSION" ) ||
        ( -n "${CODEX_HARBOR_EXPECTED_COMMIT:-}" && "$2" != "$CODEX_HARBOR_EXPECTED_COMMIT" ) ]]; then
    echo "DMG 版本或源码提交与发布目标不符。" >&2
    exit 3
  fi
}
receipt=""
if [[ "$mode" != "--notarized" ]]; then
  dmg_hash="$(/usr/bin/shasum -a 256 "$dmg" | /usr/bin/awk '{print $1}')"
  verifier_hash="$(/usr/bin/shasum -a 256 "$0" | /usr/bin/awk '{print $1}')"
  receipt_dir="$project_root/.build/harbor-packaging/verified-dmgs"
  receipt="$receipt_dir/$(uname -m)-$mode-$verifier_hash-$dmg_hash"
  if [[ -f "$receipt" ]] && read -r verified_version verified_commit < "$receipt" &&
     [[ -n "$verified_version" && -n "$verified_commit" ]]; then
    check_expected_build "$verified_version" "$verified_commit"
    echo "DMG 校验值与已验安装副本一致：v$verified_version · $verified_commit"
    exit 0
  fi
fi
mountpoint="$(/usr/bin/mktemp -d /tmp/codex-harbor-mount.XXXXXX)"
install_stage=""
mounted=false
cleanup() {
  if [[ "$mounted" == true ]]; then
    /usr/bin/hdiutil detach -quiet "$mountpoint" || /usr/bin/hdiutil detach -force -quiet "$mountpoint" || true
  fi
  if [[ -n "$install_stage" ]]; then /bin/rm -rf -- "$install_stage"; fi
  /bin/rmdir "$mountpoint" 2>/dev/null || true
}
trap cleanup EXIT

for attempt in 1 2 3; do
  if verify_output="$(/usr/bin/hdiutil verify "$dmg" 2>&1)"; then
    printf '%s\n' "$verify_output"
    break
  fi
  printf '%s\n' "$verify_output" >&2
  if [[ "$attempt" == 3 ]] ||
     ! /usr/bin/grep -Eqi 'Resource (busy|temporarily unavailable)|资源暂时不可用|资源忙' <<< "$verify_output"; then
    exit 3
  fi
  /bin/sleep "$attempt"
done
if [[ "${2:-}" == "--notarized" ]]; then
  /usr/bin/xcrun stapler validate "$dmg"
  /usr/sbin/spctl --assess --type open --context context:primary-signature --verbose "$dmg"
fi
/usr/bin/hdiutil attach -quiet -nobrowse -readonly -noverify -mountpoint "$mountpoint" "$dmg"
mounted=true

mounted_app="$mountpoint/Codex Harbor.app"
[[ -L "$mountpoint/Applications" && "$(/usr/bin/readlink "$mountpoint/Applications")" == /Applications ]]
[[ -x "$mounted_app/Contents/MacOS/CodexHarbor" ]]
[[ -x "$mounted_app/Contents/Helpers/HarborChatGPTAgent" ]]
[[ -x "$mounted_app/Contents/Helpers/HarborUsageCardAgent" ]]
[[ -x "$mounted_app/Contents/Helpers/HarborProxyAgent" ]]
[[ ! -e "$mounted_app/Contents/Library/LaunchAgents/com.codexharbor.proxy-agent.plist" ]]
[[ ! -e "$mounted_app/Contents/Resources/CodexHarbor_HarborUsageCardAgent.bundle/usage-card.js" ]]
[[ ! -e "$mounted_app/Contents/Resources/CodexHarbor_CodexHarbor.bundle/CodexUsageCard-macOS-0.9.5.bundledata" ]]
[[ -x "$mounted_app/Contents/Resources/Mihomo/$(uname -m)/mihomo" ]]
[[ -f "$mounted_app/Contents/Resources/Mihomo/$(uname -m)/geoip.dat" ]]
[[ -f "$mounted_app/Contents/Resources/Mihomo/$(uname -m)/geosite.dat" ]]
[[ -s "$mounted_app/Contents/Resources/Mihomo/$(uname -m)/GeoData-README.md" ]]
[[ -s "$mounted_app/Contents/Resources/Mihomo/$(uname -m)/GeoData-SHA256SUMS" ]]
(cd "$mounted_app/Contents/Resources/Mihomo/$(uname -m)" && /usr/bin/shasum -a 256 -c GeoData-SHA256SUMS)
[[ -s "$mounted_app/Contents/Resources/Mihomo/LICENSE" ]]
[[ -s "$mounted_app/Contents/Resources/Mihomo/README.md" ]]
[[ ! -e "$mounted_app/Contents/Resources/Xray" ]]
[[ -s "$mounted_app/Contents/Resources/Yams/LICENSE" ]]
[[ -s "$mounted_app/Contents/Resources/Yams/LICENSE-libyaml" ]]
verified_app="$mounted_app"
if [[ "${3:-}" != "--static-only" ]]; then
  # Check the same drag-install copy that the user receives.
  install_stage="$(/usr/bin/mktemp -d /tmp/codex-harbor-install.XXXXXX)"
  verified_app="$install_stage/Codex Harbor.app"
  /usr/bin/ditto "$mounted_app" "$verified_app"
fi
/usr/bin/codesign --verify --deep --strict "$verified_app"
/usr/bin/plutil -lint "$verified_app/Contents/Info.plist"
if [[ "${2:-}" == "--developer-id" || "${2:-}" == "--notarized" ]]; then
  for signed_code in "$verified_app" \
    "$verified_app/Contents/Helpers/HarborChatGPTAgent" \
    "$verified_app/Contents/Helpers/HarborUsageCardAgent" \
    "$verified_app/Contents/Helpers/HarborProxyAgent" \
    "$verified_app/Contents/Resources/Mihomo/$(uname -m)/mihomo"; do
    signature="$(/usr/bin/codesign -dv --verbose=4 "$signed_code" 2>&1)"
    [[ "$signature" == *"Authority=Developer ID Application:"* \
      && "$signature" == *"(runtime)"* \
      && "$signature" == *"Timestamp="* ]] || {
      echo "缺少 Developer ID、Hardened Runtime 或安全时间戳：$signed_code" >&2
      exit 3
    }
  done
fi

version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$verified_app/Contents/Info.plist")"
commit="$(/usr/libexec/PlistBuddy -c 'Print :HarborGitCommit' "$verified_app/Contents/Info.plist")"
check_expected_build "$version" "$commit"
if [[ "${3:-}" == "--static-only" ]]; then
  echo "DMG 签名、公证及元数据验证通过：v$version · $commit"
  exit 0
fi

"$verified_app/Contents/Helpers/HarborChatGPTAgent" --print-tool-catalog
"$verified_app/Contents/Helpers/HarborProxyAgent" --verify-package
"$verified_app/Contents/Resources/Mihomo/$(uname -m)/mihomo" -v
[[ "$("$verified_app/Contents/MacOS/CodexHarbor" print-build-info)" == "v$version|$commit" ]]
if [[ -n "$receipt" ]]; then
  if [[ "$(/usr/bin/shasum -a 256 "$dmg" | /usr/bin/awk '{print $1}')" != "$dmg_hash" ]]; then
    echo "安装包在验证期间已变化。" >&2
    exit 3
  fi
  /bin/mkdir -p "$receipt_dir"
  pending_receipt="$(/usr/bin/mktemp "$receipt.XXXXXXXX")"
  printf '%s %s\n' "$version" "$commit" > "$pending_receipt"
  /bin/mv -f "$pending_receipt" "$receipt"
fi
echo "DMG 安装副本验证通过：v$version · $commit"
