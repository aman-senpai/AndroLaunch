# In-process adb (`native/adb`)

This module embeds AOSP adb in the AndroLaunch process. There is no `adb`
executable, no `adb` child process and no dependency on Google's
`platform-tools` download.

- Source: `nmeum/android-tools` 37.0.0p1 (AOSP `android-17.0.0_r1`, adb commit
  `9084198a…`), pinned in [pins.env](pins.env).
- Patch: [`patches/adb-embedded.patch`](patches/adb-embedded.patch) adds an
  embedded mode where the server runs on a worker thread, skips process-global
  signal handlers, refuses to exec an external server, and treats
  `kill-server` as a graceful loop termination instead of `exit(0)`.
- CMake: [`patches/android-tools-embed-target.patch`](patches/android-tools-embed-target.patch)
  builds `libandro_adb` (shared) plus the smoke harness from the pinned tree.
- API: [`include/andro_adb.h`](include/andro_adb.h) — C ABI consumed by the
  macOS Swift app (and later by C#/Qt). The API is deliberately stable and
  small; higher-level typed commands are added as the app migrates off
  `Process`-based adb calls.

## What works today

`scripts/build.sh` builds the library and a development smoke harness. The
harness exercises the exact production code path:

```sh
native/adb/scripts/build.sh            # add --clean to re-extract and re-patch
.build-cache/native/build/adb/vendor/andro_adb_smoke 5042
```

Observed on a real device (Wi-Fi adb), with no external adb server running:

```
version: andro-adb/1 Android Debug Bridge version 1.0.41 / 37.0.0p1-android-tools
port: 5042
devices:
adb-9ce66ab6-…_adb-tls-connect._tcp  device  product:… model:M2007J17I
shell:
andro-adb-embedded-ok
smoke: OK
```

`andro_adb_server_start()` starts the server thread and returns; the app keeps
its normal run loop. `andro_adb_shell()`/`andro_adb_devices()`/… use adb's
client library against the loopback port (the standard 5037 when free,
otherwise a private one). `andro_adb_server_stop()`
sends `host:kill` to the embedded server (patched to terminate its loop) and
joins the thread — the app process is never exited.

## Build requirements

- macOS build host: Xcode command line tools, `cmake`, `ninja`, `xz`,
  `pkg-config`, Rust (for adb's mDNS crate), and `protobuf`/`abseil` (Homebrew
  is acceptable during development).
- BoringSSL/OpenSSL conflict: Homebrew's protobuf forces `/opt/homebrew/include`
  before target include dirs, which shadows BoringSSL. The build script uses a
  tiny compiler wrapper that prepends the vendored BoringSSL include. The
  pinned CMake patch also makes the include order explicit.
- `gtest/gtest_prod.h` is only needed for the `FRIEND_TEST` macro; the build
  script generates a one-macro stub when googletest headers are absent.

## Remaining work before this is the app's only adb path

1. **Self-containment:** build protobuf/abseil statically (or vendor a prefix via
   `ANDROLAUNCH_ADB_DEPS_PREFIX`) and add an `otool -L` allowlist check, so a
   release build never links Homebrew dylibs.
2. **Universal binary:** build arm64 + x86_64 and `lipo`/sign as the app build
   expects.
3. **Complete command surface:** devices with properties, shell streams,
   install/push/pull, forward/reverse, `adb connect`, `adb pair` (TLS), mDNS
   discovery events. Already wrapped: devices, shell, push, pull, install,
   forward/reverse (±remove) and generic host services (`connect`, `disconnect`,
   `pair`, `mdns`, …). The app's `ADBService.executeADBCommand` routes every
   supported shape through this library; only unsupported shapes fall back to
   the legacy process seam and are logged in debug builds.
4. **Swift bridge:** add a bridging header + `AdbBridge.swift`, link the dylib
   into the app target and copy it into `Contents/Frameworks`; replace
   `ADBService`'s `Process` calls incrementally, keeping behaviour identical.
5. **Windows/Linux builds:** MSYS2 UCRT64 recipe for Windows (AOSP USB via
   AdbWinApi) and an Ubuntu 22.04 container for Linux; keep the same C API.

No app code calls this library yet; `scripts/build-macos.sh` and the existing
subprocess path are untouched until the Swift bridge lands.
