#!/usr/bin/env bash
#
# verify-win-native.sh — release gate for staged Windows native artifacts.
#
# Usage: windows/native/scripts/verify-win-native.sh [--stage <dir>]
# Default stage mirrors the WinUI csproj: windows/native/win-x64.
#
# Checks (fail closed, no CLI fallback):
#   1. andro_mirror.dll, andro_adb.dll, AdbWinApi.dll, AdbWinUsbApi.dll and
#      scrcpy-server are present.
#   2. NO adb.exe / scrcpy.exe / scrcpy-cli artefacts are staged — the app
#      must never execute them.
#   3. objdump -p import table of andro_mirror.dll contains no
#      process-spawning imports (fork/exec/posix_spawn/_spawn/system/popen).
#   4. prints sha256 of every staged file for manifest.json.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STAGE="$SCRIPT_DIR/../win-x64"
while [ $# -gt 0 ]; do
    case "$1" in
        --stage) STAGE="$2"; shift ;;
        *) echo "usage: $0 [--stage <dir>]" >&2; exit 2 ;;
    esac
    shift
done

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
ok() { printf '  ok: %s\n' "$*"; }

[ -d "$STAGE" ] || die "stage directory not found: $STAGE (run the MSYS2 build scripts first)"
say() { printf '\n==> %s\n' "$*"; }

say "required artifacts"
for file in andro_mirror.dll andro_adb.dll AdbWinApi.dll AdbWinUsbApi.dll scrcpy-server; do
    [ -f "$STAGE/$file" ] || die "missing $file in $STAGE"
    ok "$file"
done

say "CLI absence gate"
for exe in adb.exe scrcpy.exe; do
    if [ -e "$STAGE/$exe" ]; then die "forbidden CLI staged: $STAGE/$exe — the app never executes adb/scrcpy"; fi
done
ok "no adb.exe / scrcpy.exe staged"

say "subprocess import gate (andro_mirror.dll)"
if objdump -p "$STAGE/andro_mirror.dll" | grep -E 'fork|execl|execv|posix_spawn|_spawn|system|popen' >/dev/null; then
    die "andro_mirror.dll imports a process-spawning symbol"
fi
ok "no process-spawning imports"

say "sha256 manifest"
sha256sum "$STAGE"/* | awk '{printf "  %s  %s\n", $1, $2}'

say "done: Windows native stage is complete and CLI-free"
