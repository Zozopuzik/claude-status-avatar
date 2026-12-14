#!/bin/bash
# Builds dist/ClaudeStatusAvatar.app (the window plus the csa-hook binary) and,
# with --run, restarts it.
set -euo pipefail
cd "$(dirname "$0")/.."

# The chat's agent runs in the Node sidecar next to the sources; the app finds
# it there (see AgentBridge.sidecarScript), so only its packages are needed.
if [ ! -d sidecar/node_modules/@anthropic-ai/claude-agent-sdk ]; then
  (cd sidecar && npm ci --no-audit --no-fund)
fi

swift build -c release --product ClaudeStatusAvatar
swift build -c release --product csa-hook
BIN="$(swift build -c release --show-bin-path)"

APP="dist/ClaudeStatusAvatar.app"
STAGE="dist/.ClaudeStatusAvatar.app.new"
rm -rf "$STAGE"
mkdir -p "$STAGE/Contents/MacOS"
cp "$BIN/ClaudeStatusAvatar" "$BIN/csa-hook" "$STAGE/Contents/MacOS/"
cp Resources/Info.plist "$STAGE/Contents/Info.plist"
# The Dock icon, drawn by the app itself (AppIcon.swift).
mkdir -p "$STAGE/Contents/Resources"
ICONS="$(mktemp -d)"
"$BIN/ClaudeStatusAvatar" --make-icon "$ICONS"
iconutil -c icns -o "$STAGE/Contents/Resources/AppIcon.icns" "$ICONS/AppIcon.iconset"
rm -r "$ICONS"
codesign --force --sign - "$STAGE/Contents/MacOS/csa-hook"
codesign --force --sign - "$STAGE"

# Swap in place: the hook path stays the same, and a hook that fires during the
# swap finds no binary and exits 0 (see scripts/install-hooks.sh).
if [ -d "$APP" ]; then mv "$APP" "dist/.ClaudeStatusAvatar.app.old"; fi
mv "$STAGE" "$APP"
rm -rf "dist/.ClaudeStatusAvatar.app.old"
echo "built $PWD/$APP"

if [ "${1:-}" = "--run" ]; then
  # Wait until the old one is gone: it holds overlay.lock until it exits, and
  # a new one that finds the lock taken quits.
  if pkill -x ClaudeStatusAvatar 2>/dev/null; then
    for _ in $(seq 1 50); do pgrep -x ClaudeStatusAvatar >/dev/null || break; sleep 0.2; done
  fi
  open "$APP"
  echo "started"
fi
