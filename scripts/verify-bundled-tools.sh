#!/usr/bin/env bash
#
# Verifies that an AndroLaunch.app is a complete, native-only package:
#
#   * only the pinned scrcpy-server jar (+ icons/manifest/licenses) lives in
#     Contents/Resources/tools — no adb or scrcpy CLI is present or executed,
#   * the server jar matches the pinned sha256 (native/engine/pins.env) and
#     the manifest versions,
#   * Contents/Frameworks contains the in-process engines (libandro_mirror,
#     libandro_adb) plus their pinned-source dependencies (FFmpeg SDL3),
#     all universal (arm64 + x86_64) in Release, all passing the strict
#     Mach-O allowlist check, all signed,
#   * no Mach-O references /opt/homebrew or the build cache.
#
# Usage: scripts/verify-bundled-tools.sh <path/to/AndroLaunch.app>
# Environment: ANDROLAUNCH_BUILD_MODE=release|debug (default release —
# standalone verification is strict; scripts/build-macos.sh passes debug for
# Debug builds).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="${1:-}"
MODE="${ANDROLAUNCH_BUILD_MODE:-release}"
MACHO_DEPS="$ROOT/native/deps/scripts/macho-deps.sh"
ALLOWLIST="$ROOT/native/deps/allowlist.txt"

if [[ -z "$APP" ]]; then
  echo "usage: $0 <path/to/AndroLaunch.app>" >&2
  exit 2
fi
if [[ ! -d "$APP/Contents/Resources/tools" ]]; then
  echo "error: no bundled tools found at $APP/Contents/Resources/tools" >&2
  exit 1
fi

# shellcheck source=/dev/null
. "$ROOT/native/engine/pins.env"

RESOURCES="$APP/Contents/Resources"
TOOLS="$RESOURCES/tools"
FAILURES=0

pass() { printf '  ok    %s\n' "$*"; }
fail() {
  printf '  FAIL  %s\n' "$*" >&2
  FAILURES=$((FAILURES + 1))
}

manifest_value() {
  plutil -extract "$1" raw -o - "$TOOLS/manifest.json" 2>/dev/null || true
}

echo "Verifying bundled tools in $APP (mode=$MODE)"

# ---------------------------------------------------------------------------
# Native-only contract: no adb/scrcpy CLI in the bundle. Hard failure — the
# app must never ship or execute them.
# ---------------------------------------------------------------------------
for forbidden in adb scrcpy; do
  if [[ -e "$TOOLS/$forbidden" ]]; then
    fail "legacy $forbidden CLI is bundled — the app must be native-only"
  else
    pass "no $forbidden CLI is bundled"
  fi
done
if grep -rInE '\b(Process\(|Process\s*\(|/opt/homebrew/bin/(adb|scrcpy))' \
    "$ROOT/macos/AndroLaunch/Core/Services/BundledTools.swift" >/dev/null 2>&1; then
  # Parent-owned resolver surface; only warn here — the bundle gate above is
  # the hard failure.
  fail "BundledTools.swift still references the legacy CLI spawn path"
else
  pass "BundledTools.swift has no legacy CLI spawn path"
fi

# ---------------------------------------------------------------------------
# Device-side server asset
# ---------------------------------------------------------------------------
if [[ -s "$TOOLS/scrcpy-server" ]]; then
  pass "scrcpy-server is present"
else
  fail "scrcpy-server is missing or empty"
fi
if [[ "$(head -c 2 "$TOOLS/scrcpy-server" 2>/dev/null)" == "PK" ]]; then
  pass "scrcpy-server is a zip/jar"
else
  fail "scrcpy-server does not look like a zip/jar"
fi
if [[ -f "$TOOLS/scrcpy-server" ]]; then
  ACTUAL_SHA="$(shasum -a 256 "$TOOLS/scrcpy-server" | awk '{print $1}')"
  if [[ "$ACTUAL_SHA" == "$SCRCPY_SERVER_SHA256" ]]; then
    pass "scrcpy-server sha256 matches pinned $SCRCPY_VERSION"
  else
    fail "scrcpy-server sha256 mismatch: $ACTUAL_SHA != $SCRCPY_SERVER_SHA256"
  fi
fi
for file in scrcpy.png disconnected.png manifest.json \
  licenses/{scrcpy,ffmpeg,SDL3,dav1d,protobuf,abseil,lz4,zstd,brotli,pcre2}-LICENSE.txt licenses/aosp-NOTICE.txt licenses/THIRD_PARTY_NOTICES.txt; do
  if [[ -s "$TOOLS/$file" ]]; then
    pass "$file is present"
  else
    fail "$file is missing"
  fi
done

MANIFEST_SERVER="$(manifest_value scrcpyServer)"
if [[ "$MANIFEST_SERVER" == "$SCRCPY_VERSION" ]]; then
  pass "manifest scrcpyServer matches pinned $SCRCPY_VERSION"
else
  fail "manifest scrcpyServer is '${MANIFEST_SERVER}' (expected $SCRCPY_VERSION)"
fi

# ---------------------------------------------------------------------------
# In-process native libraries + pinned dependencies
# ---------------------------------------------------------------------------
if [[ "$MODE" == release ]]; then
  executable="$APP/Contents/MacOS/AndroLaunch"
  archs="$(lipo -archs "$executable")"
  if [[ " $archs " == *" arm64 "* && " $archs " == *" x86_64 "* ]]; then
    pass "main executable is universal"
  else
    fail "main executable requires Intel and Apple silicon slices (found $archs)"
  fi
fi
SHIPPED=()
for dylib in libandro_mirror.dylib libandro_adb.dylib libSDL3.0.dylib; do
  LIB_PATH="$APP/Contents/Frameworks/$dylib"
  if [[ -f "$LIB_PATH" ]]; then
    pass "$dylib is embedded"
    SHIPPED+=("$LIB_PATH")
    if codesign --verify --strict "$LIB_PATH" >/dev/null 2>&1; then
      pass "$dylib signature verifies"
    else
      fail "$dylib signature is invalid"
    fi
  else
    fail "$dylib is missing from Contents/Frameworks"
  fi
done
SHIPPED=("$APP/Contents/Frameworks/"*.dylib)

if ((${#SHIPPED[@]} > 0)); then
  if [[ "$MODE" == "release" ]]; then
    if "$MACHO_DEPS" check --mode strict --allowlist "$ALLOWLIST" --universal "${SHIPPED[@]}"; then
      pass "Mach-O closure: strict allowlist + universal (arm64 + x86_64)"
    else
      fail "Mach-O closure: strict/universal check failed"
    fi
    for lib in "${SHIPPED[@]}"; do
      # Headers from `otool -L` are unindented; only dependency lines count.
      if otool -L "$lib" | grep -E '^[[:space:]]' \
          | grep -qE '/opt/homebrew|/usr/local/opt/|\.build-cache'; then
        fail "$lib references a non-system, non-pinned path"
      fi
    done
    pass "no Homebrew/build-cache paths in shipped Mach-O files"
  else
    if "$MACHO_DEPS" check --mode strict --allowlist "$ALLOWLIST" "${SHIPPED[@]}"; then
      pass "Mach-O closure: strict allowlist (debug, host slices accepted)"
    else
      fail "Mach-O closure: strict check failed (debug)"
    fi
  fi
fi

# The bundle signature must verify deeply (nested dylibs included).
if codesign --verify --deep --strict "$APP" >/dev/null 2>&1; then
  pass "app bundle signature (deep) verifies"
else
  fail "app bundle signature does not verify deeply"
fi

echo
if ((FAILURES > 0)); then
  echo "Bundled tools verification FAILED: $FAILURES problem(s)" >&2
  exit 1
fi
echo "Bundled tools verification passed."
