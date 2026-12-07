#!/bin/zsh
# Publish the same verified local installer to both platforms.
set -euo pipefail
project_root="${0:A:h:h}"
exec python3 "$project_root/Scripts/publish-gitee-release.py" --both "$@"
