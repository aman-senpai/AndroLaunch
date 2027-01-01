# AndroLaunch release verification

[AndroLaunch v1.0.1](https://github.com/aman-senpai/AndroLaunch/releases/tag/v1.0.1) is the published Mac release (build 2). The ZIP and Homebrew cask ship the same universal app for macOS 15.3 or later. The app is ad hoc signed and has not been notarized by Apple. macOS may block the first launch.

The bundled Android companion uses versionCode 2 and a production signing key. The [Windows installer](https://github.com/aman-senpai/AndroLaunch/releases/tag/v0.4.0) remains at v0.4.0. Windows 0.5.0 is a source candidate.

## Local verification

Use the prerequisites in the README and run these commands from the repository root.

```sh
scripts/build-macos.sh Release CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=-
scripts/test-macos-logic.sh
python3 kde/test/test_backend.py
```

The first command builds the companion, native libraries and app. It checks the embedded APK byte for byte, the dependency paths, licenses, signatures and both CPU architectures. It starts MCP and checks the advertised tool list without issuing device commands. The explicit ad hoc build lacks a Team ID and runs without hardened runtime. Without a keystore the Release companion is unsigned and cannot be installed. Debug builds use the existing local debug keystore if available or the Android default.

## Preparing a future notarized release

Use a trusted Mac with a Developer ID Application certificate, a configured notarytool keychain profile and a protected Android production key. Set DEVELOPER_ID, NOTARY_PROFILE, COMPANION_KEYSTORE (absolute path), COMPANION_KEY_ALIAS, COMPANION_STORE_PASSWORD, COMPANION_KEY_PASSWORD and COMPANION_CERT_SHA256 (lowercase hex digest without separators) through your local secret manager. Never store keys or credentials in Git. Review the expected Android certificate before signing.

Set `TAG` to the new version tag matching the app bundle. Run `scripts/distribute.sh "$TAG"` only when ready to submit to Apple. The command checks hardened runtime and signatures, sends the app for notarization, staples the ticket, checks the extracted archive with Gatekeeper and creates a ZIP and checksums. It does not publish the release. Update download links and Homebrew only after verifying the hosted archive.

Test the signed APK on a clean phone and over an earlier install. Android cannot update an install with an unrelated signer. Explain the loss of local settings and grants and require the user to choose removal. Never uninstall automatically. Confirm USB and Wi-Fi pairing, reconnect, input, audio, file transfers, notification and clipboard consent, and recovery on actual devices. Test the camera extension separately with the appropriate provisioning. Run the Windows MSYS2 checks and WinUI publish on Windows, then verify the Plasma UI on Linux before advertising platform parity.
