#!/bin/zsh
set -euo pipefail

project_root="${0:A:h:h}"
build_root="$project_root/.build"
distribution_root="$project_root/dist"
app_path="$distribution_root/Codex Harbor.app"
staging_app_path="$distribution_root/.Codex Harbor.staging.app"
installed_app_path="/Applications/Codex Harbor.app"
state_dir="$build_root/harbor-packaging"
lock_dir="$build_root/build-app.lock"
lock_pid_file="$lock_dir/pid"

mode="${1:-fast}"
install_app=true
signing_transition=false
if [[ "${2:-}" == "--no-install" ]]; then
  install_app=false
elif [[ $# -ge 2 ]]; then
  echo "用法：$0 [fast|full|package-only] [--no-install [--prepare-signing-transition]]" >&2
  exit 2
fi
if [[ $# -ge 3 ]]; then
  if [[ $# == 3 && "$3" == "--prepare-signing-transition" && "$install_app" == false &&
        -n "${CODEX_HARBOR_SIGNING_PROFILE:-}" && "${CODEX_HARBOR_SIGN_IDENTITY:-auto}" == auto ]]; then
    signing_transition=true
  else
    echo "换签包只允许离线准备，须通过 CODEX_HARBOR_SIGNING_PROFILE 明确指定新签名配置。" >&2
    exit 2
  fi
fi
if [[ "${CODEX_HARBOR_REQUIRE_DEVELOPER_ID:-0}" == 1 &&
      "${CODEX_HARBOR_SIGN_IDENTITY:-}" != "Developer ID Application:"* ]]; then
  echo "正式发布需要显式配置 Developer ID Application 证书；拒绝临时或本地签名。" >&2
  exit 6
fi
case "$mode" in
  fast|full|package-only) ;;
  *)
    echo "用法：$0 [fast|full|package-only] [--no-install [--prepare-signing-transition]]" >&2
    exit 2
    ;;
esac
if [[ "$install_app" == true ]]; then
  python3 "$project_root/Scripts/install-app.py" --preflight
fi
# Avoid overloading smaller Macs; keep an explicit override for CI.
cpu_count="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
memory_bytes="$(sysctl -n hw.memsize 2>/dev/null || echo 8589934592)"
job_cap=4
if (( memory_bytes >= 17179869184 )); then job_cap=6
elif (( memory_bytes < 8589934592 )); then job_cap=2
fi
default_jobs=$((cpu_count < job_cap ? cpu_count : job_cap))
jobs="${CODEX_HARBOR_BUILD_JOBS:-$default_jobs}"

acquire_build_lock() {
  # A fresh checkout has no .build parent directory. Create it before locking.
  mkdir -p "$build_root"
  if mkdir "$lock_dir" 2>/dev/null; then
    echo "$$" > "$lock_pid_file"
    return 0
  fi

  local existing_pid=""
  if [[ -f "$lock_pid_file" ]]; then
    existing_pid="$(cat "$lock_pid_file" 2>/dev/null || true)"
  fi

  if [[ -n "$existing_pid" ]] && kill -0 "$existing_pid" 2>/dev/null; then
    echo "已有 Codex Harbor 打包任务正在运行（PID $existing_pid），避免重复编译。" >&2
    return 3
  fi

  echo "==> 检测到陈旧打包锁，自动清理"
  rm -f "$lock_pid_file"
  rmdir "$lock_dir" 2>/dev/null || {
    echo "无法清理陈旧打包锁：$lock_dir" >&2
    return 3
  }

  mkdir "$lock_dir"
  echo "$$" > "$lock_pid_file"
}

release_build_lock() {
  rm -f "$lock_pid_file"
  rmdir "$lock_dir" 2>/dev/null || true
}

acquire_build_lock
trap release_build_lock EXIT

app_signing_fingerprint() (
  local directory certificate
  directory="$(/usr/bin/mktemp -d /tmp/harbor-signing-fingerprint.XXXXXXXX)"
  trap 'for certificate in "$directory"/leaf*(N); do /bin/rm -- "$certificate"; done; /bin/rmdir "$directory"' EXIT
  /usr/bin/codesign --display --extract-certificates="$directory/leaf" "$1" 2>/dev/null || return 1
  if [[ -s "$directory/leaf0" ]]; then
    /usr/bin/shasum -a 1 "$directory/leaf0" | /usr/bin/awk '{ print toupper($1) }'
  fi
)

installed_signer=""
# A release-only CI build uses its explicit Developer ID independently of any
# locally installed developer copy. Local packages and installs keep continuity.
if [[ "$signing_transition" == false && -d "$installed_app_path" &&
      ( "$install_app" == true || "${CODEX_HARBOR_REQUIRE_DEVELOPER_ID:-0}" != 1 ) ]]; then
  installed_signer="$(app_signing_fingerprint "$installed_app_path")" || {
    echo "无法读取已安装应用的签名，已停止打包。请先确认当前安装完整。" >&2
    exit 6
  }
fi

# Sign with the same certificate on every build so the Agent retains its
# designated requirement (DR) across binary updates. Stable identifiers alone
# do NOT make ad-hoc signatures persistent in macOS TCC.
#
# Explicit CODEX_HARBOR_SIGN_IDENTITY overrides auto-detection, and "-" forces
# ad-hoc signing. Prefer Apple Development for local builds, Developer ID for
# distributed builds with an appropriate notarization workflow.
sign_identity="${CODEX_HARBOR_SIGN_IDENTITY:-auto}"
sign_keychain_args=()
sign_keychain_lookup_args=()
signing_profile_to_unlock=""
if [[ -n "${CODEX_HARBOR_SIGN_KEYCHAIN:-}" ]]; then
  if [[ "$sign_identity" == "auto" || "$sign_identity" == "-" || ! -f "$CODEX_HARBOR_SIGN_KEYCHAIN" ]]; then
    echo "显式签名钥匙串需要有效文件及明确的代码签名身份。" >&2
    exit 6
  fi
  sign_keychain_args=(--keychain "$CODEX_HARBOR_SIGN_KEYCHAIN")
  sign_keychain_lookup_args=("$CODEX_HARBOR_SIGN_KEYCHAIN")
fi
local_signing_profile="${CODEX_HARBOR_SIGNING_PROFILE:-$HOME/Library/Application Support/CodexHarbor/CodeSigning/profile.json}"
# Match a saved local signing profile to the installed certificate before
# unlocking any signing keychain. Never change the user's selected profile.
if [[ "$sign_identity" == "auto" ]] && {
  [[ -n "${CODEX_HARBOR_SIGNING_PROFILE:-}" ]] ||
  [[ -d "${local_signing_profile:h}" ]];
}; then
  if [[ ! -f "$local_signing_profile" ]]; then
    echo "固定签名配置缺失，已停止打包；不会改用临时签名。" >&2
    exit 6
  fi
  profile_identity="$(/usr/bin/plutil -extract identity raw -o - "$local_signing_profile")"
  if [[ -n "$installed_signer" && "$installed_signer" != "${profile_identity:u}" &&
        -z "${CODEX_HARBOR_SIGNING_PROFILE:-}" ]]; then
    local_signing_profile=""
    for saved_profile in "$HOME/Library/Application Support/CodexHarbor/CodeSigning"/generation-*/profile.json(N); do
      saved_identity="$(/usr/bin/plutil -extract identity raw -o - "$saved_profile" 2>/dev/null)" || continue
      if [[ "${saved_identity:u}" == "$installed_signer" ]]; then
        local_signing_profile="$saved_profile"
        profile_identity="$saved_identity"
        break
      fi
    done
  fi
  if [[ -n "$local_signing_profile" ]]; then
    if [[ -n "$installed_signer" && "${profile_identity:u}" != "$installed_signer" ]]; then
      echo "指定的签名配置与已安装版本不同。请选用原证书，打包已停止。" >&2
      exit 6
    fi
    signing_profile_to_unlock="$local_signing_profile"
    sign_identity="$profile_identity"
    signing_keychain="$(/usr/bin/plutil -extract keychainPath raw -o - "$local_signing_profile")"
    sign_keychain_args=(--keychain "$signing_keychain")
    sign_keychain_lookup_args=("$signing_keychain")
  fi
fi
if [[ "$sign_identity" == "auto" && -n "$installed_signer" ]]; then
  sign_identity="$installed_signer"
fi
# Identity discovery is read-only. A locked dedicated keychain may hide its
# identity; defer that case until the final signing phase instead of opening a
# password dialog before a long build.
resolve_signing_identity() {
  local available_identities signer selected
  selected="$sign_identity"
  available_identities="$(/usr/bin/security find-identity -v -p codesigning "${sign_keychain_lookup_args[@]}" 2>/dev/null)" || return 1
  if [[ "$selected" == auto ]]; then
    selected="$(print -r -- "$available_identities" | /usr/bin/awk '/"Apple Development: / { print $2; exit }')"
    if [[ -z "$selected" ]]; then
      selected="$(print -r -- "$available_identities" | /usr/bin/awk '/"Developer ID Application: / { print $2; exit }')"
    fi
    if [[ -z "$selected" ]]; then
      selected="$(print -r -- "$available_identities" | /usr/bin/awk '/"Codex Harbor Local Code Signing/ { print $2; exit }')"
    fi
    [[ -n "$selected" ]] || selected="-"
  fi
  if [[ "$selected" == "-" ]]; then
    [[ "$install_app" == false && -z "$installed_signer" && "${CODEX_HARBOR_REQUIRE_DEVELOPER_ID:-0}" != 1 ]] || return 1
    sign_identity="-"
    sign_authority=""
    return 0
  fi
  signer="$(print -r -- "$available_identities" | /usr/bin/awk -F '"' -v selected="$selected" '
    NF >= 3 {
      split($1, fields, " ")
      if ($2 == selected || toupper(fields[2]) == toupper(selected)) {
        result = fields[2] "\t" $2
        count++
      }
    }
    END { if (count == 1) print result; else exit 1 }
  ')" || return 1
  local fingerprint="${signer%%$'\t'*}"
  local authority="${signer#*$'\t'}"
  [[ -z "$installed_signer" || "$fingerprint" == "$installed_signer" ]] || return 1
  if [[ "${CODEX_HARBOR_REQUIRE_DEVELOPER_ID:-0}" == 1 && "$authority" != "Developer ID Application:"* ]]; then
    return 1
  fi
  sign_identity="$fingerprint"
  sign_authority="$authority"
}

sign_authority=""
signing_noninteractive="${CODEX_HARBOR_SIGNING_NONINTERACTIVE:-0}"
if [[ "$signing_noninteractive" != 0 && "$signing_noninteractive" != 1 ]]; then
  echo "CODEX_HARBOR_SIGNING_NONINTERACTIVE 必须为 0 或 1。" >&2
  exit 2
fi
signing_timeout="${CODEX_HARBOR_SIGNING_TIMEOUT:-120}"
if [[ "$signing_timeout" != <-> ]] || (( signing_timeout < 1 || signing_timeout > 600 )); then
  echo "CODEX_HARBOR_SIGNING_TIMEOUT 必须为 1–600 秒。" >&2
  exit 2
fi
signing_command() {
  local stage="$1"
  shift
  python3 "$project_root/Scripts/signing-command.py" "$signing_timeout" "$stage" "$@"
}
prepare_signing() {
  echo "==> 签名前检查：确认原签名身份与私钥访问权限"
  if [[ -n "$signing_profile_to_unlock" ]]; then
    local -a unlock_args
    unlock_args=( "$signing_profile_to_unlock" )
    if [[ "$signing_noninteractive" == 1 ]]; then unlock_args+=(--non-interactive); fi
    signing_command "解锁 Harbor 签名钥匙串" /usr/bin/swift -suppress-warnings "$project_root/Scripts/unlock-local-signing.swift" "${unlock_args[@]}" || return 6
  fi
  if ! resolve_signing_identity; then
    echo "无法匹配原签名身份或证书无效。请检查证书及私钥，不会换签。" >&2
    return 6
  fi
  if [[ "$sign_identity" != "-" ]]; then
    echo "==> 稳定代码签名身份：$sign_authority"
  else
    echo "==> 临时签名仅用于离线开发构建，不可安装。" >&2
  fi
}

digest_inputs() { python3 "$project_root/Scripts/package-digest.py" "$@"; }
hash_lines() { printf '%s\n' "$@" | /usr/bin/shasum -a 256 | /usr/bin/awk '{print $1}'; }
save_receipt() {
  local destination="$1" pending
  pending="$(/usr/bin/mktemp "$destination.XXXXXXXX")"
  shift
  printf '%s\n' "$*" > "$pending"
  /bin/mv -f "$pending" "$destination"
}

mkdir -p "$state_dir"
host_arch="$(uname -m)"
source_paths=("$project_root/Package.swift" "$project_root/Package.resolved" "$project_root/Sources"
              "$project_root/Tests/ProxySelfTest" "$project_root/Tests/ProxyIPCFixture" "$project_root/Tests/ProxyTestSupport")
source_digest="$(digest_inputs "${source_paths[@]}")"
build_key="$(hash_lines "$source_digest" "$(command -v swift)" "$(swift --version 2>&1)" \
  "$(/usr/bin/xcrun --show-sdk-path)" "$(/usr/bin/xcrun --show-sdk-version)" "$host_arch" "${SWIFT_EXEC:-}")"
resource_bundle="$build_root/release/CodexHarbor_CodexHarbor.bundle"
release_files=("$build_root/release/CodexHarbor" "$build_root/release/HarborChatGPTAgent"
               "$build_root/release/HarborUsageCardAgent" "$build_root/release/HarborProxyAgent" "$resource_bundle")
compilation_receipt="$state_dir/release"
cached_mode=""
cached_key=""
cached_digest=""
if [[ -f "$compilation_receipt" ]]; then
  read -r cached_mode cached_key cached_digest < "$compilation_receipt" || true
fi
output_digest=""
if [[ "$cached_key" == "$build_key" &&
      ( "$cached_mode" == fast || "$cached_mode" == full ) &&
      ( "$mode" == "$cached_mode" || "$mode" == package-only ) ]]; then
  output_digest="$(digest_inputs "${release_files[@]}" 2>/dev/null)" || output_digest=""
fi
if [[ -n "$output_digest" && "$output_digest" == "$cached_digest" ]]; then
  echo "==> 已核对 Release 产物，复用本次源码的编译结果"
else
  if [[ "$mode" == package-only ]]; then
    echo "现有 Release 产物与本次源码或工具链不匹配。请使用 fast 重新构建。" >&2
    exit 4
  fi
  build_flags=()
  if [[ "$mode" == fast ]]; then build_flags=(-Xswiftc -no-whole-module-optimization); fi
  echo "==> Release 编译（$mode，jobs=$jobs）"
  env \
    CLANG_MODULE_CACHE_PATH="$build_root/clang-module-cache" \
    SWIFTPM_MODULECACHE_OVERRIDE="$build_root/swift-module-cache" \
    swift build --disable-sandbox -c release --jobs "$jobs" "${build_flags[@]}"
  if [[ "$(digest_inputs "${source_paths[@]}")" != "$source_digest" ]]; then
    echo "编译期间源码已变化，请重新构建。" >&2
    exit 4
  fi
  output_digest="$(digest_inputs "${release_files[@]}")"
  save_receipt "$compilation_receipt" "$mode" "$build_key" "$output_digest"
fi

build_number="$(git -C "$project_root" rev-list --count HEAD 2>/dev/null || echo 13)"
build_commit="$(git -C "$project_root" rev-parse --short=12 HEAD 2>/dev/null || echo unknown)"
if [[ -n "$(git -C "$project_root" status --porcelain 2>/dev/null)" ]]; then
  build_commit="${build_commit}-dirty"
fi
release_tag="$(git -C "$project_root" describe --tags --exact-match --match 'v[0-9]*' 2>/dev/null || true)"
package_inputs=("$project_root/Scripts/build-app.sh" "$project_root/Scripts/unlock-local-signing.swift"
                "$project_root/Scripts/signing-command.py" "$project_root/Resources/Info.plist"
                "$project_root/Resources/AppIcon.icns" "$project_root/Resources/GeoData"
                "$project_root/Resources/Mihomo/$host_arch" "$project_root/Resources/Mihomo/LICENSE"
                "$project_root/Resources/Mihomo/README.md" "$project_root/Resources/Yams")
if [[ -d "$project_root/Resources/Dashboard" ]]; then package_inputs+=("$project_root/Resources/Dashboard"); fi
resource_digest="$(digest_inputs "${package_inputs[@]}")"
compute_package_key() {
  hash_lines "$output_digest" "$resource_digest" "$sign_identity" "$sign_authority" \
    "$build_number" "$build_commit" "$release_tag"
}
package_receipt="$state_dir/app"
# Reuse an already signed package without unlocking its private key. If the
# identity cannot be read while locked, continue to resource preparation.
if resolve_signing_identity && [[ -f "$package_receipt" && -d "$app_path" ]]; then
  package_key="$(compute_package_key)"
  read -r packaged_key packaged_digest < "$package_receipt" || true
  if [[ "${packaged_key:-}" == "$package_key" && -n "${packaged_digest:-}" &&
        "$(digest_inputs "$app_path")" == "$packaged_digest" ]] &&
        /usr/bin/codesign --verify --deep --strict "$app_path"; then
    echo "==> 已核对签名应用，复用：$app_path（无需解锁私钥）"
    if [[ "$install_app" == true ]]; then python3 "$project_root/Scripts/install-app.py" "$app_path"; fi
    exit 0
  fi
fi

rm -rf "$staging_app_path"
mkdir -p "$staging_app_path/Contents/MacOS" "$staging_app_path/Contents/Helpers" "$staging_app_path/Contents/Resources"
cp "$build_root/release/CodexHarbor" "$staging_app_path/Contents/MacOS/CodexHarbor"
cp "$build_root/release/HarborChatGPTAgent" "$staging_app_path/Contents/Helpers/HarborChatGPTAgent"
cp "$build_root/release/HarborUsageCardAgent" "$staging_app_path/Contents/Helpers/HarborUsageCardAgent"
cp "$build_root/release/HarborProxyAgent" "$staging_app_path/Contents/Helpers/HarborProxyAgent"
cp "$project_root/Resources/Info.plist" "$staging_app_path/Contents/Info.plist"
# Record the exact checkout used for this package.
if [[ "$build_number" == <-> ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $build_number" "$staging_app_path/Contents/Info.plist"
fi
if [[ "$release_tag" =~ '^v[0-9]+\.[0-9]+\.[0-9]+$' ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${release_tag#v}" "$staging_app_path/Contents/Info.plist"
fi
/usr/libexec/PlistBuddy -c "Add :HarborGitCommit string $build_commit" "$staging_app_path/Contents/Info.plist"
echo "==> 版本标记：${release_tag:-development} (${build_number}) · $build_commit"
cp "$project_root/Resources/AppIcon.icns" "$staging_app_path/Contents/Resources/AppIcon.icns"
# SwiftPM-generated resources are looked up via Bundle.module at runtime.
if [[ -d "$resource_bundle" ]]; then
  cp -R "$resource_bundle" "$staging_app_path/Contents/Resources/"
  # SwiftPM incremental builds may retain a previously declared resource.
  # Never redistribute the former third-party Codex Usage Card archive.
  rm -f "$staging_app_path/Contents/Resources/CodexHarbor_CodexHarbor.bundle/CodexUsageCard-macOS-0.9.5.bundledata"
fi
if [[ -d "$project_root/Resources/Dashboard" ]]; then
  mkdir -p "$staging_app_path/Contents/Resources/Dashboard"
  cp "$project_root/Resources/Dashboard/"* "$staging_app_path/Contents/Resources/Dashboard/"
fi
geo_source="$project_root/Resources/GeoData/$host_arch"
geo_manifest="$geo_source/SHA256SUMS"
for required in geoip.dat geosite.dat; do
  if [[ ! -f "$geo_manifest" || ! -f "$geo_source/$required" ]]; then
    echo "缺少内置地区资源：$required" >&2
    exit 7
  fi
  expected_checksum="$(/usr/bin/awk -v name="$required" '$2 == name { print $1 }' "$geo_manifest")"
  actual_checksum="$(/usr/bin/openssl dgst -sha256 -r "$geo_source/$required" | /usr/bin/awk '{ print $1 }')"
  if [[ -z "$expected_checksum" || "$actual_checksum" != "$expected_checksum" ]]; then
    echo "内置地区资源校验失败：$required" >&2
    exit 7
  fi
done

mihomo_source="$project_root/Resources/Mihomo/$host_arch"
mihomo_destination="$staging_app_path/Contents/Resources/Mihomo/$host_arch"
if [[ ! -f "$mihomo_source/mihomo" || ! -f "$mihomo_source/SHA256SUMS" ]]; then
  echo "缺少内置 Mihomo 资源：$mihomo_source" >&2
  exit 7
fi
mihomo_expected="$(/usr/bin/awk '$2 == "mihomo" { print $1 }' "$mihomo_source/SHA256SUMS")"
mihomo_actual="$(/usr/bin/openssl dgst -sha256 -r "$mihomo_source/mihomo" | /usr/bin/awk '{ print $1 }')"
if [[ -z "$mihomo_expected" || "$mihomo_actual" != "$mihomo_expected" ]]; then
  echo "内置 Mihomo 资源校验失败" >&2
  exit 7
fi
mkdir -p "$mihomo_destination"
cp "$mihomo_source/mihomo" "$geo_source/geoip.dat" "$geo_source/geosite.dat" "$mihomo_destination/"
chmod 644 "$mihomo_destination/geoip.dat" "$mihomo_destination/geosite.dat"
cp "$project_root/Resources/GeoData/README.md" "$mihomo_destination/GeoData-README.md"
cp "$geo_manifest" "$mihomo_destination/GeoData-SHA256SUMS"
for license in GeoIP-LICENSE GeoSite-LICENSE; do
  if [[ -f "$project_root/Resources/GeoData/$license" ]]; then
    cp "$project_root/Resources/GeoData/$license" "$mihomo_destination/"
  fi
done
cp "$project_root/Resources/Mihomo/LICENSE" "$project_root/Resources/Mihomo/README.md" "$staging_app_path/Contents/Resources/Mihomo/"
mkdir -p "$staging_app_path/Contents/Resources/Yams"
cp "$project_root/Resources/Yams/LICENSE" "$project_root/Resources/Yams/LICENSE-libyaml" "$staging_app_path/Contents/Resources/Yams/"
chmod 755 "$mihomo_destination/mihomo"
"$mihomo_destination/mihomo" -v >/dev/null
echo "==> 已内置 Mihomo 与地区资源（$host_arch）"
chmod 755 "$staging_app_path/Contents/MacOS/CodexHarbor" "$staging_app_path/Contents/Helpers/HarborChatGPTAgent" "$staging_app_path/Contents/Helpers/HarborUsageCardAgent" "$staging_app_path/Contents/Helpers/HarborProxyAgent"
# All potentially slow compilation and resource preparation is finished.
# Unlock only now; never change the configured keychain timeout or ACL.
prepare_signing || exit 6
package_key="$(compute_package_key)"

# Sign nested executables first, then the enclosing app. Avoid --deep when
# signing: it can re-sign nested code with an unexpected identity.
sign_options=()
if [[ "$sign_authority" == "Developer ID Application:"* ]]; then
  sign_options=(--options runtime --timestamp)
fi
sign_component() {
  local stage="$1"
  shift
  signing_command "$stage" /usr/bin/codesign --force "${sign_options[@]}" --sign "$sign_identity" "${sign_keychain_args[@]}" "$@" || {
    echo "签名未完成，保留当前安装及 Release 编译缓存；解锁/授权后可执行 package-only 重试。" >&2
    return 6
  }
}
# Exercise the same key and codesign path on a disposable local Mach-O before
# touching the staged components. Never modify installed or cached binaries.
if [[ "$sign_identity" != "-" ]]; then
  (
    probe_dir="$(/usr/bin/mktemp -d "$state_dir/signing-probe.XXXXXXXX")"
    trap '/bin/rm -rf -- "$probe_dir"' EXIT
    /bin/cp /usr/bin/true "$probe_dir/probe"
    sign_component "私钥签名预检" --identifier com.codexharbor.signing-probe "$probe_dir/probe" || exit 6
    signing_command "验证签名预检" /usr/bin/codesign --verify --strict "$probe_dir/probe" || exit 6
  ) || exit 6
fi

sign_component "签名 Mihomo" --identifier "com.codexharbor.mihomo" "$mihomo_destination/mihomo"
sign_component "签名 ChatGPT Agent" --identifier "com.codexharbor.agent" "$staging_app_path/Contents/Helpers/HarborChatGPTAgent"
sign_component "签名 Usage Card Agent" --identifier "com.codexharbor.usage-card-agent" "$staging_app_path/Contents/Helpers/HarborUsageCardAgent"
sign_component "签名 Proxy Agent" --identifier "com.codexharbor.proxy-agent" "$staging_app_path/Contents/Helpers/HarborProxyAgent"
sign_component "签名主应用" "$staging_app_path"

signing_command "完整应用验签" /usr/bin/codesign --verify --deep --strict "$staging_app_path" || exit 6
plutil -lint "$staging_app_path/Contents/Info.plist"
if [[ "$(digest_inputs "${package_inputs[@]}")" != "$resource_digest" ||
      "$(digest_inputs "${release_files[@]}")" != "$output_digest" ||
      "$(digest_inputs "${source_paths[@]}")" != "$source_digest" ]]; then
  echo "打包期间输入已变化，请重新构建。" >&2
  exit 4
fi

rm -rf "$app_path"
mv "$staging_app_path" "$app_path"
save_receipt "$package_receipt" "$package_key" "$(digest_inputs "$app_path")"

echo "==> Release 包已生成：$app_path"

if [[ "$install_app" == true ]]; then
  python3 "$project_root/Scripts/install-app.py" "$app_path"
fi
