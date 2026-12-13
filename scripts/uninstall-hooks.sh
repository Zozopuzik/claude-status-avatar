#!/bin/bash
# Removes csa-hook entries from the user settings file, leaving every other hook
# alone. Prints the diff; writes only with --apply (after a backup).
set -euo pipefail
cd "$(dirname "$0")/.."

SETTINGS="${CLAUDE_SETTINGS:-$HOME/.claude/settings.json}"
NEW="$(mktemp)"
trap 'rm -f "$NEW"' EXIT
jq '
  def ours: [.hooks[]? | (.command // "") | test("csa-hook")] | any;
  if .hooks then
    .hooks |= (with_entries(.value |= map(select(ours | not))) | with_entries(select(.value | length > 0)))
    | if .hooks == {} then del(.hooks) else . end
  else . end
' "$SETTINGS" > "$NEW"

if diff -u "$SETTINGS" "$NEW"; then
  echo "no csa-hook entries, nothing to change"
  exit 0
fi

if [ "${1:-}" = "--apply" ]; then
  mkdir -p .backups
  BACKUP=".backups/settings.json.$(date +%Y%m%d-%H%M%S)"
  cp -p "$SETTINGS" "$BACKUP"
  cat "$NEW" > "$SETTINGS"
  echo "removed; backup: $PWD/$BACKUP"
else
  echo "dry run: nothing written. Run with --apply to write."
fi
