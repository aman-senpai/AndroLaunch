#!/usr/bin/env bash
#
# One-command verification for the feature milestone:
#   Android companion → macOS Debug build → shared logic tests → Hub snapshots
#   → MCP stdio smoke test.
#
# Usage: scripts/verify-milestone.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DERIVED="${DERIVED_DATA_PATH:-/tmp/dd-androlaunch-verify}"
APP="$DERIVED/Build/Products/Debug/AndroLaunch.app/Contents/MacOS/AndroLaunch"
OUT="$ROOT/build/hub-snapshots"

echo "== macOS build (Debug) =="
DERIVED_DATA_PATH="$DERIVED" "$ROOT/scripts/build-macos.sh" Debug

echo "== shared logic tests =="
"$ROOT/scripts/test-macos-logic.sh"

echo "== Hub + platform snapshots =="
DERIVED_DATA_PATH="$DERIVED" "$ROOT/scripts/render-hub-snapshots.sh" "$OUT"
echo "== Menu-bar glass panel snapshots =="
"$APP" --render-menu-bar-panel-snapshots "$ROOT/build/panel-snapshots"
if [[ -d "$ROOT/build/platform-snapshots" ]]; then
  echo "platform snapshots: $ROOT/build/platform-snapshots"
fi

echo "== app runtime smoke =="
"$APP" --open-menu-bar-panel >/tmp/androlaunch-verify-app.log 2>&1 &
APP_PID=$!
sleep 5
if ! kill -0 "$APP_PID" 2>/dev/null; then
  echo "app crashed during launch; see /tmp/androlaunch-verify-app.log" >&2
  exit 1
fi
kill "$APP_PID" 2>/dev/null || true
wait "$APP_PID" 2>/dev/null || true

echo "== MCP stdio smoke =="
"$ROOT/scripts/test-mcp.sh" "$APP"

echo
echo "All milestone checks passed."
echo "Snapshots: $OUT"
