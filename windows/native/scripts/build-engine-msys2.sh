#!/usr/bin/env bash
#
# build-engine-msys2.sh — build andro_mirror.dll from pinned sources (MSYS2).
#
# Pipeline (mirrors native/engine/scripts/build.sh, the verified macOS build):
#   1. download scrcpy-v<SCRCPY_VERSION>.tar.gz, verify sha256 from
#      native/engine/pins.env (never the scrcpy release page);
#   2. extract a clean tree, apply native/engine/patches/000*.patch in order;
#   3. stage native/engine/{include,src} as app/engine inside the fork;
#   4. meson setup -Dstatic=false -Dusb=false -Dv4l2=false -Dengine_lib=true
#      -Dcompile_server=false -Dprebuilt_server=<verified jar>;
#   5. ninja app/andro_mirror.dll and stage into --stage (default
#      windows/native/win-x64) together with the scrcpy-server jar;
#   6. import gate: the DLL must not reference fork/exec/posix_spawn/system
#      (objdump -p import table). There is no scrcpy.exe fallback.
#
# Requires windows/native/scripts/build-adb-msys2.sh to have run first (the
# engine's adb backend is the in-process library; this script does not build
# it). NOT RUN — see ../README.md status: this script must go green on MSYS2
# before any Windows release claims a working mirror.
#
# Usage:
#   windows/native/scripts/build-engine-msys2.sh [--clean] [--server <jar>]
#                                                  [--stage <dir>]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WINDOWS_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
ROOT="$(cd "$WINDOWS_DIR/.." && pwd)"
ENGINE_DIR="$ROOT/native/engine"

CLEAN=0
SERVER=""
STAGE="$WINDOWS_DIR/native/win-x64"
while [ $# -gt 0 ]; do
    case "$1" in
        --clean) CLEAN=1 ;;
        --server) SERVER="$2"; shift ;;
        --stage) STAGE="$2"; shift ;;
        *) echo "usage: $0 [--clean] [--server <jar>] [--stage <dir>]" >&2; exit 2 ;;
    esac
    shift
done

case "$(uname -o 2>/dev/null)" in
    MSYS*|MINGW*|UCRT*) ;;
    *) echo "error: run inside MSYS2 (UCRT64). This machine's shell: $(uname -s)" >&2; exit 1 ;;
esac

# shellcheck source=/dev/null
. "$ENGINE_DIR/pins.env"
: "${SCRCPY_VERSION:?pins.env must define SCRCPY_VERSION}"
: "${SCRCPY_TARBALL_URL:?pins.env must define SCRCPY_TARBALL_URL}"
: "${SCRCPY_TARBALL_SHA256:?pins.env must define SCRCPY_TARBALL_SHA256}"
: "${SCRCPY_SERVER_SHA256:?pins.env must define SCRCPY_SERVER_SHA256}"

CACHE="$ROOT/.build-cache/native/win-engine"
SRC="$CACHE/scrcpy-$SCRCPY_VERSION"
BUILD="$CACHE/build/engine"
TARBALL="$CACHE/scrcpy-v$SCRCPY_VERSION.tar.gz"

say() { printf '\n==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
sha256_of() { sha256sum "$1" | awk '{print $1}'; }

for tool in curl tar meson ninja objdump sha256sum patch; do
    command -v "$tool" >/dev/null 2>&1 || die "required tool not found on PATH: $tool"
done

ADB_HEADER="$ROOT/native/adb/include/andro_adb.h"
ADB_DLL="$STAGE/andro_adb.dll"
[ -f "$ADB_HEADER" ] || die "missing $ADB_HEADER"
[ -f "$ADB_DLL" ] || die "missing $ADB_DLL — build the in-process adb library first: windows/native/scripts/build-adb-msys2.sh"

# ---- scrcpy-server jar (sha256-verified; pushed by the engine via adb) ----
if [ -z "$SERVER" ]; then
    for cand in "$ROOT/.build-cache/bundled-tools/tools/scrcpy-server" \
                "$STAGE/scrcpy-server"; do
        if [ -f "$cand" ]; then SERVER="$cand"; break; fi
    done
fi
[ -n "$SERVER" ] && [ -f "$SERVER" ] \
    || die "no scrcpy-server jar found — pass --server <path>. The engine requires the pinned jar; it is never fetched from the scrcpy release page."
[ "$(sha256_of "$SERVER")" = "$SCRCPY_SERVER_SHA256" ] \
    || die "scrcpy-server sha256 mismatch: $(sha256_of "$SERVER") != $SCRCPY_SERVER_SHA256"
say "scrcpy-server verified: $SERVER"

# ---- pinned scrcpy source ----
mkdir -p "$CACHE"
if [ "$CLEAN" = 1 ]; then rm -rf "$SRC" "$BUILD"; fi
if [ ! -f "$TARBALL" ]; then
    say "downloading scrcpy $SCRCPY_VERSION"
    curl --fail --location --silent --show-error --retry 3 --retry-all-errors \
        --connect-timeout 20 --output "$TARBALL" "$SCRCPY_TARBALL_URL"
fi
[ "$(sha256_of "$TARBALL")" = "$SCRCPY_TARBALL_SHA256" ] || die "scrcpy tarball sha256 mismatch"
say "scrcpy $SCRCPY_VERSION tarball verified"

rm -rf "$SRC"
mkdir -p "$SRC"
tar -xzf "$TARBALL" -C "$SRC" --strip-components=1

say "applying patch series (native/engine/patches)"
for patch_file in "$ENGINE_DIR"/patches/000*.patch; do
    say "patching $(basename "$patch_file")"
    patch --forward --batch -p1 -d "$SRC" <"$patch_file"
done

say "staging native/engine sources as app/engine"
rm -rf "$SRC/app/engine"
mkdir -p "$SRC/app/engine"
cp -R "$ENGINE_DIR/include" "$SRC/app/engine/include"
cp -R "$ENGINE_DIR/src" "$SRC/app/engine/src"

say "meson configure (dynamic deps, usb/v4l2 off, engine library on)"
rm -rf "$BUILD"
meson setup "$BUILD" "$SRC" \
    --buildtype=release \
    -Dcompile_server=false \
    -Dprebuilt_server="$SERVER" \
    -Dstatic=false \
    -Dusb=false \
    -Dv4l2=false \
    -Dengine_lib=true

say "building andro_mirror.dll"
ninja -C "$BUILD" app/andro_mirror.dll

LIB="$BUILD/app/andro_mirror.dll"
[ -f "$LIB" ] || die "missing build output: $LIB"

say "import gate: engine must not reference process-spawning APIs"
if objdump -p "$LIB" | grep -E 'fork|execl|execv|posix_spawn|_spawn|system|popen' >/dev/null; then
    die "andro_mirror.dll imports a process-spawning symbol; the engine must stay subprocess-free"
fi

say "staging into $STAGE"
mkdir -p "$STAGE"
cp -f "$LIB" "$STAGE/"
cp -f "$SERVER" "$STAGE/scrcpy-server"

say "done: andro_mirror.dll + scrcpy-server staged in $STAGE (no scrcpy.exe exists)"
