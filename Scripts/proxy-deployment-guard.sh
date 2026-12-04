#!/bin/zsh
# Source from installation/rollback scripts. No live network changes here.
# A missing journal is safe only when no resident restart marker exists.
proxy_runtime_quiescent() {
  local root="$HOME/Library/Application Support/CodexHarbor/NetworkProxy"
  local journal="$root/proxy-agent-journal.json"
  local marker="$root/proxy-agent-active"
  local migration="$root/legacy-migration.json"
  local resident="$root/mihomo-resident.json"
  local legacy="$root/active-process.json"
  local systemRecovery="$root/system-recovery.json"
  local upgradeIntent="$root/mihomo-upgrade-intent.json"
  local upgradeRuntime="$root/mihomo-upgrade-runtime.json"
  local value key size
  if [[ -e "$marker" || -L "$marker" || -e "$migration" || -L "$migration" ||
        -e "$resident" || -L "$resident" || -e "$legacy" || -L "$legacy" ||
        -e "$systemRecovery" || -L "$systemRecovery" ||
        -e "$upgradeIntent" || -L "$upgradeIntent" ||
        -e "$upgradeRuntime" || -L "$upgradeRuntime" ]]; then
    echo "网络代理仍处于运行或迁移状态，请在代理页面明确断开并确认恢复后再部署。" >&2
    return 1
  fi
  if [[ -L "$journal" ]]; then
    echo "代理服务记录路径异常，拒绝部署。" >&2
    return 1
  fi
  if [[ ! -e "$journal" ]]; then return 0; fi
  [[ -f "$journal" ]] || return 1
  size="$(/usr/bin/stat -f '%z' "$journal")" || return 1
  (( size > 0 && size <= 1048576 )) || return 1
  # plutil -lint rejects JSON on some macOS releases, while -extract
  # parses JSON correctly. Validate the version and required keys.
  value="$(/usr/bin/plutil -extract version raw -o - "$journal" 2>/dev/null)" || return 1
  [[ "$value" == '1' ]] || return 1
  for key in ports routes engines; do
    value="$(/usr/bin/plutil -extract "$key" json -o - "$journal" 2>/dev/null | /usr/bin/tr -d '[:space:]')" || return 1
    [[ "$value" == '[]' || "$value" == '{}' ]] || {
      echo "代理服务仍持有入口或内核，拒绝部署（$key）。" >&2
      return 1
    }
  done
  # Optional fields are absent in the first journal schema.
  for key in pendingLaunches pendingRestarts suspendedPorts; do
    if /usr/bin/plutil -extract "$key" json -o - "$journal" >/dev/null 2>&1; then
      value="$(/usr/bin/plutil -extract "$key" json -o - "$journal" | /usr/bin/tr -d '[:space:]')" || return 1
      [[ "$value" == '[]' || "$value" == '{}' || "$value" == 'null' ]] || return 1
    fi
  done
  return 0
}

# Both the installer and the rollback must replace a closed app bundle.
proxy_require_app_closed() {
  if /usr/bin/pgrep -f '/Applications/Codex Harbor.app/Contents/MacOS/CodexHarbor$' >/dev/null; then
    echo "请先正常退出 Codex Harbor，再替换应用程序。" >&2
    return 1
  fi
  return 0
}

# Keep encrypted user settings and recovery evidence before replacing the
# application. Recovery records are evidence, never replay them blindly into
# the live network configuration.
proxy_backup_configuration() {
  local root="$HOME/Library/Application Support/CodexHarbor/NetworkProxy"
  local backup="$root/deployment-backup"
  local temporary name source
  [[ ! -L "$root" ]] || return 1
  if [[ ! -d "$root" ]]; then return 0; fi
  if [[ -e "$backup" || -L "$backup" ]]; then
    echo "已有代理配置备份；请先归档，避免覆盖回退资料。" >&2
    return 1
  fi
  temporary="$(/usr/bin/mktemp -d "$root/.deployment-backup.XXXXXXXX")" || return 1
  /bin/chmod 700 "$temporary" || { /bin/rm -rf "$temporary"; return 1; }
  for name in proxy-settings-v2.enc system-recovery.json active-process.json proxy-agent-journal.json mihomo-resident.json legacy-migration.json mihomo-upgrade-intent.json mihomo-upgrade-runtime.json; do
    source="$root/$name"
    if [[ -L "$source" || ( -e "$source" && ! -f "$source" ) ]]; then
      /bin/rm -rf "$temporary"
      return 1
    fi
    if [[ -f "$source" ]]; then
      /usr/bin/install -m 600 "$source" "$temporary/$name" || {
        /bin/rm -rf "$temporary"; return 1
      }
    fi
  done
  /bin/mv "$temporary" "$backup" || { /bin/rm -rf "$temporary"; return 1; }
  echo "已保留加密代理配置及恢复记录（不自动回放系统代理）。"
}
