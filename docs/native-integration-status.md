# Native integration status (macOS)

The normal device and mirror paths run in-process. No `adb` or `scrcpy` CLI is
executed, staged, required or bundled.

## In-process today

| Path | Backend | Verified state |
| --- | --- | --- |
| adb server, discovery, shell, push/pull/install and host services | `native/adb` AOSP library on loopback port 5037 (private port when 5037 is taken) | Native smoke sees the connected Xiaomi; the app discovers it after asynchronous USB enrollment |
| Camera, app/virtual-display, mirror and recording settings | `native/engine` scrcpy 5.0.1 fork, ABI 4 | Native mirror streams to an app-owned `NSWindow` with `NSToolbar`; mouse/touch/keyboard are forwarded explicitly; video-derived aspect keeps portrait/landscape windows correct |
| Finder, MCP, emulator and other adb callers | `AdbBridge` cancellable/streaming APIs | Bundled verification reports no adb/scrcpy binaries and no legacy CLI spawn path |
| Packaging | Pinned static Brotli/LZ4/Zstd/PCRE2/Protobuf/Abseil, LGPL FFmpeg and patched SDL3 | Debug app builds, Mach-O closure and deep signature checks pass; libraries are signed and embedded in `Contents/Frameworks` |

## Remaining deliberate work

- Concurrent multi-session engine operation remains unsupported and reports its
  existing explicit busy error until the fork’s session/event/SDL routing split is done.
- Windows and Linux native hosts are scaffolded and documented, but this macOS
  session did not device-verify them.

## Verification

- `scripts/test-macos-logic.sh` — 1027/1027 checks passed.
- `scripts/build-macos.sh Debug` — build and bundled-tools verification passed.
- Live device check: the Mirror Window appeared with the device name and
  `Connected`, a synthetic pointer action opened the app drawer, and no adb/scrcpy
  child process belonged to the app process.
