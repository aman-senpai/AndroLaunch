#!/usr/bin/env bash
#
# build-adb-msys2.sh — build the in-process Windows adb from pinned sources.
#
# Runs inside MSYS2 UCRT64 (mingw-w64-ucrt-x86_64-* toolchain). Downloads the
# pinned nmeum/android-tools tarballs from native/adb/pins.env, verifies
# sha256, applies native/adb/patches/*.patch (embedded server thread, no
# external-server exec, shared `andro_adb` target), and stages:
#
#   andro_adb.dll, AdbWinApi.dll, AdbWinUsbApi.dll (+ import libs / .a)
#
# into --stage (default windows/native/win-x64). Fails closed: it NEVER falls
# back to a Google platform-tools adb.exe. See ../README.md for status: this
# is the Windows port of the verified macOS pipeline and must run green on
# MSYS2 before any Windows release.
#
# Usage:
#   windows/native/scripts/build-adb-msys2.sh [--clean] [--stage <dir>]
#
# Environment:
#   ANDROLAUNCH_ADB_DEPS_PREFIX  Optional static protobuf/abseil prefix.
#                                Release builds MUST set this so the DLL does
#                                not link distro protobuf/abseil DLLs.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WINDOWS_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
ROOT="$(cd "$WINDOWS_DIR/.." && pwd)"
MODULE_DIR="$ROOT/native/adb"

CLEAN=0
STAGE="$WINDOWS_DIR/native/win-x64"
while [ $# -gt 0 ]; do
    case "$1" in
        --clean) CLEAN=1 ;;
        --stage) STAGE="$2"; shift ;;
        *) echo "usage: $0 [--clean] [--stage <dir>]" >&2; exit 2 ;;
    esac
    shift
done

case "$(uname -o 2>/dev/null)" in
    MSYS*|MINGW*|UCRT*) ;;
    *) echo "error: run inside MSYS2 (UCRT64). This machine's shell: $(uname -s)" >&2; exit 1 ;;
esac

# shellcheck source=/dev/null
. "$MODULE_DIR/pins.env"
: "${ADB_TARBALL_URL:?pins.env must define ADB_TARBALL_URL}"
: "${ADB_VENDOR_TARBALL_URL:?pins.env must define ADB_VENDOR_TARBALL_URL}"

CACHE="$ROOT/.build-cache/native/win-adb"
SRC="$CACHE/src/android-tools"
BUILD="$CACHE/build/adb"
DOWNLOADS="$CACHE/downloads"

say() { printf '\n==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

for tool in curl tar xz cmake ninja pkg-config patch gcc; do
    command -v "$tool" >/dev/null 2>&1 || die "required tool not found on PATH: $tool"
done

verify_sha256() {
    local file="$1" expected="$2" actual
    actual="$(sha256sum "$file" | awk '{print $1}')"
    [ "$actual" = "$expected" ] || die "sha256 mismatch for $(basename "$file"): $actual != $expected"
    say "sha256 ok: $(basename "$file")"
}

download() {
    local url="$1" destination="$2"
    mkdir -p "$(dirname "$destination")"
    [ -s "$destination" ] && return 0
    say "downloading $(basename "$destination")"
    curl --fail --location --silent --show-error --retry 3 --retry-all-errors \
        --connect-timeout 20 --output "$destination" "$url"
}

mkdir -p "$DOWNLOADS"
download "$ADB_TARBALL_URL" "$DOWNLOADS/android-tools-$ADB_UPSTREAM_VERSION.tar.xz"
download "$ADB_VENDOR_TARBALL_URL" "$DOWNLOADS/android-tools-$ADB_UPSTREAM_VERSION-vendor.tar.xz"
verify_sha256 "$DOWNLOADS/android-tools-$ADB_UPSTREAM_VERSION.tar.xz" "$ADB_TARBALL_SHA256"
verify_sha256 "$DOWNLOADS/android-tools-$ADB_UPSTREAM_VERSION-vendor.tar.xz" "$ADB_VENDOR_TARBALL_SHA256"

say "extracting android-tools $ADB_UPSTREAM_VERSION (AOSP $AOSP_TAG, adb $AOSP_ADB_COMMIT)"
rm -rf "$SRC"
mkdir -p "$SRC"
tar -xJf "$DOWNLOADS/android-tools-$ADB_UPSTREAM_VERSION.tar.xz" -C "$SRC" --strip-components=1
tar -xJf "$DOWNLOADS/android-tools-$ADB_UPSTREAM_VERSION-vendor.tar.xz" -C "$SRC"

say "applying embedding patches (native/adb/patches)"
for patch_file in "$MODULE_DIR"/patches/*.patch; do
    say "patching $(basename "$patch_file")"
    patch --forward --batch -p1 -d "$SRC" <"$patch_file"
done

# libziparchive needs gtest/gtest_prod.h only for FRIEND_TEST; stub it when
# googletest headers are absent (same trick as native/adb/scripts/build.sh).
mkdir -p "$CACHE/include/gtest"
if [ ! -f "$CACHE/include/gtest/gtest_prod.h" ]; then
    cat >"$CACHE/include/gtest/gtest_prod.h" <<'EOF'
#ifndef GOOGLETEST_INCLUDE_GTEST_GTEST_PROD_H_
#define GOOGLETEST_INCLUDE_GTEST_GTEST_PROD_H_
#define FRIEND_TEST(test_case_name, test_name) \
  friend class test_case_name##_##test_name##_Test
#endif
EOF
fi

CMAKE_ARGS=(
    -S "$SRC" -B "$BUILD" -G Ninja
    -DCMAKE_BUILD_TYPE=Release
    -DCMAKE_INSTALL_PREFIX="$CACHE/install"
    -DCMAKE_C_FLAGS="-I$CACHE/include"
    -DCMAKE_CXX_FLAGS="-I$CACHE/include"
    -DANDROID_TOOLS_ADB_ENABLE_MDNS=OFF
)
if [ -n "${ANDROLAUNCH_ADB_DEPS_PREFIX:-}" ]; then
    CMAKE_ARGS+=(-DCMAKE_PREFIX_PATH="$ANDROLAUNCH_ADB_DEPS_PREFIX")
else
    say "warning: ANDROLAUNCH_ADB_DEPS_PREFIX unset — dev build links distro protobuf/abseil. Release builds must set it."
fi

say "cmake configure (MSYS2 UCRT64)"
cmake "${CMAKE_ARGS[@]}"

say "building andro_adb + AdbWinApi/AdbWinUsbApi"
cmake --build "$BUILD" --parallel

say "staging DLLs into $STAGE"
mkdir -p "$STAGE"
found=0
for dll in andro_adb.dll AdbWinApi.dll AdbWinUsbApi.dll; do
    hit="$(find "$BUILD" "$CACHE/install" -name "$dll" 2>/dev/null | head -1)"
    if [ -n "$hit" ]; then cp -f "$hit" "$STAGE/"
    else echo "  (not found in build output: $dll)" >&2; fi
done
for dll in "$STAGE"/andro_adb.dll "$STAGE"/AdbWinApi.dll "$STAGE"/AdbWinUsbApi.dll; do
    if [ -f "$dll" ]; then found=$((found + 1)); fi
done
[ "$found" -eq 3 ] || die "expected andro_adb.dll + AdbWinApi.dll + AdbWinUsbApi.dll staged in $STAGE; got $found — check CMake target names after upstream changes"

say "done: in-process adb staged in $STAGE (no adb.exe is staged or executed)"
