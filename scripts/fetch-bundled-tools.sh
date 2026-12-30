#!/usr/bin/env bash
#
# Stages the device-side assets the AndroLaunch app ships inside its bundle.
#
# The app is a complete package: it links the in-process adb and mirror
# engines (native/adb, native/engine) and never executes an adb or scrcpy
# CLI. The only bundled download is the pinned scrcpy-server jar, which the
# mirror engine pushes to the device over the in-process adb backend.
# Upstream scrcpy LICENSE + window icons come from the pinned scrcpy source
# tarball (native/engine/pins.env). Native dependency licenses and the
# corresponding-source offer are generated from the pinned prefixes.
#
# Nothing here downloads Google platform-tools or a scrcpy client binary,
# and nothing is committed: the output lives in .build-cache/bundled-tools/
# and is copied into the app by scripts/bundle-macos-tools.sh.
#
# Usage:
#   scripts/fetch-bundled-tools.sh [--force]
#
# Environment:
#   ANDROLAUNCH_BUNDLED_TOOLS_DIR  Override the staging root
#                                  (default: .build-cache/bundled-tools).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CACHE="${ANDROLAUNCH_BUNDLED_TOOLS_DIR:-$ROOT/.build-cache/bundled-tools}"
TOOLS="$CACHE/tools"
DOWNLOADS="$CACHE/downloads"
FORCE=0

while [ $# -gt 0 ]; do
  case "$1" in
    --force) FORCE=1; shift ;;
    *) echo "usage: $0 [--force]" >&2; exit 2 ;;
  esac
done

# ---------------------------------------------------------------------------
# Pinned versions (single source: native/engine/pins.env + native/adb/pins.env)
# ---------------------------------------------------------------------------
# shellcheck source=/dev/null
. "$ROOT/native/engine/pins.env"
# shellcheck source=/dev/null
. "$ROOT/native/adb/pins.env"
: "${SCRCPY_VERSION:?}"
: "${SCRCPY_SERVER_SHA256:?}"
: "${SCRCPY_TARBALL_SHA256:?}"
: "${ADB_UPSTREAM_VERSION:?}"

SCRCPY_SERVER_URL="https://github.com/Genymobile/scrcpy/releases/download/v${SCRCPY_VERSION}/scrcpy-server-v${SCRCPY_VERSION}"
ADB_VERSION="$ADB_UPSTREAM_VERSION-androlaunch"

MANIFEST_CONTENT=$(cat <<JSON
{
  "scrcpyServer": "${SCRCPY_VERSION}",
  "scrcpyServerSha256": "${SCRCPY_SERVER_SHA256}",
  "engine": "libandro_mirror (scrcpy ${SCRCPY_VERSION} fork, pinned source)",
  "adb": "${ADB_VERSION}",
  "aospTag": "${AOSP_TAG}",
  "aospAdbCommit": "${AOSP_ADB_COMMIT}",
  "ffmpeg": "${FFMPEG_VERSION} (LGPL-only, pinned source)",
  "sdl3": "${SDL3_VERSION} (pinned source)",
  "dav1d": "${DAV1D_VERSION} (pinned source)",
  "abseil": "${ABSEIL_VERSION} (static, pinned source)",
  "protobuf": "${PROTOBUF_VERSION} (static, pinned source)"
}
JSON
)

info() { printf '  %s\n' "$*"; }
step() { printf '\n== %s ==\n' "$*"; }

download() {
  local url="$1" destination="$2"
  if [[ -s "$destination" && "$FORCE" -eq 0 ]]; then return 0; fi
  rm -f "$destination"
  info "downloading $(basename "$destination")"
  mkdir -p "$(dirname "$destination")"
  curl --fail --location --silent --show-error --retry 3 --retry-all-errors \
    --connect-timeout 20 --output "$destination" "$url"
}

sha256_of() { shasum -a 256 "$1" | awk '{print $1}'; }

verify_sha256() {
  local file="$1" expected="$2" actual
  actual="$(sha256_of "$file")"
  if [[ "$actual" != "$expected" ]]; then
    rm -f "$file"
    echo "error: checksum mismatch for $(basename "$file")" >&2
    echo "  expected $expected" >&2
    echo "  actual   $actual" >&2
    echo "  the bad cached download was removed; re-run to download it again" >&2
    exit 1
  fi
  info "sha256 ok: $(basename "$file")"
}

staged_tools_are_current() {
  [[ "$FORCE" -eq 0 ]] || return 1
  [[ -s "$TOOLS/licenses/SDL3-LICENSE.txt" && -s "$TOOLS/licenses/ffmpeg-LICENSE.txt" ]] || return 1
  [[ -s "$TOOLS/scrcpy-server" && -f "$TOOLS/manifest.json" ]] || return 1
  [[ ! -e "$TOOLS/adb" && ! -e "$TOOLS/scrcpy" ]] || return 1
  [[ "$(cat "$TOOLS/manifest.json")" == "$MANIFEST_CONTENT" ]]
}

for tool in curl tar shasum awk; do
  command -v "$tool" >/dev/null 2>&1 || { echo "error: missing required tool: $tool" >&2; exit 1; }
done

if staged_tools_are_current; then
  echo "Bundled assets already staged:"
  info "scrcpy-server ${SCRCPY_VERSION} (sha256 pinned), native engines linked in-process"
  info "$TOOLS"
  exit 0
fi

mkdir -p "$DOWNLOADS"
WORK="$(mktemp -d "$CACHE/.staging.XXXXXX")"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

step "Downloading pinned scrcpy-server + source tarball"
download "$SCRCPY_SERVER_URL" "$DOWNLOADS/scrcpy-server-v${SCRCPY_VERSION}"
download "$SCRCPY_TARBALL_URL" "$DOWNLOADS/scrcpy-v${SCRCPY_VERSION}.tar.gz"

step "Verifying checksums"
verify_sha256 "$DOWNLOADS/scrcpy-server-v${SCRCPY_VERSION}" "$SCRCPY_SERVER_SHA256"
verify_sha256 "$DOWNLOADS/scrcpy-v${SCRCPY_VERSION}.tar.gz" "$SCRCPY_TARBALL_SHA256"

step "Extracting scrcpy source (LICENSE + icons)"
mkdir -p "$WORK/src"
tar -xzf "$DOWNLOADS/scrcpy-v${SCRCPY_VERSION}.tar.gz" -C "$WORK/src" --strip-components=1
for icon in app/data/scrcpy.png app/data/disconnected.png; do
  [[ -f "$WORK/src/$icon" ]] || { echo "error: scrcpy source is missing $icon" >&2; exit 1; }
done
[[ -f "$WORK/src/LICENSE" ]] || { echo "error: scrcpy source is missing its LICENSE" >&2; exit 1; }

step "Staging assets (server only — no adb/scrcpy CLI)"
mkdir -p "$WORK/tools/licenses"
cp "$DOWNLOADS/scrcpy-server-v${SCRCPY_VERSION}" "$WORK/tools/scrcpy-server"
cp "$WORK/src/app/data/scrcpy.png" "$WORK/tools/scrcpy.png"
cp "$WORK/src/app/data/disconnected.png" "$WORK/tools/disconnected.png"
cp "$WORK/src/LICENSE" "$WORK/tools/licenses/scrcpy-LICENSE.txt"

# Native dependency licenses: copy from the pinned prefixes when built, plus
# the corresponding-source offer for every LGPL component.
native="$ROOT/.build-cache/native"
adb="$native/deps/adb/arm64"
license() {
  # The first invocation stages the server before all dependencies exist.
  # The bundle verifier requires the full set after native compilation.
  if [[ -s "$2" ]]; then cp "$2" "$WORK/tools/licenses/$1.txt"; fi
}
license ffmpeg-LICENSE "$native/deps/ffmpeg/arm64/src/COPYING.LGPLv2.1"
license SDL3-LICENSE "$native/sdl/arm64/install/share/doc/SDL3/LICENSE.txt"
license dav1d-LICENSE "$native/deps/ffmpeg/dav1d-arm64/src/COPYING"
license aosp-NOTICE "$native/src/android-tools/vendor/adb/NOTICE"
license protobuf-LICENSE "$adb/src/LICENSE"
license abseil-LICENSE "$adb/install/share/doc/abseil/LICENSE"
license lz4-LICENSE "$adb/lz4-src/lib/LICENSE"
license zstd-LICENSE "$adb/zstd-src/LICENSE"
license brotli-LICENSE "$adb/brotli-src/LICENSE"
license pcre2-LICENSE "$adb/pcre2-src/LICENCE.md"

cat >"$WORK/tools/licenses/THIRD_PARTY_NOTICES.txt" <<EOF
AndroLaunch third-party notices and corresponding-source offer
=============================================================
Built from pinned sources. This app contains no Google platform-tools
binary and no scrcpy client executable; the only bundled upstream
artifact is the pinned scrcpy-server jar below.

* scrcpy-server $SCRCPY_VERSION (Apache-2.0; upstream: Genymobile/scrcpy)
  sha256: $SCRCPY_SERVER_SHA256
  source: https://github.com/Genymobile/scrcpy (tag v$SCRCPY_VERSION)
  license file: scrcpy-LICENSE.txt

* Mirror engine (libandro_mirror): fork of scrcpy $SCRCPY_VERSION compiled
  from the pinned source tarball (see native/engine/pins.env).

* In-process adb (libandro_adb): AOSP tag $AOSP_TAG (adb commit
  $AOSP_ADB_COMMIT) via nmeum/android-tools $ADB_UPSTREAM_VERSION,
  Apache-2.0. NOTICE (if present): aosp-NOTICE.txt.

* FFmpeg $FFMPEG_VERSION — LGPL-2.1+ (configured --disable-gpl
  --disable-version3; never Homebrew's GPL build).
  source: $FFMPEG_TARBALL_URL
  sha256: $FFMPEG_TARBALL_SHA256
  license file: ffmpeg-LICENSE.txt (if present in this bundle)

* dav1d $DAV1D_VERSION — BSD-2-Clause. source: $DAV1D_TARBALL_URL

* SDL3 $SDL3_VERSION — Zlib. source: $SDL3_TARBALL_URL

Corresponding-source offer: the exact sources above, at the exact pinned
URLs/versions in native/engine/pins.env and native/adb/pins.env, are the
corresponding source for the binaries in this app. They are freely
downloadable from the upstreams listed; no additional fee or approval is
required. Build recipes: native/deps/scripts/, native/engine/scripts/,
native/adb/scripts/.
EOF

printf '%s\n' "$MANIFEST_CONTENT" >"$WORK/tools/manifest.json"

chmod 644 "$WORK/tools/scrcpy-server" "$WORK/tools/manifest.json"
chmod 644 "$WORK/tools/scrcpy.png" "$WORK/tools/disconnected.png"
chmod 644 "$WORK/tools/licenses/"*

# The server must be a zip/JAR.
if [[ "$(head -c 2 "$WORK/tools/scrcpy-server")" != "PK" ]]; then
  echo "error: scrcpy-server does not look like a zip/jar" >&2
  exit 1
fi

# Replace the staged folder only after everything above succeeded.
rm -rf "$TOOLS"
mv "$WORK/tools" "$TOOLS"

step "Bundled assets ready"
info "scrcpy-server ${SCRCPY_VERSION} (sha256 ${SCRCPY_SERVER_SHA256})"
info "native engines: libandro_mirror + libandro_adb (linked, not executed)"
info "location $TOOLS"
