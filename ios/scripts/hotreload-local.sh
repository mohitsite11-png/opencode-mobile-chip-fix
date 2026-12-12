#!/bin/sh
set -eu

registration="${XDG_STATE_HOME:-$HOME/.local/state}/opencode/service.json"
if [ ! -f "$registration" ]; then
  echo "No managed OpenCode service registration found. Run: opencode2 service status" >&2
  exit 1
fi

password="$(jq -er '.password' "$registration")"
export SIMCTL_CHILD_OPENCODE_PASSWORD="$password"
export HOT_RELOAD=true
source="${HOTRELOAD_SOURCE:-OpenCode/App/AppView.swift}"
scripts/ensure-project.sh

exec ../hot-reload-kit/.build/release/hotreload \
  --project OpenCode.xcodeproj \
  --scheme OpenCode \
  --source "$source" \
  --derived-data DerivedData \
  --use-project-build-settings \
  "$@"
