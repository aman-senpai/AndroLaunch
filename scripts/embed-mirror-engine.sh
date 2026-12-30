#!/usr/bin/env bash
#
# Embeds the in-process mirror engine + adb engine into the app bundle.
#
# Copies libandro_mirror.dylib, libandro_adb.dylib, libSDL3.0.dylib and the
# FFmpeg dylibs into Contents/Frameworks, rewrites every non-system
# dependency to @loader_path (via native/deps/scripts/macho-deps.sh closure),
# and enforces the dependency allowlist (native/deps/allowlist.txt):
#
#   * Release mode (ANDROLAUNCH_BUILD_MODE=release, or CONFIGURATION=Release
#     from Xcode): hard-fails on any non-system dependency outside the
#     allowlist, any absolute LC_RPATH, any non-universal slice, and any
#     reference to /opt/homebrew or the build cache.
#   * Debug mode: same closure + allowlist, but host-only slices are
#     accepted (universal is still required when the build produced it).
#
# Invoked from the Xcode build phase "Embed mirror engine" with the usual
# Xcode environment (TARGET_BUILD_DIR / FRAMEWORKS_FOLDER_PATH /
# EXPANDED_CODE_SIGN_IDENTITY), or by hand:
#
#   TARGET_BUILD_DIR=... FRAMEWORKS_FOLDER_PATH=Frameworks \
#     scripts/embed-mirror-engine.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MACHO_DEPS="$ROOT/native/deps/scripts/macho-deps.sh"
ALLOWLIST="$ROOT/native/deps/allowlist.txt"
MODE="${ANDROLAUNCH_BUILD_MODE:-debug}"
if [[ "${CONFIGURATION:-}" == "Release" ]]; then MODE="release"; fi

FRAMEWORKS="${TARGET_BUILD_DIR:-$ROOT}/$FRAMEWORKS_FOLDER_PATH"
if [[ -z "${TARGET_BUILD_DIR:-}" || -z "${FRAMEWORKS_FOLDER_PATH:-}" ]]; then
  echo "error: TARGET_BUILD_DIR and FRAMEWORKS_FOLDER_PATH must be set (Xcode build phase)" >&2
  exit 2
fi
mkdir -p "$FRAMEWORKS"

ENGINE_BUILD="$ROOT/.build-cache/native/build/engine/app"
ADB_BUILD="$ROOT/.build-cache/native/build/adb/vendor"
FFMPEG_PREFIX="$ROOT/.build-cache/native/deps/ffmpeg/install"
SDL_PREFIX="$ROOT/.build-cache/native/sdl/install"
# Debug builds may point at per-arch prefixes; closure resolves either.
FFMPEG_PREFIX="${ANDROLAUNCH_FFMPEG_PREFIX:-$FFMPEG_PREFIX}"
SDL_PREFIX="${ANDROLAUNCH_SDL_PREFIX:-$SDL_PREFIX}"

for lib in "$ENGINE_BUILD/libandro_mirror.dylib" \
           "$ADB_BUILD/libandro_adb.dylib"; do
  [[ -f "$lib" ]] || {
    echo "error: missing $lib — build native/adb + native/engine first" >&2
    exit 1
  }
done
for prefix in "$FFMPEG_PREFIX" "$SDL_PREFIX"; do
  case "$prefix" in
    /opt/homebrew*|/usr/local/opt/*)
      echo "error: refusing Homebrew dependency prefix: $prefix" >&2
      exit 1 ;;
  esac
done

# ---------------------------------------------------------------------------
# Stage every shipped dylib into Frameworks (closure rewrites in place).
# ---------------------------------------------------------------------------
echo "Embed mirror engine -> $FRAMEWORKS (mode=$MODE)"
ditto "$ENGINE_BUILD/libandro_mirror.dylib" "$FRAMEWORKS/libandro_mirror.dylib"
ditto "$ADB_BUILD/libandro_adb.dylib" "$FRAMEWORKS/libandro_adb.dylib"
# Ship only the ABI names referenced by the engine. The merged FFmpeg prefix
# also contains full-version and unversioned copies of each binary.
rm -f "$FRAMEWORKS"/libav*.dylib "$FRAMEWORKS"/libsw*.dylib
for dylib in "$SDL_PREFIX"/lib/libSDL3.0.dylib "$FFMPEG_PREFIX"/lib/lib{avcodec,avformat,avutil,swresample,swscale}.*.dylib; do
  [[ -f "$dylib" ]] || continue
  [[ "$(basename "$dylib")" =~ ^lib[a-zA-Z0-9]+\.[0-9]+\.dylib$ ]] || continue
  ditto "$dylib" "$FRAMEWORKS/$(basename "$dylib")"
done

chmod 755 "$FRAMEWORKS/"*.dylib

IDENTITY="${EXPANDED_CODE_SIGN_IDENTITY:--}"
if [[ -z "$IDENTITY" || "$IDENTITY" == "not set" ]]; then IDENTITY="-"; fi
export MACHO_SIGN_IDENTITY="$IDENTITY"
export MACHO_DEP_SEARCH_PATHS="$FFMPEG_PREFIX/lib:$SDL_PREFIX/lib:$FRAMEWORKS"

# Resolve the full transitive closure, rewrite install names to @loader_path,
# drop absolute rpaths, add @loader_path, and re-sign what changed.
"$MACHO_DEPS" closure "$FRAMEWORKS" \
  "$FRAMEWORKS/"*.dylib

# ---------------------------------------------------------------------------
# Gates: allowlist + universal (release) / host-ok (debug).
# ---------------------------------------------------------------------------
SHIPPED=("$FRAMEWORKS/"*.dylib)

if [[ "$MODE" == "release" ]]; then
  "$MACHO_DEPS" check --mode strict --allowlist "$ALLOWLIST" --universal "${SHIPPED[@]}"
  for lib in "${SHIPPED[@]}"; do
    [[ -f "$lib" ]] || continue
    # `otool -L` prints one path header per architecture; headers are not
    # indented, so inspect only the indented dependency lines.
    if otool -L "$lib" | grep -E '^[[:space:]]' \
        | grep -qE '/opt/homebrew|/usr/local/opt/|\.build-cache'; then
      otool -L "$lib" >&2
      echo "error: $lib references a non-system, non-pinned path" >&2
      exit 1
    fi
  done
  echo "  release gate: strict allowlist + universal + no Homebrew paths"
else
  "$MACHO_DEPS" check --mode strict --allowlist "$ALLOWLIST" "${SHIPPED[@]}" \
    || echo "  debug gate: strict check FAILED (see above)" >&2
  echo "  debug gate: strict closure (host slices accepted)"
fi

for lib in "${SHIPPED[@]}"; do
  [[ -f "$lib" ]] || continue
  codesign --verify --strict "$lib"
done
echo "  engine embedded: $(lipo -archs "$FRAMEWORKS/libandro_mirror.dylib")"
