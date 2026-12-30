#!/usr/bin/env bash
#
# build-adb-deps.sh — static abseil + protobuf for the in-process adb library.
#
# The shipped libandro_adb.dylib must not link Homebrew dylibs. This script
# builds pinned static abseil and protobuf (pins: native/adb/pins.env) once
# per architecture into .build-cache/native/deps/adb/<arch>/install, so
# native/adb/scripts/build.sh can pass -DCMAKE_PREFIX_PATH=<that prefix>
# and produce a self-contained, universal dylib. Debug builds reuse the same
# pinned prefix; there is no Homebrew fallback.
#
# Usage:
#   native/deps/scripts/build-adb-deps.sh [--arch arm64|x86_64|all] [--clean]
#
# With --arch <a>, stdout's last line is that arch's prefix. With --arch all
# (default), stdout is silent and both prefixes are built.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$SCRIPT_DIR/common.sh"

REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
# shellcheck source=/dev/null
. "$REPO_ROOT/native/adb/pins.env"

CACHE="$REPO_ROOT/.build-cache/native/deps/adb"
DOWNLOADS="$CACHE/downloads"
ARCHES="all"
CLEAN=0

while [ $# -gt 0 ]; do
  case "$1" in
    --arch) ARCHES="$2"; shift 2 ;;
    --clean) CLEAN=1; shift ;;
    -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

for tool in cmake ninja curl tar shasum; do
  command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool (brew install cmake ninja)"
done

build_one() {
  local arch="$1"
  validate_arch "$arch"
  local prefix="$CACHE/$arch/install"
  local stamp="$CACHE/$arch/.stamp"
  local want="$ABSEIL_VERSION/$PROTOBUF_VERSION/$BROTLI_VERSION/$LZ4_VERSION/$ZSTD_VERSION/$PCRE2_VERSION/$ABSEIL_TARBALL_SHA256/$PROTOBUF_TARBALL_SHA256/$BROTLI_TARBALL_SHA256/$LZ4_TARBALL_SHA256/$ZSTD_TARBALL_SHA256/$PCRE2_TARBALL_SHA256/$ANDROLAUNCH_MACOS_DEPLOYMENT_TARGET"
  if [ "$CLEAN" = 1 ]; then rm -rf "$CACHE/$arch"; fi
  if [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$want" ]; then
    info "adb deps ($arch) already built: $prefix"
    [ "$ARCHES" != "all" ] && printf '%s\n' "$prefix"
    return 0
  fi
  local abseil_tar="$DOWNLOADS/abseil.tar.gz"
  local protobuf_tar="$DOWNLOADS/protobuf.tar.gz"
  local brotli_tar="$DOWNLOADS/brotli.tar.gz"
  local lz4_tar="$DOWNLOADS/lz4.tar.gz"
  local zstd_tar="$DOWNLOADS/zstd.tar.gz"
  local pcre2_tar="$DOWNLOADS/pcre2.tar.bz2"
  download_verified "$ABSEIL_TARBALL_URL" "$abseil_tar" "$ABSEIL_TARBALL_SHA256"
  download_verified "$PROTOBUF_TARBALL_URL" "$protobuf_tar" "$PROTOBUF_TARBALL_SHA256"
  download_verified "$BROTLI_TARBALL_URL" "$brotli_tar" "$BROTLI_TARBALL_SHA256"
  download_verified "$LZ4_TARBALL_URL" "$lz4_tar" "$LZ4_TARBALL_SHA256"
  download_verified "$ZSTD_TARBALL_URL" "$zstd_tar" "$ZSTD_TARBALL_SHA256"
  download_verified "$PCRE2_TARBALL_URL" "$pcre2_tar" "$PCRE2_TARBALL_SHA256"

  local src="$CACHE/$arch/src"
  rm -rf "$src"; mkdir -p "$src"
  tar -xzf "$abseil_tar" -C "$src" --strip-components=1
  mkdir -p "$src/protobuf"
  tar -xzf "$protobuf_tar" -C "$src/protobuf" --strip-components=1
  mkdir -p "$CACHE/$arch/extra-src"
  tar -xzf "$brotli_tar" -C "$CACHE/$arch/extra-src" --strip-components=1
  mv "$CACHE/$arch/extra-src" "$CACHE/$arch/brotli-src"
  mkdir -p "$CACHE/$arch/extra-src"
  tar -xzf "$lz4_tar" -C "$CACHE/$arch/extra-src" --strip-components=1
  mv "$CACHE/$arch/extra-src" "$CACHE/$arch/lz4-src"
  mkdir -p "$CACHE/$arch/extra-src"
  tar -xzf "$zstd_tar" -C "$CACHE/$arch/extra-src" --strip-components=1
  mv "$CACHE/$arch/extra-src" "$CACHE/$arch/zstd-src"
  mkdir -p "$CACHE/$arch/extra-src"
  tar -xjf "$pcre2_tar" -C "$CACHE/$arch/extra-src" --strip-components=1
  mv "$CACHE/$arch/extra-src" "$CACHE/$arch/pcre2-src"
  for item in brotli lz4 zstd; do
    local item_src="$CACHE/$arch/$item-src"
    if [ "$item" = lz4 ]; then item_src="$CACHE/$arch/lz4-src/build/cmake"; fi
    if [ "$item" = zstd ]; then item_src="$CACHE/$arch/zstd-src/build/cmake"; fi
    if [ "$item" = zstd ]; then
      cmake -S "$item_src" -B "$CACHE/$arch/build-$item" -G Ninja \
        -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES="$arch" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$ANDROLAUNCH_MACOS_DEPLOYMENT_TARGET" \
        -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
        -DBUILD_SHARED_LIBS=OFF -DZSTD_BUILD_SHARED=OFF -DZSTD_BUILD_STATIC=ON \
        -DZSTD_PROGRAMS_LINK_SHARED=OFF -DCMAKE_BUILD_TESTING=OFF >&2
    else
      cmake -S "$item_src" -B "$CACHE/$arch/build-$item" -G Ninja \
        -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES="$arch" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$ANDROLAUNCH_MACOS_DEPLOYMENT_TARGET" \
        -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
        -DBUILD_SHARED_LIBS=OFF -DCMAKE_BUILD_TESTING=OFF >&2
    fi
    cmake --build "$CACHE/$arch/build-$item" --parallel "$(sysctl -n hw.ncpu 2>/dev/null || echo 4)" >&2
    cmake --install "$CACHE/$arch/build-$item" >&2
  done
  (cd "$CACHE/$arch/pcre2-src" && ./configure --prefix="$prefix" --enable-pcre2-8 --disable-shared --enable-static \
    CFLAGS="-arch $arch -mmacosx-version-min=$ANDROLAUNCH_MACOS_DEPLOYMENT_TARGET" \
    CXXFLAGS="-arch $arch -mmacosx-version-min=$ANDROLAUNCH_MACOS_DEPLOYMENT_TARGET" \
    LDFLAGS="-arch $arch" >/dev/null && make -j"$(sysctl -n hw.ncpu 2>/dev/null || echo 4)" >/dev/null \
    && make install >/dev/null)

  local abseil_build="$CACHE/$arch/build-abseil"
  patch -p1 --batch --forward -d "$src" -i "$REPO_ROOT/native/deps/patches/001-abseil-single-arch-crypto.patch" >&2
  local abseil_cpu_flag=
  if [ "$arch" = x86_64 ]; then abseil_cpu_flag=-msse4.1; fi
  cmake -S "$src" -B "$abseil_build" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES="$arch" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$ANDROLAUNCH_MACOS_DEPLOYMENT_TARGET" \
    -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
    "-DCMAKE_CXX_FLAGS=-std=c++20 -arch $arch $abseil_cpu_flag" \
    -DCMAKE_CXX_STANDARD=20 -DCMAKE_CXX_STANDARD_REQUIRED=ON \
    -DCMAKE_C_STANDARD=17 -DBUILD_SHARED_LIBS=OFF -DABSL_BUILD_TESTING=OFF \
    -DABSL_BUILD_GOOGLETEST=OFF -Dprotobuf_BUILD_TESTS=OFF >&2
  cmake --build "$abseil_build" --parallel "$(sysctl -n hw.ncpu 2>/dev/null || echo 4)" >&2
  cmake --install "$abseil_build" >&2

  local protobuf_build="$CACHE/$arch/build-protobuf"
  cmake -S "$src/protobuf" -B "$protobuf_build" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES="$arch" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$ANDROLAUNCH_MACOS_DEPLOYMENT_TARGET" \
    -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
    "-DCMAKE_CXX_FLAGS=-std=c++20 -arch $arch" -DCMAKE_CXX_STANDARD=20 -DCMAKE_CXX_STANDARD_REQUIRED=ON \
    -DCMAKE_C_STANDARD=17 -DBUILD_SHARED_LIBS=OFF -Dprotobuf_ABSL_PROVIDER=package \
    "-DCMAKE_PREFIX_PATH=$prefix" -Dprotobuf_BUILD_TESTS=OFF -Dprotobuf_BUILD_EXAMPLES=OFF \
    -Dprotobuf_BUILD_PROTOC_BINARIES=ON -Dprotobuf_INSTALL=ON >&2
  cmake --build "$protobuf_build" --parallel "$(sysctl -n hw.ncpu 2>/dev/null || echo 4)" >&2
  cmake --install "$protobuf_build" >&2
  for f in "$prefix"/lib/*.dylib "$prefix"/lib/*.so; do
    [ -e "$f" ] && die "non-static library installed: $f (BUILD_SHARED_LIBS must be OFF)"
  done
  for library in libbrotlidec.a libbrotlienc.a libbrotlicommon.a liblz4.a libzstd.a libpcre2-8.a; do
    [ -f "$prefix/lib/$library" ] || die "static library missing: $library"
  done
  mkdir -p "$prefix/share/doc/abseil" "$prefix/share/doc/protobuf"
  cp "$src/LICENSE" "$prefix/share/doc/abseil/" 2>/dev/null || true
  cp "$src/protobuf/LICENSE" "$prefix/share/doc/protobuf/" 2>/dev/null || true
  printf '%s\n' "$want" > "$stamp"
  info "adb deps ($arch): $prefix"
  [ "$ARCHES" != "all" ] && printf '%s\n' "$prefix"
  return 0
}

if [ "$ARCHES" = "all" ]; then
  build_one arm64
  build_one x86_64
else
  build_one "$ARCHES"
fi
