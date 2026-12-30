#!/usr/bin/env bash
#
# build.sh — configure + build the Qt host (needs build-native-linux.sh first).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
QT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILD="$QT_DIR/build"
NATIVE="$QT_DIR/native/linux-x64"

[ -f "$NATIVE/libandro_mirror.so" ] || {
    echo "error: $NATIVE/libandro_mirror.so missing — run scripts/build-native-linux.sh first" >&2
    exit 1
}
[ -f "$NATIVE/libandro_adb.so" ] || {
    echo "error: $NATIVE/libandro_adb.so missing — run scripts/build-native-linux.sh first" >&2
    exit 1
}

cmake -S "$QT_DIR" -B "$BUILD" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    "-DANDROLAUNCH_NATIVE_DIR=$NATIVE"
cmake --build "$BUILD" --parallel
echo "built: $BUILD/andro_launch_qt"
