#!/bin/bash
# First-time setup of the runtime folder: config.json from the example (kept if
# it already exists). Faces need nothing here: a project without an "avatar"
# gets the pixel robot the app draws in its colour.
set -euo pipefail
cd "$(dirname "$0")/.."

SUPPORT="$HOME/Library/Application Support/ClaudeStatusAvatar"
mkdir -p "$SUPPORT/sessions"

if [ ! -f "$SUPPORT/config.json" ]; then
  cp config.example.json "$SUPPORT/config.json"
  echo "created $SUPPORT/config.json"
else
  echo "kept $SUPPORT/config.json"
fi
