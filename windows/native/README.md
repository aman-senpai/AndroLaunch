# Windows native artifacts (`windows/native`)

Builds the two in-process libraries the WinUI host links, from pinned sources,
inside MSYS2 UCRT64, and stages them where `AndroLaunch.WinUI.csproj` expects
them (`$(AndroLaunchNativeDir)`, default `windows/native/win-x64/`).

## What gets built

| Artifact | Source | Script |
| --- | --- | --- |
| `andro_adb.dll` + `AdbWinApi.dll` + `AdbWinUsbApi.dll` | `native/adb/pins.env` (AOSP `android-17.0.0_r1` via nmeum `android-tools` 37.0.0p1) + `native/adb/patches/*.patch` | `scripts/build-adb-msys2.sh` |
| `andro_mirror.dll` | `native/engine/pins.env` (scrcpy 5.0.1) + `native/engine/patches/000*.patch`, staged `native/engine/{include,src}` | `scripts/build-engine-msys2.sh` |

Both scripts fail closed: missing MSYS2 toolchain, checksum mismatch, missing
adb library (for the engine), or a failed import gate aborts the build. There
is no fallback to Google platform-tools or an upstream scrcpy release — the
WinUI host (`NativeMirrorWindow`) already reports a prerequisite error when
the staged DLLs are absent.

## Prerequisites (MSYS2 UCRT64)

Run everything from a UCRT64 shell (`C:\msys64\ucrt64.exe`). Required packages:

```sh
pacman -S --needed --noconfirm \
  mingw-w64-ucrt-x86_64-toolchain mingw-w64-ucrt-x86_64-cmake \
  mingw-w64-ucrt-x86_64-ninja mingw-w64-ucrt-x86_64-pkgconf \
  mingw-w64-ucrt-x86_64-meson mingw-w64-ucrt-x86_64-python \
  mingw-w64-ucrt-x86_64-protobuf mingw-w64-ucrt-x86_64-abseil \
  mingw-w64-ucrt-x86_64-ffmpeg mingw-w64-ucrt-x86_64-libusb \
  mingw-w64-ucrt-x86_64-brotli mingw-w64-ucrt-x86_64-lz4 \
  mingw-w64-ucrt-x86_64-zstd rust openssl-devel
```

On UCRT64 the engine's meson configure mirrors the macOS one: dynamic deps,
`usb=false`, `v4l2=false`, `engine_lib=true`, `compile_server=false` with the
pinned `scrcpy-server` supplied (and sha256-verified) separately. Post-build
the import gate rejects any DLL that references a process-spawning import
(`fork`, `execl*`, `posix_spawn`, `_spawn*`, `system`), matching the macOS
`nm` gate in `native/engine/scripts/build.sh`.

## Status

**Not verified on this machine.** These scripts are the Windows port of the
verified macOS pipeline, written against the same pins and patch series; the
macOS `native/adb/scripts/build.sh` and `native/engine/scripts/build.sh` remain
the only builds with device evidence. Do not ship a Windows bundle until
`scripts/build-adb-msys2.sh`, `scripts/build-engine-msys2.sh` and
`scripts/verify-win-native.sh` have run green on MSYS2 and the parity/ldd
gates in `docs/adb-source-build.md` (§5) pass. See
`docs/mirror-engine-plan.md` §4.3 for the host-seam status.
