#!/bin/bash
# First-time setup of the runtime folder: an empty config.json (kept if it
# already exists). Faces need nothing here: a project without an "avatar"
# gets the pixel robot the app draws in its colour.
set -euo pipefail
cd "$(dirname "$0")/.."

SUPPORT="$HOME/Library/Application Support/ClaudeStatusAvatar"
mkdir -p "$SUPPORT/sessions"

if [ ! -f "$SUPPORT/config.json" ]; then
  # An empty overlay: the example's settings, without its sample projects
  # (they point at ~/code folders that are not on this Mac) and without its
  # remoteControlFolders. Projects come from "+", folders from "Подключить к
  # Claude...". install.sh requires jq; without it, the bare minimum.
  if command -v jq >/dev/null 2>&1; then
    jq '.projects = [] | del(.remoteControlFolders)' config.example.json > "$SUPPORT/config.json"
  else
    printf '{\n  "projects": []\n}\n' > "$SUPPORT/config.json"
  fi
  echo "created $SUPPORT/config.json"
else
  echo "kept $SUPPORT/config.json"
fi
