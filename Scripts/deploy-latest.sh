#!/bin/zsh
# Default local deployment. A verified application can also be reused directly.
set -euo pipefail

project_root="${0:A:h:h}"
case "$#" in
  0) exec /bin/zsh "$project_root/Scripts/build-app.sh" fast ;;
  1) exec python3 "$project_root/Scripts/install-app.py" "$1" ;;
  *)
    echo "用法：$0 [已签名的 Codex Harbor.app]" >&2
    exit 2
    ;;
esac
