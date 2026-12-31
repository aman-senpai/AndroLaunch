#!/usr/bin/env bash
#
# Builds the in-process adb library used by AndroLaunch.
#
# Fetches the pinned nmeum/android-tools source (AOSP adb), verifies checksums,
# applies the embedding patch, and builds `libandro_adb.dylib` plus the
# development smoke harness under .build-cache/native/.
#
# Dependencies: static abseil + protobuf from the pinned prefix built by
# native/deps/scripts/build-adb-deps.sh (never Homebrew dylibs). The library
# is built per arch (arm64 + x86_64) and lipo-merged universal; the smoke
# harness is host-arch only.
#
# Usage: native/adb/scripts/build.sh [--clean] [--no-smoke]
#                                   [--arch arm64|x86_64|all] [--host-only]
#
# Environment:
#   ANDROLAUNCH_NATIVE_CACHE     Build cache root (default .build-cache/native)
#   ANDROLAUNCH_ADB_DEPS_PREFIX  Override the pinned deps prefix for the host
#                                arch (must not be Homebrew). Default:
#                                .build-cache/native/deps/adb/<arch>/install.
#   ANDROLAUNCH_BUILD_MODE       release | debug (default debug). Release
#                                requires the universal merge and the static
#                                deps prefix.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODULE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ROOT="$(cd "$MODULE_DIR/../.." && pwd)"
DEPS_COMMON="$ROOT/native/deps/scripts/common.sh"
# shellcheck source=/dev/null
. "$DEPS_COMMON"

CACHE="${ANDROLAUNCH_NATIVE_CACHE:-$ROOT/.build-cache/native}"
SRC="$CACHE/src/android-tools"
BUILD_ROOT="$CACHE/build/adb"
DOWNLOADS="$CACHE/downloads"
SMOKE=1
CLEAN=0
ARCHES="all"
MODE="${ANDROLAUNCH_BUILD_MODE:-debug}"
HOST="$(host_arch)"

while [ $# -gt 0 ]; do
  case "$1" in
    --clean) CLEAN=1; shift ;;
    --no-smoke) SMOKE=0; shift ;;
    --arch) ARCHES="$2"; shift 2 ;;
    --host-only) ARCHES="$HOST"; shift ;;
    -h|--help) sed -n '2,35p' "$0"; exit 0 ;;
    *) die "usage: $0 [--clean] [--no-smoke] [--arch <arch>|--host-only]" ;;
  esac
done

# shellcheck source=/dev/null
. "$MODULE_DIR/pins.env"

for tool in curl tar xz cmake ninja pkg-config shasum awk; do
  command -v "$tool" >/dev/null 2>&1 || die "missing required tool: $tool"
done
command -v rustup >/dev/null 2>&1 || die "rustup not found (curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh)"

ensure_source() {
  mkdir -p "$DOWNLOADS"
  download "$ADB_TARBALL_URL" "$DOWNLOADS/android-tools-$ADB_UPSTREAM_VERSION.tar.xz"
  download "$ADB_VENDOR_TARBALL_URL" "$DOWNLOADS/android-tools-$ADB_UPSTREAM_VERSION-vendor.tar.xz"
  verify_sha256 "$DOWNLOADS/android-tools-$ADB_UPSTREAM_VERSION.tar.xz" "$ADB_TARBALL_SHA256"
  verify_sha256 "$DOWNLOADS/android-tools-$ADB_UPSTREAM_VERSION-vendor.tar.xz" "$ADB_VENDOR_TARBALL_SHA256"

  if [ ! -f "$SRC/.andro_launch_source" ]; then
    step "Extracting android-tools $ADB_UPSTREAM_VERSION"
    rm -rf "$SRC"
    mkdir -p "$SRC"
    tar -xJf "$DOWNLOADS/android-tools-$ADB_UPSTREAM_VERSION.tar.xz" \
      -C "$SRC" --strip-components=1
    tar -xJf "$DOWNLOADS/android-tools-$ADB_UPSTREAM_VERSION-vendor.tar.xz" -C "$SRC"
    : >"$SRC/.andro_launch_source"

    step "Applying embedding patches"
    for patch_file in "$MODULE_DIR"/patches/*.patch; do
      info "applying $(basename "$patch_file")"
      patch -p1 --forward --batch -d "$SRC" <"$patch_file"
    done
  else
    info "source already extracted: $SRC"
  fi
}

# adb's libziparchive headers include gtest/gtest_prod.h solely for FRIEND_TEST.
prepare_build_includes() {
  local include_dir="$CACHE/include"
  mkdir -p "$include_dir/gtest"
  if [ ! -f "$include_dir/gtest/gtest_prod.h" ]; then
    cat >"$include_dir/gtest/gtest_prod.h" <<'EOF'
#ifndef GOOGLETEST_INCLUDE_GTEST_GTEST_PROD_H_
#define GOOGLETEST_INCLUDE_GTEST_GTEST_PROD_H_
#define FRIEND_TEST(test_case_name, test_name) \
  friend class test_case_name##_##test_name##_Test
#endif
EOF
  fi
  printf '%s\n' "$include_dir"
}

# Rust toolchain for one arch: stable-<os>-apple-darwin. Auto-installs the
# non-host toolchain so universal builds work on a single Mac.
rustc_for() {
  local arch="$1"
  local rust_arch=aarch64
  [ "$arch" = x86_64 ] && rust_arch=x86_64
  local toolchain="stable-$rust_arch-apple-darwin"
  local candidate="$HOME/.rustup/toolchains/$toolchain/bin/rustc"
  if [ -x "/usr/local/bin/rustc" ] && [ "$arch" = "$HOST" ]; then :; fi
  if [ -x "$candidate" ]; then
    printf '%s\n' "$candidate"
    return 0
  fi
  step "Installing Rust toolchain $toolchain (needed for $arch slice)"
  rustup toolchain install "$toolchain" --profile minimal --force-non-host >&2 \
    || die "rustup toolchain install $toolchain failed (manual: rustup toolchain install $toolchain --force-non-host)"
  [ -x "$candidate" ] || die "Rust toolchain $toolchain not found after install"
  printf '%s\n' "$candidate"
}

prepare_compiler_wrappers() {
  local arch="$1" wrapper_dir="$CACHE/toolchains-$arch"
  mkdir -p "$wrapper_dir"
  cat >"$wrapper_dir/cc-launcher" <<EOF
#!/bin/sh
compiler="\$1"
shift
exec "\$compiler" -arch $arch -I"$SRC/vendor/boringssl/include" "\$@"
EOF
  cat >"$wrapper_dir/cxx-launcher" <<EOF
#!/bin/sh
compiler="\$1"
shift
exec "\$compiler" -arch $arch -I"$SRC/vendor/boringssl/include" "\$@"
EOF
  chmod +x "$wrapper_dir/cc-launcher" "$wrapper_dir/cxx-launcher"
  printf '%s\n' "$wrapper_dir"
}

configure_build() {
  local arch="$1" build_dir="$2"
  local deps_prefix="$3"
  local extra_include
  extra_include="$(prepare_build_includes)"
  local wrappers
  wrappers="$(prepare_compiler_wrappers "$arch")"
  local rustc_bin
  rustc_bin="$(rustc_for "$arch")"
  local toolchain="stable-$([ "$arch" = arm64 ] && printf '%s' aarch64 || printf '%s' x86_64)-apple-darwin"
  local args=(
    -S "$SRC"
    -B "$build_dir"
    -G Ninja
    -DCMAKE_BUILD_TYPE=Release
    -DCMAKE_OSX_ARCHITECTURES="$arch"
    -DANDROID_TOOLS_SOURCE_DIR="$SRC"
    -DANDRO_ADB_SOURCE_DIR="$MODULE_DIR"
    -DCMAKE_C_COMPILER=/usr/bin/cc
    -DCMAKE_CXX_COMPILER=/usr/bin/c++
    -DCMAKE_C_COMPILER_LAUNCHER="$wrappers/cc-launcher"
    -DCMAKE_CXX_COMPILER_LAUNCHER="$wrappers/cxx-launcher"
    "-DANDROID_TOOLS_ADB_ENABLE_MDNS=${ANDROLAUNCH_ADB_MDNS:-1}"
    -DANDROID_TOOLS_USE_BUNDLED_CORROSION=ON
    "-DRUSTC_EXECUTABLE=$rustc_bin"
    -DANDROID_TOOLS_USE_BUNDLED_FMT=ON
    -DANDROID_TOOLS_USE_BUNDLED_LIBUSB=ON
    "-DCMAKE_PREFIX_PATH=$deps_prefix"
    "-Dprotobuf_ROOT=$deps_prefix"
    "-Dabsl_ROOT=$deps_prefix"
    "-DCMAKE_FIND_ROOT_PATH=$deps_prefix"
    "-DBUILD_SHARED_LIBS=OFF"
    "-DCMAKE_C_FLAGS=-I$SRC/vendor/boringssl/include -I$extra_include -arch $arch -mmacosx-version-min=$ANDROLAUNCH_MACOS_DEPLOYMENT_TARGET"
    "-DCMAKE_CXX_FLAGS=-I$SRC/vendor/boringssl/include -I$extra_include -arch $arch -mmacosx-version-min=$ANDROLAUNCH_MACOS_DEPLOYMENT_TARGET"
    "-DCMAKE_SHARED_LINKER_FLAGS=-arch $arch -mmacosx-version-min=$ANDROLAUNCH_MACOS_DEPLOYMENT_TARGET"
    "-DCMAKE_EXE_LINKER_FLAGS=-arch $arch -mmacosx-version-min=$ANDROLAUNCH_MACOS_DEPLOYMENT_TARGET"
    "-DCMAKE_INSTALL_RPATH=@loader_path"
  )
  step "Configuring in-process adb ($arch, deps $deps_prefix)"
  CARGO_HOME="$CACHE/cargo" RUSTC="$rustc_bin" RUSTUP_TOOLCHAIN="$toolchain" CARGO_NET_OFFLINE=true \
    cmake "${args[@]}" >&2
}

build_one() {
  local arch="$1"
  validate_arch "$arch"
  local build_dir="$BUILD_ROOT/$arch"
  local deps_prefix="${ANDROLAUNCH_ADB_DEPS_PREFIX:-$ROOT/.build-cache/native/deps/adb/$arch/install}"
  case "$deps_prefix" in
    /opt/homebrew*|/usr/local/opt/*) die "refusing Homebrew deps prefix: $deps_prefix" ;;
  esac
  if [ ! -d "$deps_prefix" ]; then
    info "building pinned static adb deps ($arch)"
    "$ROOT/native/deps/scripts/build-adb-deps.sh" --arch "$arch" >/dev/null
  fi
  [ -d "$deps_prefix" ] || die "pinned adb deps prefix missing: $deps_prefix"

  if [ "$CLEAN" = 1 ]; then rm -rf "$build_dir"; fi
  configure_build "$arch" "$build_dir" "$deps_prefix"

  step "Building in-process adb ($arch)"
  local targets=(andro_adb)
  [ "$SMOKE" = 1 ] && [ "$arch" = "$HOST" ] && targets+=(andro_adb_smoke)
  local rustc_bin
  rustc_bin="$(rustc_for "$arch")"
  CARGO_HOME="$CACHE/cargo" RUSTC="$rustc_bin" RUSTUP_TOOLCHAIN="stable-$([ "$arch" = arm64 ] && printf '%s' aarch64 || printf '%s' x86_64)-apple-darwin" CARGO_NET_OFFLINE=true \
    cmake --build "$build_dir" --target "${targets[@]}" -j"$(sysctl -n hw.ncpu 2>/dev/null || echo 4)" >&2

  local lib="$build_dir/vendor/libandro_adb.dylib"
  [ -f "$lib" ] || die "missing build output: $lib"
  if ! lipo -archs "$lib" | tr ' ' '\n' | grep -qx "$arch"; then
    die "libandro_adb ($arch) has wrong archs: $(lipo -archs "$lib")"
  fi
  info "archs: $(lipo -archs "$lib")"
  printf '%s\n' "$lib"
}

main() {
  ensure_source

  local out_dir="$BUILD_ROOT/vendor"
  mkdir -p "$out_dir"

  case "$ARCHES" in
    all)
      local lib_arm lib_x86
      lib_arm="$(build_one arm64)"
      lib_x86="$(build_one x86_64)"
      cp "$lib_arm" "$out_dir/libandro_adb-arm64.dylib"
      cp "$lib_x86" "$out_dir/libandro_adb-x86_64.dylib"
      lipo -create "$lib_arm" "$lib_x86" -output "$out_dir/libandro_adb.dylib"
      info "universal libandro_adb: $(lipo -archs "$out_dir/libandro_adb.dylib")"
      ;;
    arm64|x86_64)
      local lib
      lib="$(build_one "$ARCHES")"
      cp "$lib" "$out_dir/libandro_adb.dylib"
      cp "$lib" "$out_dir/libandro_adb-$ARCHES.dylib"
      ;;
    *) die "arch must be arm64, x86_64, all, or host" ;;
  esac

  step "Built"
  info "library: $out_dir/libandro_adb.dylib"
  info "headers: $MODULE_DIR/include/andro_adb.h"
  info "source:  $SRC (AOSP tag $AOSP_TAG, adb commit $AOSP_ADB_COMMIT)"

  if [ "$MODE" = "release" ]; then
    # `otool -L` prints one path header per architecture; headers are not
    # indented, so inspect only the indented dependency lines.
    if otool -L "$out_dir/libandro_adb.dylib" | grep -E '^[[:space:]]' \
        | grep -qE '/opt/homebrew|/usr/local/opt/|\.build-cache'; then
      otool -L "$out_dir/libandro_adb.dylib" >&2
      die "release adb links a non-system, non-pinned path"
    fi
    info "release: no Homebrew/build-cache paths in libandro_adb.dylib"
  fi
}

main "$@"
