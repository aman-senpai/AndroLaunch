# adb built from AOSP source (drop Google platform-tools)

**Status:** In-process module building; self-contained release pipeline in
place (`native/adb/scripts/build.sh` + `native/deps/scripts/build-adb-deps.sh`),
universal (arm64 + x86_64), static abseil/protobuf, Mach-O allowlist gate.
**Why:** AndroLaunch must not ship Google's prebuilt `platform-tools` adb (Android
SDK License Agreement, not an open-source licence) **and must not execute adb as a
CLI process at all**. adb is linked into the app as a library. Its source is
Apache-2.0.
**Related:** [mirror-engine-plan.md](mirror-engine-plan.md),
[spikes/mirror-embedding-poc.md](spikes/mirror-embedding-poc.md),
[spikes/artifacts/](spikes/artifacts/).

---

## 1. Approach

**Use the `nmeum/android-tools` CMake port pinned to AOSP `android-17.0.0_r1`,
with static abseil + protobuf built from pinned sources.**

- AOSP's `packages/modules/adb` has **no standalone build system** (Soong only,
  `Android.bp` 25,971 bytes; no CMake/Meson/Makefile). Android docs state macOS
  builds are unsupported since 2021 and require Linux + ~250 GB checkout + ~150 GB
  build disk. Soong can build Linux/Windows host adb, but not macOS adb on a Mac.
- `nmeum/android-tools` vendors the AOSP trees + 44 patches (22 for adb) and is the
  recipe shipped by Alpine, Arch, Fedora and Termux at 37.0.0/37.0.0p1. Its CI
  builds on macOS 14/15/26.
- Windows uses **MSYS2's `mingw-w64-android-tools` 37.0.0-2**: the same nmeum source
  plus five Windows patches, and `msys2/adbwinapi` rebuilds `AdbWinApi`/
  `AdbWinUsbApi` from AOSP `development/host/windows/usb` sources (Apache-2.0).
- Do **not** use Homebrew as a fallback: it is a Cask that downloads Google's zip;
  no source formula exists. Homebrew protobuf/abseil *dylibs* are likewise never
  linked; the shipped library links only pinned static abseil/protobuf.

### Pins

| Ingredient | Pin |
| --- | --- |
| AOSP provenance | `android-17.0.0_r1`, adb commit `9084198a2d4b0f6a0f174260fb42da33485b684d` |
| Standalone build sys | nmeum `android-tools-37.0.0p1` tarball, sha256 `2c6de1abe16b211c7d9f59276217e14fd9e0e18b20e331d3c84358f5dffd576e` |
| Offline Rust deps | `android-tools-37.0.0p1-vendor.tar.xz`, sha256 `0ab5d7b24cb20365f9dfeddace6720095b2f4a86e4eb69ee2cfc3465115c4f9a` |
| Static abseil | 20260107.1 tarball, sha256 `4314e2a7cbac89cac25a2f2322870f343d81579756ceff7f431803c2c9090195` |
| Static protobuf | 29.3 tarball, sha256 `008a11cc56f9b96679b4c285fd05f46d317d685be3ab524b2a310be0fbad987e` |
| Version string | `37.0.0p1-androlaunch` (recorded in `tools/manifest.json` with AOSP tag/commit) |

Google's current adb is 37.0.1; there is no AOSP tag for that patch release. The
command surface is identical (`adb help`/`help all` byte-identical in the spike),
`ADB_SERVER_VERSION 41` matches, and server/client cross-version works. Treat the
37.0.0 → 37.0.1 delta as a documented, reviewed gap until AOSP tags it.

---

## 1.1 In-process embedding (the actual architecture)

The app does not invoke an `adb` command. [`native/adb`](../native/adb/) builds
AOSP adb as a shared library and exposes a C API:

- `patches/adb-embedded.patch`:
  - `adb_set_embedded_mode()` disables process-global `signal()`/`atexit()`
    registration while the embedded server runs;
  - `launch_server()` refuses to spawn an external adb server;
  - `host:kill` terminates the server's event loop instead of calling
    `exit(0)`, so stopping adb never exits the app.
- `patches/android-tools-embed-target.patch` builds `libandro_adb` and the
  development smoke harness.
- `andro_adb_server_start(port)` starts `adb_server_main` on a worker thread
  using a loopback port (5037 when free, otherwise private); client calls
  (`andro_adb_devices`,
  `andro_adb_shell`, `andro_adb_forward`, install/pair wrappers) run
  against that in-process server.

Verified end-to-end on macOS with the external adb server stopped: in-process
server start, mDNS device discovery, `adb shell echo` output, and a graceful
stop (`host:kill` -> loop ends, thread joins, process stays alive). The smoke
harness lives at `native/adb/tests/andro_adb_smoke.cpp`; build with
`native/adb/scripts/build.sh`.

## 1.2 Release packaging (what ships today)

```
native/adb/scripts/build.sh            # per-arch (arm64 + x86_64) + lipo universal
  └─ native/deps/scripts/build-adb-deps.sh   # static abseil + protobuf, pinned
scripts/embed-mirror-engine.sh         # copies dylibs into Contents/Frameworks,
                                       # rewrites deps to @loader_path (macho-deps
                                       # closure), strict allowlist + universal gate
scripts/verify-bundled-tools.sh        # standalone verifier (strict by default)
```

- Default `--arch all` builds both macOS slices and `lipo -create`s
  `.build-cache/native/build/adb/vendor/libandro_adb.dylib` (universal).
  `--host-only` is the fast Debug path. Cross-building x86_64 on Apple Silicon
  uses `clang -arch x86_64` and auto-installs the
  `stable-x86_64-apple-darwin` Rust toolchain via `rustup` when missing.
- The static deps prefix defaults to
  `.build-cache/native/deps/adb/<arch>/install`; override with
  `ANDROLAUNCH_ADB_DEPS_PREFIX` (never a Homebrew path — the script exits if
  it is one). There is no Homebrew fallback: if the prefix is missing it is
  built from the pinned tarballs above.
- Gate (Release; `ANDROLAUNCH_BUILD_MODE=release`, which `scripts/build-macos.sh`
  selects for Release configs): `macho-deps.sh check --mode strict
  --allowlist native/deps/allowlist.txt --universal` plus a hard fail on any
  `/opt/homebrew`, `/usr/local/opt/` or `.build-cache` load reference.
- Licensing: AOSP adb is Apache-2.0; `tools/manifest.json` records the version,
  AOSP tag and adb commit; `tools/licenses/THIRD_PARTY_NOTICES.txt` carries the
  corresponding-source offer (exact pinned URLs in `native/adb/pins.env`).

## 2. Verified macOS build (arm64)

```sh
brew install cmake ninja brotli lz4 zstd pcre2 meson rustup-init
rustup default stable
# BoringSSL include shadowing (nmeum CI removes Homebrew's OpenSSL headers):
:sudo rm -rf /opt/homebrew/include/openssl   # only if brew openssl breaks the build

native/adb/scripts/build.sh --clean
.build-cache/native/build/adb/vendor/libandro_adb.dylib   # universal
```

## 3. Feature parity and risks

| Feature | Status | Notes |
| --- | --- | --- |
| CLI surface (`devices`, `shell`, `install`, `push/pull`, `forward`, `reverse`, `connect`, `pair`, `emu`, `logcat`, …) | ✅ | help/hash-identical; live device commands verified |
| adb server compatibility | ✅ | server version 41 both; cross-version verified |
| `adb pair` (TLS) | ✅ compiled in, E2E untested | BoringSSL + AOSP pairing code; test once per bump with a pairing device |
| mDNS (`adb mdns`) | ✅ macOS/Linux; ❌ Windows recipe | front-ends discover services themselves |
| macOS USB | ⚠️ | AOSP default libusb (built-in static); needs isolated test |
| Windows USB | ✅ | `usb_windows.cpp` + AdbWinApi, same driver expectations as Google |
| 37.0.1 delta | ⚠️ | no AOSP tag; command surface identical, behaviour delta not audited |

## 4. Bundle integration

No adb binary is bundled — `libandro_adb.dylib` is linked into the app:

- the Xcode target embeds it in `Contents/Frameworks` via
  `scripts/embed-mirror-engine.sh` (signed with the app; `@loader_path` deps);
- `scripts/verify-bundled-tools.sh` checks the dylib architecture,
  signature, dependency allowlist, and hard-fails if any `tools/adb` CLI
  binary or Google platform-tools NOTICE ships;
- `tools/manifest.json` records `adb` version `37.0.0p1-androlaunch`, AOSP
  tag/commit (no per-arch hashes — the engines are linked, not data assets);
- `docs/bundled-tools.md` provenance/licence section is the single source for
  what ships; `tools/licenses/THIRD_PARTY_NOTICES.txt` is the in-bundle
  corresponding-source offer.

## 5. Fallbacks (in order)

1. macOS-first: ship source-built adb on macOS (the only currently shipping
   platform), keep Google adb for not-yet-shipping Windows/Linux bundles until their
   pipelines land.
2. If nmeum stalls: Alpine/Fedora/Arch/Termux recipes and patches are the fallback
   base; Debian `android-platform-tools` is Linux-only reference.
3. If all source builds fail: retain Google's adb and document explicit Android SDK
   licence acceptance (does not fix the issue).
