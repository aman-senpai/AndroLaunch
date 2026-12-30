#!/usr/bin/env bash
#
# build-sdl.sh — pinned, patched SDL3 (shared) for the mirror engine.
#
# Builds SDL3 from the pinned tarball (native/engine/pins.env) with the
# AndroLaunch Cocoa embedding patch (docs/spikes/artifacts/sdl3-embedding.patch)
# once per architecture, then lipo-merges the shared library into a universal
# prefix. stdout's last line is the universal prefix (this is the contract
# native/engine/scripts/build.sh relies on). All other output goes to stderr.
#
# Usage:
#   native/engine/scripts/build-sdl.sh [--arch arm64|x86_64] [--clean]
#   native/engine/scripts/build-sdl.sh --host-only   (fast Debug path)
#
# Debug builds may reuse the already-built pinned prefix; Release builds
# always rebuild/verify the universal prefix. Homebrew SDL is never used.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
DEPS_COMMON="$ROOT/native/deps/scripts/common.sh"
# shellcheck source=/dev/null
. "$DEPS_COMMON"
# shellcheck source=/dev/null
. "$ROOT/native/engine/pins.env"

CACHE="$ROOT/.build-cache/native/sdl"
PATCH="$ROOT/docs/spikes/artifacts/sdl3-embedding.patch"
ARCHES="all"
CLEAN=0

while [ $# -gt 0 ]; do
  case "$1" in
    --arch) ARCHES="$2"; shift 2 ;;
    --host-only) ARCHES="$(host_arch)"; shift ;;
    --clean) CLEAN=1; shift ;;
    -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

[ -f "$PATCH" ] || die "missing SDL embedding patch: $PATCH"
PATCH_HASH="$(shasum -a 256 "$PATCH" | cut -d' ' -f1)"
STAMP_BASE="$PATCH_HASH-$SDL3_TARBALL_SHA256-$ANDROLAUNCH_MACOS_DEPLOYMENT_TARGET"

mkdir -p "$CACHE/downloads"
TARBALL="$CACHE/downloads/SDL-$SDL3_VERSION.tar.gz"
download "$SDL3_TARBALL_URL" "$TARBALL"
verify_sha256 "$TARBALL" "$SDL3_TARBALL_SHA256"

build_one() {
  local arch="$1"
  validate_arch "$arch"
  local prefix="$CACHE/$arch/install"
  local stamp="$CACHE/$arch/.stamp"
  local want="$STAMP_BASE/$arch"
  if [ "$CLEAN" = 1 ]; then rm -rf "$CACHE/$arch"; fi
  if [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$want" ]; then
    info "SDL3 ($arch) already built: $prefix"
    printf '%s\n' "$prefix"
    return 0
  fi
  step "Building SDL3 $SDL3_VERSION ($arch)"
  local src="$CACHE/$arch/src"
  rm -rf "$src"; mkdir -p "$src"
  tar -xzf "$TARBALL" -C "$src" --strip-components=1
  patch -p1 --batch -d "$src" -i "$PATCH" >&2
  cmake -S "$src" -B "$CACHE/$arch/build" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES="$arch" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$ANDROLAUNCH_MACOS_DEPLOYMENT_TARGET" \
    -DCMAKE_INSTALL_PREFIX="$prefix" \
    -DSDL_SHARED=ON -DSDL_STATIC=OFF -DSDL_TESTS=OFF -DSDL_EXAMPLES=OFF >&2
  cmake --build "$CACHE/$arch/build" --parallel "$(sysctl -n hw.ncpu 2>/dev/null || echo 4)" >&2
  cmake --install "$CACHE/$arch/build" >&2
  mkdir -p "$prefix/share/doc/SDL3"
  cp "$src/LICENSE.txt" "$prefix/share/doc/SDL3/" 2>/dev/null || true
  printf '%s\n' "$want" > "$stamp"
  printf '%s\n' "$prefix"
}

if [ "$ARCHES" = "all" ]; then
  build_one arm64 >/dev/null
  build_one x86_64 >/dev/null
  prefix="$CACHE/install"
  step "Merging universal SDL3 prefix: $prefix"
  rm -rf "$prefix"; mkdir -p "$prefix"
  cp -R "$CACHE/arm64/install/." "$prefix/"
  for dylib in libSDL3.0.dylib libSDL3.dylib; do
    [ -f "$prefix/lib/$dylib" ] || continue
    lipo -create "$CACHE/arm64/install/lib/$dylib" "$CACHE/x86_64/install/lib/$dylib" \
      -output "$prefix/lib/$dylib"
    info "universal $dylib: $(lipo -archs "$prefix/lib/$dylib")"
  done
  printf '%s\n' "$STAMP_BASE" > "$prefix/.stamp"
  printf '%s\n' "$prefix"
else
  build_one "$ARCHES"
fi
