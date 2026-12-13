#!/bin/bash
# Installs Claude Status Avatar on this Mac:
#   1. checks the tools it needs (macOS 15+, Swift, Node 18+, jq, claude, Warp);
#   2. builds dist/ClaudeStatusAvatar.app and installs the sidecar's packages;
#   3. creates config.json from config.example.json (an existing one is kept);
#   4. shows the hooks it would add to ~/.claude/settings.json and adds them
#      only after you say yes (a copy of the file goes to .backups/ first).
#      Permission rules in that file are never touched.
#
#   ./scripts/install.sh             ask before changing ~/.claude/settings.json
#   ./scripts/install.sh --yes       add the hooks without asking
#   ./scripts/install.sh --no-hooks  leave ~/.claude/settings.json alone
set -euo pipefail
cd "$(dirname "$0")/.."

YES=0
HOOKS=1
for a in "$@"; do
  case "$a" in
    --yes|-y) YES=1 ;;
    --no-hooks) HOOKS=0 ;;
    *) echo "unknown option: $a" >&2; exit 2 ;;
  esac
done

ok() { printf '  ok    %s\n' "$1"; }
warn() { printf '  warn  %s\n' "$1"; }
fail() { printf '  FAIL  %s\n' "$1"; MISSING=1; }
MISSING=0

echo "Checking tools"
major=$(sw_vers -productVersion | cut -d. -f1)
if [ "$major" -ge 15 ]; then ok "macOS $(sw_vers -productVersion)"; else fail "macOS 15 or newer is needed (found $(sw_vers -productVersion))"; fi
if command -v swift >/dev/null 2>&1; then ok "$(swift --version 2>/dev/null | head -1)"; else fail "swift: install Xcode or the Command Line Tools (xcode-select --install)"; fi
if command -v node >/dev/null 2>&1; then
  nv=$(node -p 'process.versions.node.split(".")[0]')
  if [ "$nv" -ge 18 ]; then ok "node $(node -v)"; else fail "Node.js 18+ is needed (found $(node -v))"; fi
else
  fail "node: install Node.js 18+ (https://nodejs.org or brew install node)"
fi
if command -v npm >/dev/null 2>&1; then ok "npm $(npm -v)"; else fail "npm comes with Node.js"; fi
if command -v jq >/dev/null 2>&1; then ok "jq"; else fail "jq: brew install jq (the hook installer edits JSON with it)"; fi
if command -v claude >/dev/null 2>&1; then ok "claude $(claude --version 2>/dev/null | head -1)"; else warn "claude (Claude Code) not on PATH: the chat needs it signed in"; fi
if [ -d "/Applications/Warp.app" ] || mdfind "kMDItemCFBundleIdentifier == 'dev.warp.Warp-Stable'" 2>/dev/null | grep -q .; then
  ok "Warp"
else
  warn "Warp not found: clicking a tile to start remote-control needs it; everything else works"
fi
[ "$MISSING" = 0 ] || { echo "Install the missing tools and run this again."; exit 1; }

echo
echo "Building"
(cd sidecar && npm ci --no-audit --no-fund >/dev/null)
ok "sidecar packages"
./scripts/build-app.sh | tail -1

echo
echo "Config"
./scripts/setup.sh

if [ "$HOOKS" = 1 ]; then
  echo
  echo "Hooks in ${CLAUDE_SETTINGS:-$HOME/.claude/settings.json}"
  if [ ! -f "${CLAUDE_SETTINGS:-$HOME/.claude/settings.json}" ]; then
    mkdir -p "$HOME/.claude"
    echo '{}' > "${CLAUDE_SETTINGS:-$HOME/.claude/settings.json}"
  fi
  if ./scripts/install-hooks.sh | tail -1 | grep -q "already installed"; then
    ok "already installed"
  elif [ "$YES" = 1 ]; then
    ./scripts/install-hooks.sh --apply | tail -1
  else
    ./scripts/install-hooks.sh || true
    printf 'Add these hooks? Only the csa-hook entries change. [y/N] '
    read -r answer
    if [ "$answer" = y ] || [ "$answer" = Y ]; then ./scripts/install-hooks.sh --apply | tail -1; else echo "skipped: run ./scripts/install-hooks.sh --apply later"; fi
  fi
fi

echo
echo "Done. Start it with: open \"$PWD/dist/ClaudeStatusAvatar.app\""
echo "Drag it to the Dock to keep it there. Projects: the + button, or config.json."
