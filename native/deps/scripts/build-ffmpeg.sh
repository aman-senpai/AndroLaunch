#!/usr/bin/env bash
#
# build-ffmpeg.sh — pinned LGPL-only FFmpeg (+ dav1d) for the mirror engine.
#
# FFmpeg is configured --disable-gpl --disable-version3 and built SHARED, so
# the shipped app links LGPL-2.1+ dylibs it can bundle under
# Contents/Frameworks (see scripts/embed-mirror-engine.sh). Homebrew's GPL
# FFmpeg is never linked. dav1d is built static and linked into libavcodec.
#
# Per-arch builds live in .build-cache/native/deps/ffmpeg/<arch>/install;
# the default (no --arch) lipo-merges them into the universal prefix
# .build-cache/native/deps/ffmpeg/install and prints that path on stdout.
#
# Usage:
#   native/deps/scripts/build-ffmpeg.sh [--arch arm64|x86_64] [--clean]
#
# Prerequisites on the build host: Xcode CLT, cmake, ninja, meson, nasm
# (optional; without nasm, asm is disabled and the build still succeeds),
# pkg-config. Cross-building x86_64 on arm64 uses clang -arch x86_64.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$SCRIPT_DIR/common.sh"

REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
# shellcheck source=/dev/null
. "$REPO_ROOT/native/engine/pins.env"

CACHE="$REPO_ROOT/.build-cache/native/deps/ffmpeg"
DOWNLOADS="$CACHE/downloads"
ARCHES="all"
CLEAN=0

while [ $# -gt 0 ]; do
  case "$1" in
    --arch) ARCHES="$2"; shift 2 ;;
    --clean) CLEAN=1; shift ;;
    -h|--help) sed -n '2,35p' "$0"; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

command -v pkg-config >/dev/null 2>&1 || die "pkg-config not found (brew install pkgconf)"
command -v meson >/dev/null 2>&1 || die "meson not found (brew install meson)"
command -v ninja >/dev/null 2>&1 || die "ninja not found (brew install ninja)"

HAVE_NASM=0
command -v nasm >/dev/null 2>&1 && HAVE_NASM=1

# --- dav1d (static) per arch -------------------------------------------------
build_dav1d() {
  local arch="$1"
  local prefix="$CACHE/dav1d-$arch/install"
  local stamp="$CACHE/dav1d-$arch/.stamp"
  local want="$DAV1D_TARBALL_SHA256/$arch/$ANDROLAUNCH_MACOS_DEPLOYMENT_TARGET"
  if [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$want" ]; then
    info "dav1d ($arch) already built: $prefix"
    printf '%s\n' "$prefix"
    return 0
  fi
  step "Building dav1d $DAV1D_VERSION static ($arch)"
  mkdir -p "$DOWNLOADS"
  local tar="$DOWNLOADS/dav1d.tar.xz"
  download "$DAV1D_TARBALL_URL" "$tar"
  verify_sha256 "$tar" "$DAV1D_TARBALL_SHA256"
  local src="$CACHE/dav1d-$arch/src"
  rm -rf "$src"; mkdir -p "$src"
  tar -xJf "$tar" -C "$src" --strip-components=1
  local wrappers="$CACHE/wrappers"
  write_cc_wrappers "$wrappers" "$arch"
  local asm=true
  [ "$HAVE_NASM" = 1 ] || asm=false
  local cross_file="$CACHE/dav1d-$arch/cross.txt"
  meson_cross_file "$cross_file" "$arch" "$wrappers" "$prefix"
  meson setup "$CACHE/dav1d-$arch/build" "$src" \
    --cross-file "$cross_file" \
    --buildtype=release \
    --prefix "$prefix" \
    --default-library=static \
    -Denable_asm="$asm" \
    -Denable_tools=false -Denable_tests=false -Denable_examples=false >&2
  ninja -C "$CACHE/dav1d-$arch/build" >&2
  meson install -C "$CACHE/dav1d-$arch/build" >&2
  printf '%s\n' "$want" > "$stamp"
  printf '%s\n' "$prefix"
}

# --- FFmpeg shared per arch --------------------------------------------------
build_ffmpeg() {
  local arch="$1"
  local prefix="$CACHE/$arch/install"
  local stamp="$CACHE/$arch/.stamp"
  local want="$FFMPEG_TARBALL_SHA256/$DAV1D_TARBALL_SHA256/$arch/$ANDROLAUNCH_MACOS_DEPLOYMENT_TARGET/$HAVE_NASM"
  if [ "$CLEAN" = 1 ]; then rm -rf "$CACHE/$arch"; fi
  if [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$want" ]; then
    info "ffmpeg ($arch) already built: $prefix"
    printf '%s\n' "$prefix"
    return 0
  fi
  step "Building FFmpeg $FFMPEG_VERSION LGPL shared ($arch)"
  mkdir -p "$DOWNLOADS"
  local tar="$DOWNLOADS/ffmpeg.tar.xz"
  download "$FFMPEG_TARBALL_URL" "$tar"
  verify_sha256 "$tar" "$FFMPEG_TARBALL_SHA256"
  local src="$CACHE/$arch/src"
  rm -rf "$src"; mkdir -p "$src"
  tar -xJf "$tar" -C "$src" --strip-components=1
  local dav1d_prefix
  dav1d_prefix="$(build_dav1d "$arch")"

  local wrappers="$CACHE/wrappers"
  write_cc_wrappers "$wrappers" "$arch"
  local ffmpeg_arch="$arch"
  [ "$arch" = "arm64" ] && ffmpeg_arch="aarch64"

  local log="$CACHE/$arch/configure.log"
  local config_args=(
    --prefix="$prefix"
    --arch="$ffmpeg_arch" --target-os=darwin
    --cc="$wrappers/cc-$arch" --cxx="$wrappers/cxx-$arch"
    --disable-gpl --disable-version3 --disable-nonfree
    --enable-shared --disable-static --enable-pic
    --disable-doc --disable-ffplay --disable-ffmpeg --disable-ffprobe
    --disable-network --disable-autodetect
    --enable-libdav1d
    --extra-cflags="-I$dav1d_prefix/include -arch $arch -mmacosx-version-min=$ANDROLAUNCH_MACOS_DEPLOYMENT_TARGET"
    --extra-cxxflags="-I$dav1d_prefix/include -arch $arch -mmacosx-version-min=$ANDROLAUNCH_MACOS_DEPLOYMENT_TARGET"
    --extra-ldflags="-L$dav1d_prefix/lib -arch $arch -mmacosx-version-min=$ANDROLAUNCH_MACOS_DEPLOYMENT_TARGET"
  )
  [ "$HAVE_NASM" = 1 ] || config_args+=(--disable-asm)
  printf 'configure %s\n' "${config_args[*]}" > "$CACHE/$arch/ffmpeg-config.txt"
  # Self-check the flags we are about to pass (guards future edits).
  grep -q -- '--disable-gpl' "$CACHE/$arch/ffmpeg-config.txt" \
    || die "FFmpeg flags missing --disable-gpl"
  grep -q -- '--disable-version3' "$CACHE/$arch/ffmpeg-config.txt" \
    || die "FFmpeg flags missing --disable-version3"
  if grep -q -- '--enable-gpl' "$CACHE/$arch/ffmpeg-config.txt"; then
    die "FFmpeg flags enable GPL"
  fi
  (
    cd "$src"
    # Use only the pinned dav1d for this slice, even when Homebrew has a host copy.
    export PKG_CONFIG_PATH="" PKG_CONFIG_LIBDIR="$dav1d_prefix/lib/pkgconfig"
    pkg-config --print-errors --exists 'dav1d >= 1.0.0' || exit 1
    CC="$wrappers/cc-$arch" CXX="$wrappers/cxx-$arch" \
    ./configure "${config_args[@]}"
  ) > "$log" 2>&1 || { cat "$log" >&2; die "FFmpeg configure failed ($arch)"; }

  make -C "$src" -j"$(sysctl -n hw.ncpu 2>/dev/null || echo 4)" >&2
  make -C "$src" install >&2

  mkdir -p "$prefix/share/doc/ffmpeg"
  cp "$src/LICENSE" "$prefix/share/doc/ffmpeg/" 2>/dev/null || \
    cp "$src/COPYING.LGPLv2.1" "$prefix/share/doc/ffmpeg/LICENSE" 2>/dev/null || true
  cp "$CACHE/$arch/ffmpeg-config.txt" "$prefix/share/doc/ffmpeg/ffmpeg-config.txt"
  for f in "$prefix"/lib/*.dylib; do
    [ -e "$f" ] || continue
    case "$(basename "$f")" in
      *GPL*|*gpl*) die "unexpected GPL-named library: $f" ;;
    esac
  done
  printf '%s\n' "$want" > "$stamp"
  printf '%s\n' "$prefix"
}

merge_universal() {
  local prefix="$CACHE/install"
  step "Merging universal FFmpeg prefix: $prefix"
  rm -rf "$prefix"
  mkdir -p "$prefix"
  cp -R "$CACHE/arm64/install/include" "$prefix/include"
  cp -R "$CACHE/arm64/install/share" "$prefix/share"
  mkdir -p "$prefix/lib/pkgconfig"
  for pc in "$CACHE/arm64/install"/lib/pkgconfig/*.pc; do
    sed "s|^prefix=.*|prefix=$prefix|" "$pc" > "$prefix/lib/pkgconfig/$(basename "$pc")"
  done
  mkdir -p "$prefix/lib"
  for a in "$CACHE/arm64/install"/lib/*.dylib; do
    local base="$(basename "$a")"
    local x="$CACHE/x86_64/install/lib/$base"
    [ -f "$x" ] || die "missing x86_64 slice for $base"
    lipo -create "$a" "$x" -output "$prefix/lib/$base"
    info "universal $base: $(lipo -archs "$prefix/lib/$base")"
  done
  printf '%s/%s/%s\n' "$FFMPEG_TARBALL_SHA256" "$DAV1D_TARBALL_SHA256" "$ANDROLAUNCH_MACOS_DEPLOYMENT_TARGET" > "$CACHE/.universal-stamp"
  printf '%s\n' "$prefix"
}

if [ "$ARCHES" = "all" ]; then
  build_ffmpeg arm64 >/dev/null
  build_ffmpeg x86_64 >/dev/null
  merge_universal
else
  build_ffmpeg "$ARCHES"
fi
