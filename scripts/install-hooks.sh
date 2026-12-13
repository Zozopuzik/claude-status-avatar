#!/bin/bash
# Registers csa-hook for the Claude Code events the window needs, in the user
# settings file. Prints the diff; writes only with --apply (after a backup into
# .backups/). Running it again replaces our entries, never anyone else's.
set -euo pipefail
cd "$(dirname "$0")/.."

SETTINGS="${CLAUDE_SETTINGS:-$HOME/.claude/settings.json}"
HOOK="$PWD/dist/ClaudeStatusAvatar.app/Contents/MacOS/csa-hook"
# A missing binary (mid-rebuild, app deleted) must not bother Claude: exit 0.
CMD="\"$HOOK\" 2>/dev/null || true"
EVENTS='["SessionStart","UserPromptSubmit","PreToolUse","PostToolUse","PermissionRequest","Notification","Stop","SessionEnd"]'

NEW="$(mktemp)"
trap 'rm -f "$NEW"' EXIT
jq --arg cmd "$CMD" --argjson events "$EVENTS" '
  def ours: [.hooks[]? | (.command // "") | test("csa-hook")] | any;
  .hooks = (.hooks // {})
  | reduce $events[] as $e (.;
      .hooks[$e] = (((.hooks[$e] // []) | map(select(ours | not)))
                    + [{"hooks": [{"type": "command", "command": $cmd, "timeout": 5}]}]))
' "${SETTINGS}" > "$NEW"

if diff -u "$SETTINGS" "$NEW"; then
  echo "already installed, nothing to change"
  exit 0
fi

if [ "${1:-}" = "--apply" ]; then
  mkdir -p .backups
  BACKUP=".backups/settings.json.$(date +%Y%m%d-%H%M%S)"
  cp -p "$SETTINGS" "$BACKUP"
  cat "$NEW" > "$SETTINGS"   # in place: keeps the inode and permissions
  echo "applied; backup: $PWD/$BACKUP"
else
  echo "dry run: nothing written. Run with --apply to write."
fi
