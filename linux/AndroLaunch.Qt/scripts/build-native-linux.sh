#!/usr/bin/env bash
#
# build-native-linux.sh — build the in-process native libs on Linux.
#
# Mirrors the verified macOS pipeline (native/adb/scripts/build.sh and
# native/engine/scripts/build.sh) on Ubuntu 22.04 (glibc 2.35 floor):
#   1. adb: download + verify pinned nmeum/android-tools tarballs from
#      native/adb/pins.env, apply native/adb/patches/*.patch, build
#      libandro_adb.so (ANDRO_LAUNCH embedded server target);
#   2. engine: download + verify pinned scrcpy tarball from
#      native/engine/pins.env, apply native/engine/patches/000*.patch,
#      stage native/engine/{include,src} as app/engine, meson setup
#      -Dstatic=false -Dusb=false -Dv4l2=false -Dengine_lib=true, ninja;
#   3. stage libandro_mirror.so + libandro_adb.so + scrcpy-server into
#      linux/AndroLaunch.Qt/native/linux-x64.
#
# Fail-closed: no adb/scrcpy executable is ever downloaded, built for
# shipping, or staged. NOT RUN in this round — see ../README.md status.
#
# Required packages (container): curl tar xz cmake ninja pkg-config patch
#   meson python3 protobuf (static prefix preferred via
#   ANDROLAUNCH_ADB_DEPS_PREFIX) libusb-1.0-dev libsdl3-dev libav{device,codec,format,util,swscale,swresample}-dev
#
# Usage: scripts/build-native-linux.sh [--clean] [--server <jar>]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
QT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ROOT="$(cd "$QT_DIR/../.." && pwd)"
STAGE="${STAGE:-$QT_DIR/native/linux-x64}"

CLEAN=0
SERVER=""
while [ $# -gt 0 ]; do
    case "$1" in
        --clean) CLEAN=1 ;;
        --server) SERVER="$2"; shift ;;
        *) echo "usage: $0 [--clean] [--server <jar>]" >&2; exit 2 ;;
    esac
    shift
done

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
say() { printf '\n==> %s\n' "$*"; }
# shellcheck source=/dev/null
. "$ROOT/native/adb/pins.env"
ADB_UPSTREAM_VERSION="$ADB_UPSTREAM_VERSION"
ADB_TARBALL_URL="$ADB_TARBALL_URL"
ADB_TARBALL_SHA256="$ADB_TARBALL_SHA256"
ADB_VENDOR_TARBALL_URL="$ADB_VENDOR_TARBALL_URL"
ADB_VENDOR_TARBALL_SHA256="$ADB_VENDOR_TARBALL_SHA256"
# shellcheck source=/dev/null
. "$ROOT/native/engine/pins.env"
: "${SCRCPY_VERSION:?pins.env must define SCRCPY_VERSION}"
: "${SCRCPY_TARBALL_SHA256:?pins.env must define SCRCPY_TARBALL_SHA256}"
: "${SCRCPY_SERVER_SHA256:?pins.env must define SCRCPY_SERVER_SHA256}"

CACHE="$ROOT/.build-cache/native/linux"
mkdir -p "$CACHE/downloads" "$STAGE"

download() {
    local url="$1" destination="$2"
    [ -s "$destination" ] && return 0
    say "downloading $(basename "$destination")"
    curl --fail --location --silent --show-error --retry 3 --retry-all-errors \
        --connect-timeout 20 --output "$destination" "$url"
}
verify() {
    local file="$1" expected="$2"
    printf '%s  %s\n' "$expected" "$file" | sha256sum -c - >/dev/null \
        || die "sha256 mismatch for $(basename "$file")"
    say "sha256 ok: $(basename "$file")"
}

for tool in curl tar xz cmake ninja meson patch sha256sum; do
    command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool"
done

# ---- 1. adb -------------------------------------------------------------
ADB_SRC="$CACHE/src/android-tools"
ADB_BUILD="$CACHE/build/adb"
download "$ADB_TARBALL_URL" "$CACHE/downloads/android-tools-$ADB_UPSTREAM_VERSION.tar.xz"
download "$ADB_VENDOR_TARBALL_URL" "$CACHE/downloads/android-tools-$ADB_UPSTREAM_VERSION-vendor.tar.xz"
verify "$CACHE/downloads/android-tools-$ADB_UPSTREAM_VERSION.tar.xz" "$ADB_TARBALL_SHA256"
verify "$CACHE/downloads/android-tools-$ADB_UPSTREAM_VERSION-vendor.tar.xz" "$ADB_VENDOR_TARBALL_SHA256"

say "extracting android-tools $ADB_UPSTREAM_VERSION"
rm -rf "$ADB_SRC"; mkdir -p "$ADB_SRC"
tar -xJf "$CACHE/downloads/android-tools-$ADB_UPSTREAM_VERSION.tar.xz" -C "$ADB_SRC" --strip-components=1
tar -xJf "$CACHE/downloads/android-tools-$ADB_UPSTREAM_VERSION-vendor.tar.xz" -C "$ADB_SRC"

say "applying native/adb patches"
for patch_file in "$ROOT/native/adb/patches"/*.patch; do
    say "patching $(basename "$patch_file")"
    patch --forward --batch -p1 -d "$ADB_SRC" <"$patch_file"
done

mkdir -p "$CACHE/include/gtest"
cat >"$CACHE/include/gtest/gtest_prod.h" <<'EOF'
#ifndef GOOGLETEST_INCLUDE_GTEST_GTEST_PROD_H_
#define GOOGLETEST_INCLUDE_GTEST_GTEST_PROD_H_
#define FRIEND_TEST(test_case_name, test_name) \
  friend class test_case_name##_##test_name##_Test
#endif
EOF

CMAKE_ARGS=(-S "$ADB_SRC" -B "$ADB_BUILD" -G Ninja
    -DCMAKE_BUILD_TYPE=Release
    -DCMAKE_INSTALL_PREFIX="$CACHE/install"
    "-DCMAKE_C_FLAGS=-I$CACHE/include"
    "-DCMAKE_CXX_FLAGS=-I$CACHE/include"
    -DANDROID_TOOLS_ADB_ENABLE_MDNS=ON)
if [ -n "${ANDROLAUNCH_ADB_DEPS_PREFIX:-}" ]; then
    CMAKE_ARGS+=("-DCMAKE_PREFIX_PATH=$ANDROLAUNCH_ADB_DEPS_PREFIX")
else
    say "warning: ANDROLAUNCH_ADB_DEPS_PREFIX unset — dev build links distro protobuf/abseil; release needs the static prefix."
fi

say "cmake configure (adb)"
cmake "${CMAKE_ARGS[@]}"
say "building libandro_adb.so"
cmake --build "$ADB_BUILD" --parallel

for lib in "$ADB_BUILD/libandro_adb.so" "$ADB_BUILD/install/lib/libandro_adb.so"; do
    if [ -f "$lib" ]; then cp -f "$lib" "$STAGE/libandro_adb.so"; break; fi
done
[ -f "$STAGE/libandro_adb.so" ] || die "libandro_adb.so not produced; check CMake target names"

# ---- 2. engine ----------------------------------------------------------
if [ -z "$SERVER" ]; then
    for cand in "$STAGE/scrcpy-server" "$ROOT/.build-cache/bundled-tools/tools/scrcpy-server"; do
        [ -f "$cand" ] && SERVER="$cand" && break
    done
fi
[ -n "$SERVER" ] || die "pass --server <scrcpy-server jar> (sha256-verified, never the release page)"
printf '%s  %s\n' "$SCRCPY_SERVER_SHA256" "$SERVER" | sha256sum -c - >/dev/null \
    || die "scrcpy-server sha256 mismatch"
say "scrcpy-server verified: $SERVER"

ENG_SRC="$CACHE/scrcpy-$SCRCPY_VERSION"
ENG_BUILD="$CACHE/build/engine"
TARBALL="$CACHE/downloads/scrcpy-v$SCRCPY_VERSION.tar.gz"
if [ "$CLEAN" = 1 ]; then rm -rf "$ENG_SRC" "$ENG_BUILD"; fi
download "$SCRCPY_TARBALL_URL" "$TARBALL"
verify "$TARBALL" "$SCRCPY_TARBALL_SHA256"

rm -rf "$ENG_SRC"; mkdir -p "$ENG_SRC"
tar -xzf "$TARBALL" -C "$ENG_SRC" --strip-components=1

say "applying native/engine patches"
for patch_file in "$ROOT/native/engine/patches"/000*.patch; do
    say "patching $(basename "$patch_file")"
    patch --forward --batch -p1 -d "$ENG_SRC" <"$patch_file"
done

rm -rf "$ENG_SRC/app/engine"; mkdir -p "$ENG_SRC/app/engine"
cp -R "$ROOT/native/engine/include" "$ENG_SRC/app/engine/include"
cp -R "$ROOT/native/engine/src" "$ENG_SRC/app/engine/src"

say "meson configure (engine)"
rm -rf "$ENG_BUILD"
meson setup "$ENG_BUILD" "$ENG_SRC" \
    --buildtype=release \
    -Dcompile_server=false \
    -Dprebuilt_server="$SERVER" \
    -Dstatic=false \
    -Dusb=false \
    -Dv4l2=false \
    -Dengine_lib=true

say "building libandro_mirror.so"
ninja -C "$ENG_BUILD" app/libandro_mirror.so
[ -f "$ENG_BUILD/app/libandro_mirror.so" ] || die "libandro_mirror.so not produced"
cp -f "$ENG_BUILD/app/libandro_mirror.so" "$STAGE/libandro_mirror.so"
cp -f "$SERVER" "$STAGE/scrcpy-server"

say "done: native libs staged in $STAGE"
