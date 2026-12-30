#!/usr/bin/env bash
#
# Builds the macOS app.
#
# `-disable-sandbox` is required in this workspace: the harness runs commands
# in a file sandbox, and the Swift macro plugin server cannot apply its own
# nested sandbox there (SwiftUI's @State macro fails with "produced malformed
# response"). The flag only affects compiler subprocess sandboxing; it does
# not change the app.
#
# The app is a complete, native-only package: the in-process adb engine and
# mirror engine are built from pinned sources with pinned-source dependencies
# (static abseil/protobuf for adb; LGPL FFmpeg + patched SDL3 for the mirror
# engine); the only bundled download is the pinned scrcpy-server jar. No adb
# or scrcpy CLI is staged, bundled or executed anywhere in this pipeline.
#
# Order: server staging -> native engines -> refreshed
# device assets -> Xcode build (the "Embed mirror engine" phase embeds the
# dylibs; the "Bundle device assets" phase copies the server) -> verify.
#
# Usage: scripts/build-macos.sh [Debug|Release]
#
# Environment:
#   DERIVED_DATA_PATH      Derived-data dir (default /tmp/dd-androlaunch-$USER)
#   ANDROLAUNCH_BUILD_MODE release|debug (default: derived from CONFIG —
#                          Release -> release, Debug -> debug). Release
#                          hard-fails on non-universal output and any
#                          non-system dependency outside the pinned prefixes;
#                          Debug reuses already-built pinned prefixes.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="${1:-Debug}"
shift || true
DERIVED="${DERIVED_DATA_PATH:-/tmp/dd-androlaunch-$(whoami)}"

if [[ "${ANDROLAUNCH_BUILD_MODE:-}" == "" ]]; then
  if [[ "$CONFIG" == "Release" ]]; then ANDROLAUNCH_BUILD_MODE="release"
  else ANDROLAUNCH_BUILD_MODE="debug"; fi
fi
export ANDROLAUNCH_BUILD_MODE
destination=platform=macOS
if [[ "$CONFIG" == Release ]]; then
  destination=generic/platform=macOS
  set -- "$@" ONLY_ACTIVE_ARCH=NO "ARCHS=arm64 x86_64"
fi

# Stage the current companion before Xcode discovers its synchronized resources.
"$ROOT/android/build.sh" "$CONFIG"
cp "$ROOT/android/AndroLaunchCompanion.apk" "$ROOT/macos/AndroLaunch/AndroLaunchCompanion.apk"

# Pinned-prefix dep builders (static adb deps, LGPL FFmpeg, patched SDL3).
# Debug reuses already-built prefixes; Release rebuilds them so stale dev
# artifacts cannot ship.
"$ROOT/native/deps/scripts/build-adb-deps.sh"
"$ROOT/scripts/fetch-bundled-tools.sh"

# In-process adb library (static abseil/protobuf; universal in release).
"$ROOT/native/adb/scripts/build.sh"

# Mirror engine (pinned scrcpy source + patches; pinned FFmpeg/SDL3).
"$ROOT/native/engine/scripts/build.sh"

# Device-side assets: pinned scrcpy-server jar + licenses (no CLIs).
"$ROOT/scripts/fetch-bundled-tools.sh"

# Ad hoc identities have no Team ID, so dyld cannot validate nested libraries.
# Only relax this for an explicitly ad hoc local rehearsal.
for setting in "$@"; do
  if [[ "$setting" == CODE_SIGN_IDENTITY=- ]]; then
    set -- "$@" ENABLE_HARDENED_RUNTIME=NO
    break
  fi
done

xcodebuild \
  -project "$ROOT/macos/AndroLaunch.xcodeproj" \
  -scheme AndroLaunch \
  -configuration "$CONFIG" \
  -destination "$destination" \
  -derivedDataPath "$DERIVED" \
  OTHER_SWIFT_FLAGS="-disable-sandbox" \
  build "$@"

APP="$DERIVED/Build/Products/$CONFIG/AndroLaunch.app"
[[ -d "$APP" ]] || { echo "Missing $APP" >&2; exit 1; }
cmp "$ROOT/android/AndroLaunchCompanion.apk" "$APP/Contents/Resources/AndroLaunchCompanion.apk"
echo "app: $APP"
"$ROOT/scripts/verify-bundled-tools.sh" "$APP"
"$ROOT/scripts/test-mcp.sh" "$APP/Contents/MacOS/AndroLaunch"
