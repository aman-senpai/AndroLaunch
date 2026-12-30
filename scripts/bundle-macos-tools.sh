#!/usr/bin/env bash
#
# Copies the staged device-side assets into a built AndroLaunch.app.
# The app links the in-process adb + mirror engines; the ONLY thing bundled
# from downloads is the pinned scrcpy-server jar (pushed to the device by the
# engine) plus icons, manifest and licenses. No adb or scrcpy CLI is staged
# or executed.
#
# Invoked from the Xcode build phase "Bundle device assets" in
# macos/AndroLaunch.xcodeproj, and usable by hand:
#
#   scripts/bundle-macos-tools.sh <path/to/AndroLaunch.app/Contents/Resources> \
#                                 [codesign-identity]
#
# The staged assets come from scripts/fetch-bundled-tools.sh. When they are
# missing (first build after a clean checkout) the fetcher runs automatically
# unless ANDROLAUNCH_SKIP_TOOL_FETCH=1.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RESOURCES_DIR="${1:-}"
IDENTITY="${2:-${EXPANDED_CODE_SIGN_IDENTITY:-}}"
TOOLS_SRC="${ANDROLAUNCH_BUNDLED_TOOLS_DIR:-$ROOT/.build-cache/bundled-tools}/tools"

if [[ -z "$RESOURCES_DIR" ]]; then
  echo "usage: $0 <AndroLaunch.app/Contents/Resources> [codesign-identity]" >&2
  exit 2
fi
if [[ ! -d "$RESOURCES_DIR" ]]; then
  echo "error: resources directory does not exist: $RESOURCES_DIR" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# Refresh the staging folder (no-op while the manifest matches the pins).
# ---------------------------------------------------------------------------
if [[ "${ANDROLAUNCH_SKIP_TOOL_FETCH:-0}" == "1" ]]; then
  if [[ ! -f "$TOOLS_SRC/manifest.json" ]]; then
    echo "error: bundled assets are missing at $TOOLS_SRC" >&2
    echo "       run scripts/fetch-bundled-tools.sh first" >&2
    exit 1
  fi
else
  ANDROLAUNCH_BUNDLED_TOOLS_DIR="$(dirname "$TOOLS_SRC")" \
    "$ROOT/scripts/fetch-bundled-tools.sh"
fi

for required in scrcpy-server manifest.json; do
  if [[ ! -e "$TOOLS_SRC/$required" ]]; then
    echo "error: staged assets are incomplete, missing $required" >&2
    echo "       re-run scripts/fetch-bundled-tools.sh --force" >&2
    exit 1
  fi
done
# Belt and braces: a legacy CLI must never enter the bundle.
for forbidden in adb scrcpy; do
  if [[ -e "$TOOLS_SRC/$forbidden" ]]; then
    echo "error: legacy $forbidden CLI found in staged assets — refusing to bundle it" >&2
    echo "       re-run scripts/fetch-bundled-tools.sh --force" >&2
    exit 1
  fi
done

# ---------------------------------------------------------------------------
# Copy into the bundle. Remove stale files so a removed asset cannot linger.
# ---------------------------------------------------------------------------
DEST="$RESOURCES_DIR/tools"
rm -rf "$DEST"
mkdir -p "$RESOURCES_DIR"
ditto "$TOOLS_SRC" "$DEST"

chmod 644 "$DEST/scrcpy-server" "$DEST/manifest.json" "$DEST/scrcpy.png" \
  "$DEST/disconnected.png" "$DEST/licenses/"*

# Native dependency licenses + source offer live next to the tools folder.
mkdir -p "$RESOURCES_DIR/licenses"
cp "$DEST/licenses/"* "$RESOURCES_DIR/licenses/" 2>/dev/null || true

# Assets fetched by the build need no user approval.
xattr -dr com.apple.quarantine "$DEST" >/dev/null 2>&1 || true

# Sign data files are not signed; only verify the server jar is intact.
if [[ "$(head -c 2 "$DEST/scrcpy-server")" != "PK" ]]; then
  echo "error: scrcpy-server is not a zip/jar in the bundle" >&2
  exit 1
fi

echo "Bundled device assets -> $DEST"
echo "  server: $(du -h "$DEST/scrcpy-server" | cut -f1) scrcpy-server"
echo "  total:  $(du -sh "$DEST" | cut -f1)"
