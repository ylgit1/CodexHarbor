#!/bin/zsh
set -euo pipefail

project_root="${0:A:h:h}"
build_root="$project_root/.build"
distribution_root="$project_root/dist"
app_path="$distribution_root/Codex Harbor.app"
staging_app_path="$distribution_root/.Codex Harbor.staging.app"
installed_app_path="/Applications/Codex Harbor.app"
installed_staging_path="/Applications/.Codex Harbor.staging.app"
installed_backup_path="/Applications/.Codex Harbor.previous.app"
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
    /usr/bin/swift -suppress-warnings "$project_root/Scripts/unlock-local-signing.swift" "$local_signing_profile"
    sign_identity="$profile_identity"
    signing_keychain="$(/usr/bin/plutil -extract keychainPath raw -o - "$local_signing_profile")"
    sign_keychain_args=(--keychain "$signing_keychain")
    sign_keychain_lookup_args=("$signing_keychain")
  fi
fi
if [[ "$sign_identity" == "auto" && -n "$installed_signer" ]]; then
  sign_identity="$installed_signer"
fi
available_identities="$(/usr/bin/security find-identity -v -p codesigning "${sign_keychain_lookup_args[@]}" 2>/dev/null)"
if [[ "$sign_identity" == "auto" ]]; then
  sign_identity="$(print -r -- "$available_identities" | /usr/bin/awk '/"Apple Development: / { print $2; exit }')"
  if [[ -z "$sign_identity" ]]; then
    sign_identity="$(print -r -- "$available_identities" | /usr/bin/awk '/"Developer ID Application: / { print $2; exit }')"
  fi
  # Free local-only alternative: a persistent self-signed Code Signing
  # identity created once with Keychain Access Certificate Assistant.
  if [[ -z "$sign_identity" ]]; then
    sign_identity="$(print -r -- "$available_identities" | /usr/bin/awk '/"Codex Harbor Local Code Signing/ { print $2; exit }')"
  fi
  if [[ -z "$sign_identity" ]]; then sign_identity="-"; fi
fi
sign_authority=""
if [[ "$sign_identity" != "-" ]]; then
  signer="$(print -r -- "$available_identities" | /usr/bin/awk -F '"' -v selected="$sign_identity" '
    NF >= 3 {
      split($1, fields, " ")
      if ($2 == selected || toupper(fields[2]) == toupper(selected)) {
        result = fields[2] "\t" $2
        count++
      }
    }
    END { if (count == 1) print result; else exit 1 }
  ')" || {
    echo "无法唯一匹配指定的签名证书。请使用有效证书的完整名称或指纹。" >&2
    exit 6
  }
  sign_identity="${signer%%$'\t'*}"
  sign_authority="${signer#*$'\t'}"
fi
if [[ -n "$installed_signer" && "$sign_identity" != "$installed_signer" ]]; then
  echo "签名证书指纹与已安装版本不同，生成的包不能作为原位升级使用。请重新选择原证书。" >&2
  exit 6
fi
if [[ "$sign_identity" != "-" ]]; then
  echo "==> 稳定代码签名身份：$sign_authority"
else
  if [[ "$install_app" == true ]]; then
    echo "独立代理服务需要持久签名身份；拒绝安装无法建立认证 XPC 的版本。" >&2
    exit 6
  fi
  echo "==> 警告：没有有效的持久代码签名身份，仅允许生成开发包，独立代理服务不可用。" >&2
  echo "    更新 Agent 后，macOS 可能要求重新开启辅助功能和屏幕录制授权。" >&2
  echo "    免费方案：用钥匙串访问 → 证书助理创建「Codex Harbor Local Code Signing」自签名代码签名证书。" >&2
  echo "    或者登录 Xcode 的免费 Apple Account / Personal Team 创建开发证书。" >&2
fi
case "$mode" in
  fast)
    echo "==> Release 快速编译（关闭 WMO，jobs=$jobs）"
    env \
      CLANG_MODULE_CACHE_PATH="$build_root/clang-module-cache" \
      SWIFTPM_MODULECACHE_OVERRIDE="$build_root/swift-module-cache" \
      swift build --disable-sandbox -c release --jobs "$jobs" \
        -Xswiftc -no-whole-module-optimization
    ;;
  full)
    echo "==> Release 完整优化编译（WMO，jobs=$jobs）"
    env \
      CLANG_MODULE_CACHE_PATH="$build_root/clang-module-cache" \
      SWIFTPM_MODULECACHE_OVERRIDE="$build_root/swift-module-cache" \
      swift build --disable-sandbox -c release --jobs "$jobs"
    ;;
  package-only)
    if [[ ! -x "$build_root/release/CodexHarbor" || ! -x "$build_root/release/HarborChatGPTAgent" || ! -x "$build_root/release/HarborUsageCardAgent" || ! -x "$build_root/release/HarborProxyAgent" ]]; then
      echo "缺少 Release 可执行文件，不能仅打包。请先运行：Scripts/build-app.sh fast" >&2
      exit 4
    fi
    echo "==> 跳过编译，直接打包现有 Release 产物"
    ;;
  *)
    echo "用法：$0 [fast|full|package-only] [--no-install [--prepare-signing-transition]]" >&2
    exit 2
    ;;
esac

rm -rf "$staging_app_path"
mkdir -p "$staging_app_path/Contents/MacOS" "$staging_app_path/Contents/Helpers" "$staging_app_path/Contents/Resources"
cp "$build_root/release/CodexHarbor" "$staging_app_path/Contents/MacOS/CodexHarbor"
cp "$build_root/release/HarborChatGPTAgent" "$staging_app_path/Contents/Helpers/HarborChatGPTAgent"
cp "$build_root/release/HarborUsageCardAgent" "$staging_app_path/Contents/Helpers/HarborUsageCardAgent"
cp "$build_root/release/HarborProxyAgent" "$staging_app_path/Contents/Helpers/HarborProxyAgent"
mkdir -p "$staging_app_path/Contents/Library/LaunchAgents"
cp "$project_root/Resources/com.codexharbor.proxy-agent.plist" "$staging_app_path/Contents/Library/LaunchAgents/"
/usr/bin/plutil -lint "$staging_app_path/Contents/Library/LaunchAgents/com.codexharbor.proxy-agent.plist"
cp "$project_root/Resources/Info.plist" "$staging_app_path/Contents/Info.plist"
# Stamp builds with a monotonic revision and exact Git commit.
build_number="$(git -C "$project_root" rev-list --count HEAD 2>/dev/null || echo 13)"
build_commit="$(git -C "$project_root" rev-parse --short=12 HEAD 2>/dev/null || echo unknown)"
if [[ -n "$(git -C "$project_root" status --porcelain 2>/dev/null)" ]]; then
  build_commit="${build_commit}-dirty"
fi
release_tag="$(git -C "$project_root" describe --tags --exact-match --match 'v[0-9]*' 2>/dev/null || true)"
version_tag="$release_tag"
# Without an exact release tag, retain the version declared in Info.plist.
# A previous tag must not downgrade a newly prepared installer.
if [[ "$build_number" == <-> ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $build_number" "$staging_app_path/Contents/Info.plist"
fi
if [[ "$version_tag" =~ '^v[0-9]+\.[0-9]+\.[0-9]+$' ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${version_tag#v}" "$staging_app_path/Contents/Info.plist"
fi
/usr/libexec/PlistBuddy -c "Add :HarborGitCommit string $build_commit" "$staging_app_path/Contents/Info.plist"
echo "==> 版本标记：${release_tag:-development} (${build_number}) · $build_commit"
cp "$project_root/Resources/AppIcon.icns" "$staging_app_path/Contents/Resources/AppIcon.icns"
# SwiftPM-generated resources are looked up via Bundle.module at runtime.
resource_bundle="$build_root/release/CodexHarbor_CodexHarbor.bundle"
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
host_arch="$(uname -m)"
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
cp "$project_root/Resources/GeoData/GeoIP-LICENSE" "$project_root/Resources/GeoData/GeoSite-LICENSE" "$mihomo_destination/"
cp "$project_root/Resources/Mihomo/LICENSE" "$project_root/Resources/Mihomo/README.md" "$staging_app_path/Contents/Resources/Mihomo/"
mkdir -p "$staging_app_path/Contents/Resources/Yams"
cp "$project_root/Resources/Yams/LICENSE" "$project_root/Resources/Yams/LICENSE-libyaml" "$staging_app_path/Contents/Resources/Yams/"
chmod 755 "$mihomo_destination/mihomo"
"$mihomo_destination/mihomo" -v >/dev/null
echo "==> 已内置 Mihomo 与地区资源（$host_arch）"
chmod 755 "$staging_app_path/Contents/MacOS/CodexHarbor" "$staging_app_path/Contents/Helpers/HarborChatGPTAgent" "$staging_app_path/Contents/Helpers/HarborUsageCardAgent" "$staging_app_path/Contents/Helpers/HarborProxyAgent"
# Sign nested executables first, then the enclosing app. Avoid --deep when
# signing: it can re-sign nested code with an unexpected identity.
sign_options=()
if [[ "$sign_authority" == "Developer ID Application:"* ]]; then
  sign_options=(--options runtime --timestamp)
fi
codesign --force "${sign_options[@]}" --sign "$sign_identity" "${sign_keychain_args[@]}" --identifier "com.codexharbor.mihomo" "$mihomo_destination/mihomo"
codesign --force "${sign_options[@]}" --sign "$sign_identity" "${sign_keychain_args[@]}" --identifier "com.codexharbor.agent" "$staging_app_path/Contents/Helpers/HarborChatGPTAgent"
codesign --force "${sign_options[@]}" --sign "$sign_identity" "${sign_keychain_args[@]}" --identifier "com.codexharbor.usage-card-agent" "$staging_app_path/Contents/Helpers/HarborUsageCardAgent"
codesign --force "${sign_options[@]}" --sign "$sign_identity" "${sign_keychain_args[@]}" --identifier "com.codexharbor.proxy-agent" "$staging_app_path/Contents/Helpers/HarborProxyAgent"
codesign --force "${sign_options[@]}" --sign "$sign_identity" "${sign_keychain_args[@]}" "$staging_app_path"

codesign --verify --deep --strict "$staging_app_path"
plutil -lint "$staging_app_path/Contents/Info.plist"

rm -rf "$app_path"
mv "$staging_app_path" "$app_path"

echo "==> Release 包已生成：$app_path"

if [[ "$install_app" != true ]]; then
  echo "==> --no-install：仅生成 Release App，不替换 /Applications、不重载 Agent"
  echo "$app_path"
  exit 0
fi

echo "==> 安装到 /Applications"
if [[ -d "$installed_app_path" && "$(app_signing_fingerprint "$installed_app_path")" != "$installed_signer" ]]; then
  echo "编译期间已安装版本的签名发生变化，已停止替换。" >&2
  exit 6
fi
source "$project_root/Scripts/proxy-deployment-guard.sh"
proxy_unload_quiescent_agent || exit 6
if [[ -e "$installed_backup_path" ]]; then
  echo "保留的上一版本仍存在；请在确认可回退且验收完成后手动归档，拒绝覆盖备份。" >&2
  exit 6
fi
proxy_backup_configuration || exit 6
rm -rf "$installed_staging_path"
/usr/bin/ditto "$app_path" "$installed_staging_path"
codesign --verify --deep --strict "$installed_staging_path"
plutil -lint "$installed_staging_path/Contents/Info.plist"

if [[ -e "$installed_app_path" ]]; then
  mv "$installed_app_path" "$installed_backup_path"
fi

if mv "$installed_staging_path" "$installed_app_path"; then
  echo "==> 新版已替换，保留上一版本直到运行态健康验证完成"
else
  echo "安装新版失败，正在恢复原应用。" >&2
  rm -rf "$installed_staging_path"
  if [[ -e "$installed_backup_path" ]]; then
    mv "$installed_backup_path" "$installed_app_path"
  fi
  exit 5
fi

/bin/zsh "$project_root/Scripts/verify-installed-app.sh" --offline

verify_log="/tmp/codexharbor-install-verify.log"
verify_status="/tmp/codexharbor-install-verify.status"
rm -f "$verify_log" "$verify_status"
nohup /bin/zsh "$project_root/Scripts/reload-and-verify-installed-app.sh" >"$verify_log" 2>&1 &

echo "==> 已安排 Agent 安全重载与运行态校验"
echo "    状态：$verify_status"
echo "    日志：$verify_log"
echo "    若 health/catalog 校验失败，将自动恢复上一版本。"
echo "$installed_app_path"
