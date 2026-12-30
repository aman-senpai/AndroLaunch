#!/usr/bin/env bash
#
# Builds the AndroLaunch Comp companion APK.
#
# The UI is Jetpack Compose + Material 3, so the canonical build is Gradle:
# this script is a thin wrapper that sets up the local Gradle home (the daemon
# and dependency cache must stay inside the repo because the build runs sandboxed),
# assembles the selected variant and
# copies it to the path the macOS app bundles.
#
# Requirements: a JDK 17+ (Android Studio's JBR is auto-detected), Android SDK
# platform 34 + build-tools 34.0.0 (see README), and network access on the first
# build while Gradle downloads the Android Gradle Plugin, Kotlin and Compose.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$ROOT/.." && pwd)"

if [[ -z "${JAVA_HOME:-}" && -d "/Applications/Android Studio.app/Contents/jbr/Contents/Home" ]]; then
  export JAVA_HOME="/Applications/Android Studio.app/Contents/jbr/Contents/Home"
fi
# Sandbox-safe Gradle home: keep the daemon, wrapper and dependency cache local.
export GRADLE_USER_HOME="${GRADLE_USER_HOME:-$REPO/.gradle}"

cd "$ROOT"
sdk=""
if [[ -f local.properties ]]; then sdk="$(sed -n 's/^sdk.dir=//p' local.properties)"; fi
export ANDROID_HOME="${sdk:-${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}}"
case "${1:-Debug}" in
  Release) variant=Release; shift ;;
  Debug) variant=Debug; shift || true ;;
  *) variant=Debug ;;
esac
./gradlew --console=plain ":app:assemble$variant" "$@"
APK="app/build/outputs/apk/debug/app-debug.apk"
if [[ "$variant" == Release ]]; then
  APK="app/build/outputs/apk/release/app-release.apk"
  if [[ -z "${COMPANION_KEYSTORE:-}" ]]; then
    echo "Unsigned rehearsal only. Distribution requires COMPANION_KEYSTORE." >&2
    APK="app/build/outputs/apk/release/app-release-unsigned.apk"
  fi
  tools="$ANDROID_HOME/build-tools/34.0.0"
  details="$("$tools/aapt" dump badging "$APK")"
  [[ "$details" != *application-debuggable* ]] || exit 1
  if [[ -n "${COMPANION_KEYSTORE:-}" ]]; then
    cert="$("$tools/apksigner" verify --print-certs "$APK")"
    [[ "$cert" != *"Android Debug"* && "$cert" == *"certificate SHA-256 digest: ${COMPANION_CERT_SHA256:?Set the approved signer digest}"* ]] || exit 1
  fi
fi
cp "$APK" "$ROOT/AndroLaunchCompanion.apk"
