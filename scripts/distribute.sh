#!/bin/bash
# Explicit distribution command. No repository writes or GitHub publication.
set -euo pipefail
cd "$(dirname "$0")/.."
name=AndroLaunch
: "${DEVELOPER_ID:?Set the Developer ID Application identity}"
: "${NOTARY_PROFILE:?Set the notarytool keychain profile}"
[[ "$DEVELOPER_ID" == "Developer ID Application: "* ]] || { echo 'Developer ID Application certificate required' >&2; exit 1; }
security find-identity -v -p codesigning | grep -F "\"$DEVELOPER_ID\"" >/dev/null || { echo "Missing distribution identity" >&2; exit 1; }
export DERIVED_DATA_PATH="$PWD/build/Distribution"
: "${COMPANION_KEYSTORE:?An approved production keystore is required}"
: "${COMPANION_CERT_SHA256:?Expected companion signer digest is required}"
export ANDROLAUNCH_BUILD_MODE=release
scripts/build-macos.sh Release CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$DEVELOPER_ID" OTHER_CODE_SIGN_FLAGS=--timestamp
scripts/test-macos-logic.sh
app="$DERIVED_DATA_PATH/Build/Products/Release/$name.app"
info="$app/Contents/Info.plist"
version="$(plutil -extract CFBundleShortVersionString raw "$info")"
number="$(plutil -extract CFBundleVersion raw "$info")"
[[ "${1:?Pass expected tag}" == "v$version" && "$number" -gt 1 ]] || { echo "Check tag and build number" >&2; exit 1; }
archs="$(lipo -archs "$app/Contents/MacOS/$name")"
[[ "$archs" == *arm64* && "$archs" == *x86_64* ]]
codesign --verify --deep --strict "$app"
signature="$(codesign -dvvv "$app" 2>&1)"
[[ "$signature" == *"Authority=$DEVELOPER_ID"* && "$signature" == *runtime* && "$signature" == *Timestamp=* ]]
if codesign -d --entitlements - "$app" 2>&1 | grep -F 'get-task-allow' >/dev/null; then
  echo "Debug entitlement detected" >&2
  exit 1
fi
out="$PWD/build/distribution-v$version-$number"
mkdir "$out"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
ditto -c -k --keepParent "$app" "$tmp/submission.zip"
xcrun notarytool submit "$tmp/submission.zip" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json > "$out/notarization.json"
[[ "$(plutil -extract status raw "$out/notarization.json")" == Accepted ]]
xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl --assess --type execute -vv "$app"
cd "$out"
zip="v$version-macos.zip"
ditto -c -k --keepParent "$app" "$zip"
ditto -x -k "$zip" "$tmp/verify"
codesign --verify --deep --strict "$tmp/verify/$name.app"
xcrun stapler validate "$tmp/verify/$name.app"
spctl --assess --type execute -vv "$tmp/verify/$name.app"
shasum -a 256 "$zip" > SHA256SUMS.txt
cat SHA256SUMS.txt
