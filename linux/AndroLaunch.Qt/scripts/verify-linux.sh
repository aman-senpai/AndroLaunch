#!/usr/bin/env bash
#
# verify-linux.sh — stage gate for the Linux native payload.
# Checks the staged native libs, enforces CLI absence (no adb/scrcpy
# executable staged), and prints the sha256 manifest for the release.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STAGE="$SCRIPT_DIR/../native/linux-x64"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
ok() { printf '  ok: %s\n' "$*"; }

[ -d "$STAGE" ] || die "stage directory not found: $STAGE"
for file in libandro_mirror.so libandro_adb.so scrcpy-server; do
    [ -f "$STAGE/$file" ] || die "missing $file in $STAGE"
    ok "$file"
done
for exe in adb scrcpy; do
    if [ -e "$STAGE/$exe" ]; then die "forbidden CLI staged: $STAGE/$exe"; fi
done
ok "no adb/scrcpy executable staged"

if ldd "$STAGE/libandro_mirror.so" 2>/dev/null | grep -q '/opt/homebrew\|/usr/local'; then
    die "libandro_mirror.so links a non-system prefix (ldd) — self-containment gate"
fi
ok "ldd allowlist (no homebrew/usr-local links)"

sha256sum "$STAGE"/* | awk '{printf "  %s  %s\n", $1, $2}'
echo "done: Linux native stage is complete and CLI-free"
