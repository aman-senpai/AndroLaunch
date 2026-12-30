#!/usr/bin/env bash
#
# build-all.sh — build every pinned native dependency for the AndroLaunch app.
#
# Builds (per arch, then universal where applicable):
#   * static abseil + protobuf  (native/deps/scripts/build-adb-deps.sh)
#   * LGPL FFmpeg + dav1d       (native/deps/scripts/build-ffmpeg.sh)
#   * patched SDL3 shared       (native/engine/scripts/build-sdl.sh)
#
# Everything lands under .build-cache/native/deps/ (plus SDL under
# .build-cache/native/sdl/) — nothing is committed. The app links these
# prefixes; Homebrew FFmpeg/protobuf/abseil are never used at build or
# runtime. See docs/bundled-tools.md ("Native dependencies").
#
# Usage:
#   native/deps/scripts/build-all.sh [--clean]
#
# Prints the resulting prefixes on stdout (last three lines):
#   <adb-deps-arm64> <adb-deps-x86_64> ... use explicit DEFAULTS in callers:
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
CLEAN_ARGS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --clean) CLEAN_ARGS+=(--clean); shift ;;
    *) echo "usage: $0 [--clean]" >&2; exit 2 ;;
  esac
done

"$SCRIPT_DIR/build-adb-deps.sh" ${CLEAN_ARGS[@]+"${CLEAN_ARGS[@]}"}
FFMPEG_PREFIX="$("$SCRIPT_DIR/build-ffmpeg.sh" ${CLEAN_ARGS[@]+"${CLEAN_ARGS[@]}"})"
SDL_PREFIX="$("$REPO_ROOT/native/engine/scripts/build-sdl.sh" ${CLEAN_ARGS[@]+"${CLEAN_ARGS[@]}"})"

printf 'adb-deps arm64 : %s\n' "$REPO_ROOT/.build-cache/native/deps/adb/arm64/install" >&2
printf 'adb-deps x86_64: %s\n' "$REPO_ROOT/.build-cache/native/deps/adb/x86_64/install" >&2
printf 'ffmpeg         : %s\n' "$FFMPEG_PREFIX" >&2
printf 'sdl3           : %s\n' "$SDL_PREFIX" >&2
printf '%s\n' "$REPO_ROOT/.build-cache/native/deps/adb/arm64/install"
printf '%s\n' "$REPO_ROOT/.build-cache/native/deps/adb/x86_64/install"
printf '%s\n' "$FFMPEG_PREFIX"
printf '%s\n' "$SDL_PREFIX"
