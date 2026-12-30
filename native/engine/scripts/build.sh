#!/usr/bin/env bash
#
# build.sh — reproducible build of the AndroLaunch in-process mirror engine.
#
#   * downloads the pinned scrcpy 5.0.1 tarball (sha256 from pins.env),
#   * extracts a clean source tree into .build-cache/native/engine-src,
#   * applies the patch series in native/engine/patches (in order),
#   * stages native/engine/{include,src} into the fork as app/engine,
#   * configures it with meson against the PINNED dependency prefixes built
#     from source (LGPL FFmpeg + patched SDL3; see
#     native/deps/scripts/build-ffmpeg.sh and scripts/build-sdl.sh) — never
#     Homebrew,
#   * builds libandro_mirror.dylib per arch and lipo-merges a universal
#     (arm64 + x86_64) library into .build-cache/native/build/engine/app/,
#   * builds the AppKit smoke harness (host arch only, dev tool),
#   * verifies that the produced dylibs have no fork/exec/posix_spawn
#     references and no non-system, non-pinned dependencies.
#
# Usage:
#   native/engine/scripts/build.sh [--clean] [--server <scrcpy-server>]
#                                  [--arch arm64|x86_64|all] [--host-only]
#
#   --arch all (default) builds both slices and merges a universal dylib.
#   --host-only / --arch <host> is the fast Debug path: one slice, no merge.
#   --clean    re-extract the scrcpy source (re-apply all patches from scratch)
#              and rebuild from an empty build directory.
#   --server   path to the scrcpy-server jar to bundle; defaults to the staged
#              asset from scripts/fetch-bundled-tools.sh; sha256 verified.
#
# Environment:
#   ANDROLAUNCH_BUILD_MODE  release | debug (default debug). Release hard-fails
#                           on any non-system dependency outside the pinned
#                           prefixes and on non-universal output.
#   ANDROLAUNCH_FFMPEG_PREFIX / ANDROLAUNCH_SDL_PREFIX  override the pinned
#                           prefixes (must still not be Homebrew).
#
# Outputs (in .build-cache/native/build/engine):
#   app/libandro_mirror.dylib   the engine library (universal by default)
#   app/libandro_mirror-<arch>.dylib per-arch intermediates (when universal)
#   embed_smoke                 the AppKit device smoke harness (host arch)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ROOT="$(cd "$ENGINE_DIR/../.." && pwd)"
DEPS_COMMON="$ROOT/native/deps/scripts/common.sh"
# shellcheck source=/dev/null
. "$DEPS_COMMON"

PINS="$ENGINE_DIR/pins.env"
PATCH_DIR="$ENGINE_DIR/patches"
CACHE="$ROOT/.build-cache/native/engine-src"
BUILD="$ROOT/.build-cache/native/build/engine"
ADB_LIB_DIR="$ROOT/.build-cache/native/build/adb/vendor"
DEFAULT_SERVER="$ROOT/.build-cache/bundled-tools/tools/scrcpy-server"
MACHO_DEPS="$ROOT/native/deps/scripts/macho-deps.sh"
ALLOWLIST="$ROOT/native/deps/allowlist.txt"

MODE="${ANDROLAUNCH_BUILD_MODE:-debug}"
HOST="$(host_arch)"
ARCHES="all"
CLEAN=0
SERVER=""

while [ $# -gt 0 ]; do
  case "$1" in
    --clean) CLEAN=1; shift ;;
    --server) SERVER="$2"; shift 2 ;;
    --arch) ARCHES="$2"; shift 2 ;;
    --host-only) ARCHES="$HOST"; shift ;;
    -h|--help) sed -n '2,55p' "$0"; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

[ -f "$PINS" ] || die "missing $PINS"
# shellcheck source=/dev/null
. "$PINS"
: "${SCRCPY_VERSION:?pins.env must define SCRCPY_VERSION}"
: "${SCRCPY_TARBALL_URL:?}"
: "${SCRCPY_TARBALL_SHA256:?}"
: "${SCRCPY_SERVER_SHA256:?}"

TARBALL="$CACHE/scrcpy-v$SCRCPY_VERSION.tar.gz"
SRC="$CACHE/scrcpy-$SCRCPY_VERSION"
STAMP="$CACHE/.patched-$SCRCPY_VERSION"

for tool in meson ninja clang curl tar; do
  command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool"
done

# --------------------------------------------------------------------------
# Pinned dependency prefixes (source-built, never Homebrew)
# --------------------------------------------------------------------------
# Fast Debug path reuses the already-built pinned prefixes. Release always
# (re)builds the universal prefixes first so a stale dev build cannot ship.
if [ "$MODE" = "release" ]; then
  info "release mode: (re)building pinned FFmpeg/SDL3 prefixes"
  FFMPEG_PREFIX="$("$ROOT/native/deps/scripts/build-ffmpeg.sh")"
  SDL_PREFIX="$("$SCRIPT_DIR/build-sdl.sh")"
else
  FFMPEG_PREFIX="${ANDROLAUNCH_FFMPEG_PREFIX:-$ROOT/.build-cache/native/deps/ffmpeg}"
  SDL_PREFIX="${ANDROLAUNCH_SDL_PREFIX:-$ROOT/.build-cache/native/sdl}"
  if [ ! -d "$FFMPEG_PREFIX/lib/pkgconfig" ]; then
    info "building pinned FFmpeg prefix (first run)"
    FFMPEG_PREFIX="$("$ROOT/native/deps/scripts/build-ffmpeg.sh")"
  fi
  if [ ! -f "$SDL_PREFIX/lib/pkgconfig/SDL3.pc" ] && [ ! -f "$SDL_PREFIX/lib/pkgconfig/sdl3.pc" ]; then
    info "building pinned SDL3 prefix (first run)"
    SDL_PREFIX="$("$SCRIPT_DIR/build-sdl.sh")"
  fi
fi
for p in "$FFMPEG_PREFIX" "$SDL_PREFIX"; do
  case "$p" in
    /opt/homebrew*|/usr/local/opt/*) die "refusing Homebrew dependency prefix: $p" ;;
  esac
  [ -d "$p" ] || die "pinned dependency prefix missing: $p (run native/deps/scripts/build-all.sh)"
done
# LGPL evidence: the pinned FFmpeg build records its configure line.
CONFIG_TXT="$FFMPEG_PREFIX/share/doc/ffmpeg/ffmpeg-config.txt"
if [ -f "$CONFIG_TXT" ]; then
  grep -q -- '--disable-gpl' "$CONFIG_TXT" || die "pinned FFmpeg does not record --disable-gpl"
  grep -q -- '--disable-version3' "$CONFIG_TXT" || die "pinned FFmpeg does not record --disable-version3"
  if grep -q -- '--enable-gpl' "$CONFIG_TXT"; then die "pinned FFmpeg enables GPL"; fi
fi

# Per-arch prefixes (for per-arch meson builds + pkg-config search paths).
PREFIX_ARM64="$ROOT/.build-cache/native/deps/ffmpeg/arm64/install"
PREFIX_X86_64="$ROOT/.build-cache/native/deps/ffmpeg/x86_64/install"
SDL_ARM64="$ROOT/.build-cache/native/sdl/arm64/install"
SDL_X86_64="$ROOT/.build-cache/native/sdl/x86_64/install"
PKG_PATHS="$PREFIX_ARM64/lib/pkgconfig:$PREFIX_X86_64/lib/pkgconfig:$SDL_ARM64/lib/pkgconfig:$SDL_X86_64/lib/pkgconfig"

# --------------------------------------------------------------------------
# scrcpy-server (device-side jar)
# --------------------------------------------------------------------------
if [ -z "$SERVER" ]; then
  SERVER="$DEFAULT_SERVER"
  [ -f "$SERVER" ] || die "scrcpy-server not found at $SERVER (pass --server, or run scripts/fetch-bundled-tools.sh)"
  verify_sha256 "$SERVER" "$SCRCPY_SERVER_SHA256"
  info "scrcpy-server verified: $SERVER"
else
  [ -f "$SERVER" ] || die "scrcpy-server not found: $SERVER"
  info "scrcpy-server (custom): $SERVER"
fi

# --------------------------------------------------------------------------
# In-process adb library (host backend for the smoke harness)
# --------------------------------------------------------------------------
ADB_HEADER="$ROOT/native/adb/include/andro_adb.h"
ADB_LIB="$ADB_LIB_DIR/libandro_adb.dylib"
[ -f "$ADB_HEADER" ] || die "missing $ADB_HEADER"
[ -f "$ADB_LIB" ] || die "missing $ADB_LIB — build the in-process adb library first: native/adb/scripts/build.sh"

# --------------------------------------------------------------------------
# Pinned source tarball + patches
# --------------------------------------------------------------------------
mkdir -p "$CACHE"
if [ "$CLEAN" = 1 ]; then
  rm -rf "$SRC" "$STAMP" "$BUILD"
fi
download "$SCRCPY_TARBALL_URL" "$TARBALL"
verify_sha256 "$TARBALL" "$SCRCPY_TARBALL_SHA256"

PATCH_HASH="$(cat "$PATCH_DIR"/*.patch | shasum -a 256 | cut -d' ' -f1)"
if [ -f "$STAMP" ] && [ "$(cat "$STAMP")" != "$PATCH_HASH" ]; then rm -f "$STAMP"; fi
if [ ! -f "$STAMP" ]; then rm -rf "$SRC"; fi
if [ ! -d "$SRC" ]; then
  tar -xzf "$TARBALL" -C "$CACHE"
  [ -d "$SRC" ] || die "unexpected tarball layout (expected $SRC)"
fi
if [ ! -f "$STAMP" ]; then
  step "Applying engine patch series"
  for patch_file in "$PATCH_DIR"/*.patch; do
    [ -e "$patch_file" ] || die "no patches found in $PATCH_DIR"
    info "$(basename "$patch_file")"
    patch -p1 -d "$SRC" --batch --forward -i "$patch_file" \
      || die "failed to apply $(basename "$patch_file")"
  done
  printf '%s\n' "$PATCH_HASH" > "$STAMP"
fi
rm -rf "$SRC/app/engine"
mkdir -p "$SRC/app/engine"
cp -R "$ENGINE_DIR/include" "$SRC/app/engine/include"
cp -R "$ENGINE_DIR/src" "$SRC/app/engine/src"

# --------------------------------------------------------------------------
# Per-arch meson builds
# --------------------------------------------------------------------------
build_arch() {
  local arch="$1"
  local arch_prefix="$PREFIX_ARM64"
  local arch_sdl="$SDL_ARM64"
  if [ "$arch" = x86_64 ]; then
    arch_prefix="$PREFIX_X86_64"
    arch_sdl="$SDL_X86_64"
  fi
  local build_dir="$BUILD/$arch"
  rm -rf "$build_dir"
  mkdir -p "$build_dir"
  step "meson configure ($arch, pinned deps, usb/v4l2 off, engine lib on)"
  # shellcheck disable=SC2086
  if [ "$arch" = "$HOST" ]; then
    PKG_CONFIG_PATH="$arch_prefix/lib/pkgconfig:$arch_sdl/lib/pkgconfig:$PKG_PATHS" meson setup "$build_dir" "$SRC" \
      --buildtype=release \
      -Dcompile_server=false \
      -Dprebuilt_server="$SERVER" \
      -Dstatic=false \
      -Dusb=false \
      -Dv4l2=false \
      -Dengine_lib=true \
      > "$build_dir.configure.log" 2>&1 || { cat "$build_dir.configure.log" >&2; die "meson configure failed ($arch)"; }
  else
    local wrappers="$CACHE/wrappers"
    write_cc_wrappers "$wrappers" "$arch"
    local cross_file="$CACHE/cross-$arch.txt"
    meson_cross_file "$cross_file" "$arch" "$wrappers" ""
    PKG_CONFIG_PATH="$arch_prefix/lib/pkgconfig:$arch_sdl/lib/pkgconfig:$PKG_PATHS" meson setup "$build_dir" "$SRC" \
      --cross-file "$cross_file" \
      --buildtype=release \
      -Dcompile_server=false \
      -Dprebuilt_server="$SERVER" \
      -Dstatic=false \
      -Dusb=false \
      -Dv4l2=false \
      -Dengine_lib=true \
      > "$build_dir.configure.log" 2>&1 || { cat "$build_dir.configure.log" >&2; die "meson configure failed ($arch)"; }
  fi
  ninja -C "$build_dir" app/libandro_mirror.dylib > "$build_dir.ninja.log" 2>&1 \
    || { cat "$build_dir.ninja.log" >&2; die "build failed ($arch)"; }
  local lib="$build_dir/app/libandro_mirror.dylib"
  [ -f "$lib" ] || die "missing build output: $lib"
  info "archs: $(lipo -archs "$lib") (expected $arch)"
  if ! lipo -archs "$lib" | tr ' ' '\n' | grep -qx "$arch"; then
    die "libandro_mirror ($arch) has wrong archs: $(lipo -archs "$lib")"
  fi
}

mkdir -p "$BUILD/app"
case "$ARCHES" in
  all)
    build_arch arm64
    build_arch x86_64
    LIB_ARM="$BUILD/arm64/app/libandro_mirror.dylib"
    LIB_X86="$BUILD/x86_64/app/libandro_mirror.dylib"
    cp "$LIB_ARM" "$BUILD/app/libandro_mirror-arm64.dylib"
    cp "$LIB_X86" "$BUILD/app/libandro_mirror-x86_64.dylib"
    lipo -create "$LIB_ARM" "$LIB_X86" -output "$BUILD/app/libandro_mirror.dylib"
    LIB="$BUILD/app/libandro_mirror.dylib"
    info "universal libandro_mirror: $(lipo -archs "$LIB")"
    ;;
  arm64|x86_64)
    build_arch "$ARCHES"
    cp "$BUILD/$ARCHES/app/libandro_mirror.dylib" "$BUILD/app/libandro_mirror.dylib"
    cp "$BUILD/$ARCHES/app/libandro_mirror.dylib" "$BUILD/app/libandro_mirror-$ARCHES.dylib"
    LIB="$BUILD/app/libandro_mirror.dylib"
    ;;
  *) die "arch must be arm64, x86_64, all, or host" ;;
esac

# --------------------------------------------------------------------------
# Smoke harness (AppKit host; links the engine + in-process adb)
# --------------------------------------------------------------------------
SMOKE="$BUILD/embed_smoke"
HOST_LIB_DIR="$BUILD/$HOST/app"
step "Building AppKit smoke harness (host $HOST)"
clang -fobjc-arc -O2 -arch "$HOST" \
  -o "$SMOKE" \
  "$ENGINE_DIR/tests/embed_smoke.m" \
  -I "$ENGINE_DIR/include" \
  -I "$ROOT/native/adb/include" \
  -L "$HOST_LIB_DIR" -landro_mirror \
  -L "$ADB_LIB_DIR" -landro_adb \
  -Wl,-rpath,"$HOST_LIB_DIR" \
  -Wl,-rpath,"$ADB_LIB_DIR" \
  -Wl,-rpath,"$SDL_PREFIX/lib" \
  -framework Cocoa \
  -Wno-deprecated-declarations

# --------------------------------------------------------------------------
# Safety + dependency gates
# --------------------------------------------------------------------------
step "Verifying no subprocess entry points"
for lib in "$BUILD"/app/libandro_mirror*.dylib; do
  [ -f "$lib" ] || continue
  if nm -u "$lib" | grep -Eq '_(fork|vfork|execv|execve|execl|posix_spawn|system|popen)$'; then
    nm -u "$lib" | grep -E '_(fork|vfork|execv|execve|execl|posix_spawn|system|popen)$' >&2
    die "libandro_mirror references a process-spawning API"
  fi
  info "no process-spawn references: $(basename "$lib")"
done

step "Checking Mach-O dependencies"
# Per-arch slices must resolve to system + pinned-prefix dylibs. The strict
# gate runs over the shipped (universal) library when packaging the app
# (scripts/embed-mirror-engine.sh); here release mode fails on any
# /opt/homebrew reference, debug mode warns.
if [ "$MODE" = "release" ]; then
  for lib in "$BUILD"/app/libandro_mirror*.dylib; do
    [ -f "$lib" ] || continue
    # Pre-embed slices legitimately point at the pinned deps/SDL prefixes;
    # scripts/embed-mirror-engine.sh rewrites those to @loader_path. Anything
    # else (Homebrew, or a build-cache path outside the pinned prefixes) fails.
    if otool -L "$lib" | grep -E '^[[:space:]]' \
        | grep -vE '/\.build-cache/native/(deps|sdl)/' \
        | grep -qE '/opt/homebrew|/usr/local/opt/|\.build-cache'; then
      otool -L "$lib" >&2
      die "release engine links a non-system, non-pinned path (see above)"
    fi
  done
  info "release: no Homebrew/build-cache paths in $(basename "$LIB")"
else
  otool -L "$LIB" | grep -E '/opt/homebrew|/usr/local/opt/' && \
    info "debug: Homebrew paths present (dev only; never ship)" || true
fi

info "done"
printf '\n'
printf '  library : %s\n' "$LIB"
printf '  smoke   : %s\n' "$SMOKE"
printf '\nRun against a USB device (no external adb server running):\n'
printf '  %s --server %s --serial <adb-serial> --duration 30\n' "$SMOKE" "$SERVER"
