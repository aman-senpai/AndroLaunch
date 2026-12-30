# AndroLaunch Mirror Engine — custom frame + platform independence plan

**Status:** In progress. The production modules exist and the macOS app's main
mirror path already runs the in-process engine and in-process adb; the async
session API, remaining legacy surfaces, dependency self-containment and the
Windows/Linux hosts are the outstanding work (see §10).
**Scope:** Replace scrcpy's SDL window with AndroLaunch's own mirror frame, replace
prebuilt binaries with source-built dependencies, and define how the same engine
ships on macOS, Windows and Linux.
**Evidence:** Two working spikes plus three research reports were produced on
2026-11-10; see [§4](#4-verified-spike-results) and
[spikes/mirror-embedding-poc.md](spikes/mirror-embedding-poc.md).
**Related:** [adb-source-build.md](adb-source-build.md) (AOSP adb pipeline),
[spikes/artifacts/](spikes/artifacts/) (PoC patches/screenshots).

---

## 1. Goals

1. **Our frame, not scrcpy's.** The mirrored video renders inside an AndroLaunch-owned
   native window with AndroLaunch chrome: titlebar, device/app switcher, quality
   controls, recording, fullscreen, pinning, keyboard/touch mapping, and the existing
   mirror controls panel. No scrcpy window ever appears for the normal mirror path.
2. **No prebuilt third-party binaries and no CLI tools.** Build the mirror engine
   (scrcpy-derived), adb (AOSP source), scrcpy-server, SDL3 and FFmpeg from pinned
   sources in our build pipeline and link them into the app. `adb` and `scrcpy`
   are in-process libraries: the shipped app never executes an `adb`/`scrcpy`
   command, never spawns either as a process, and does not require Google's
   platform-tools zip or a third-party scrcpy release archive at build or run time.
3. **Licence-clean.** Everything shipped is either our AGPL-3.0 code or a
   compatible permissive/copyleft dependency with complete notices and source
   availability (see §7).
4. **One engine, three hosts.** A shared C engine exposes the same session API to
   SwiftUI/AppKit (macOS), WinUI 3 (Windows) and a standalone Qt/Kirigami app
   (Linux); only the native-surface glue and chrome are platform-specific.
5. **No user-visible regressions.** Stock scrcpy remains a fallback behind a
   preference until the embedded path covers a device's features.

Non-goals for v1: replacing the Android-side scrcpy-server protocol,
reimplementing H.264/HEVC decoders, tabs, and multi-window restore (see phases).

---

## 2. What exists today (findings that constrain the design)

| Finding | Evidence |
| --- | --- |
| Every mirror is a child `Process` that owns its SDL window; the app never touches a video frame | 11 macOS launch sites, audit §1 (`/tmp/mirror-ui-audit.md`); e.g. `ADBService.startMirrorSession`, `ScrcpyService`, `AppWindowController.openApp` |
| The app can only *find* scrcpy's window (`CGWindowListCopyWindowInfo`) and *change options* by killing/relaunching | `MirrorControlsPanel.swift:699-756`, `MirrorControlsController.swift:307-366` |
| No native video path exists (no CAMetalLayer/VideoToolbox/AVSampleBufferDisplayLayer/ffmpeg consumer) | audit §1.2 |
| scrcpy 5.0.1 has **no external video-sink or window-handle API**; sinks are SDL screen / recorder / v4l2 only | `doc/develop.md`, `app/src/{screen,recorder,v4l2_sink}.c`; research E3 |
| scrcpy is a C program driven by a **single static context + one global blocking SDL event loop** | `app/src/scrcpy.c:378`, `:121`; `screen.c:1264`; 18 untagged `sc_push_event` sites |
| The app is a menu-bar accessory app, sandbox off, deployment target macOS 15.3 | `AppDelegate.swift:16`; `project.pbxproj:220,293-300` |
| The repo is **AGPL-3.0** | root `LICENSE`, `README.md:359` |
| Current macOS bundle redistributes Google's platform-tools adb (Android SDK licence) and upstream's statically linked scrcpy (FFmpeg/libusb LGPL static, dav1d/SDL notices missing) | `docs/bundled-tools.md`; research E1/E2 |

The audit also found duplicated/dead launch code (two app-window implementations,
two camera paths, dead `ScrcpyService.mirrorDevice/launchApp`). Consolidating this
behind one engine service is a prerequisite, not a cleanup afterthought.

---

## 3. Target architecture

### 3.1 AndroLaunch Mirror Engine (forked scrcpy as a library)

Fork scrcpy **5.0.1** into an in-process C library and keep its protocol, H.264/HEVC/AV1
decoding, audio, input mapping, clipboard, camera and virtual-display code.

New public surface (names indicative):

```c
/* One live mirror session. Created on the UI thread, connected asynchronously. */
struct sc_mirror *sc_mirror_create(const struct sc_mirror_options *options);
/* Host-driven event pump (called from the host run loop at ~60 Hz). */
void sc_mirror_pump(struct sc_mirror *mirror);
/* Lifecycle */
void sc_mirror_stop(struct sc_mirror *mirror);
void sc_mirror_destroy(struct sc_mirror *mirror);
/* Host-driven inputs (translated from AppKit/WinUI/Qt events) */
bool sc_mirror_send_input(struct sc_mirror *mirror, const struct sc_input *input);
```

Rendering: the host creates the native surface and passes it to the engine; SDL3
wraps it via `SDL_CreateWindowWithProperties` platform properties
(`SDL_PROP_WINDOW_CREATE_COCOA_WINDOW_POINTER`/`COCOA_VIEW_POINTER`,
`SDL_PROP_WINDOW_CREATE_WIN32_HWND_POINTER`, `SDL_PROP_WINDOW_CREATE_X11_WINDOW_NUMBER`,
`WAYLAND_WL_SURFACE_POINTER`). Stock SDL3 is enough for **whole-window** embedding;
**pane** embedding needs a small vendored SDL3 patch (verified, §4).

Required refactors inside scrcpy:

1. Replace the `static struct scrcpy scrcpy;` singleton with a heap context per session
   (`scrcpy.c:377-378`).
2. Split the blocking `event_loop`/`await_for_server` into an async state machine
   driven by `sc_mirror_pump`; keep session state independent of the global SDL queue.
3. Tag the 18 `sc_push_event` sites with their session (e.g. `event.user.code` or a
   per-session queue) so one pump can dispatch to N sessions by `SDL_WindowID`.
4. Make window geometry/visibility host-authoritative: when embedded,
   `sc_sdl_set_window_size/position/show/hide` and fullscreen/auto-resize become no-ops
   or host callbacks (PoC proves the seam; see `screen.c:609-610`, `util/sdl.c`).
5. Expose input injection rather than relying on SDL window events only, so the host
   can route events from overlay content and native gesture layers.
6. Keep audio optional per session (`--no-audio` default until device ownership is
   decided), clipboard/notification integration per session.

### 3.2 In-process adb

AndroLaunch does not shell out to adb. [`native/adb`](../native/adb/) links the
AOSP adb host (client + server) into the app:

- `andro_adb_server_start(port)` runs `adb_server_main` on a worker thread with a
  loopback socket (the standard 5037 when it is free, otherwise a private port,
  so a user's adb/Android Studio either connects to this server or keeps its own
  without conflict), after a small AOSP patch that disables process-global signal/atexit
  handling and refuses to exec an external server.
- The app calls `andro_adb_devices()`, `andro_adb_shell()`,
  `andro_adb_forward()` and future typed wrappers; these use adb's client
  library against the in-process server. No `adb` binary, no child process.
- `andro_adb_server_stop()` sends `host:kill`, which the patched server handles
  by terminating its event loop (not `exit(0)`), then joins the thread.
- Device discovery (USB via libusb/IOKit, wireless via adb's mDNS + TLS pairing
  code) happens in the same process, so pairing/forwarding needed by the mirror
  engine are already reachable from its own adb API.

The first production module is already working on macOS: server thread,
device discovery and `shell` against a real device with the external adb server
stopped (see module README). The remaining work is the typed command surface,
Swift bridge, static-dependency self-containment and Windows/Linux builds.

Alternative designs evaluated and rejected as the primary architecture (see
[spikes/mirror-embedding-poc.md](spikes/mirror-embedding-poc.md)):

- **Helper process + embedding its window** — impossible for macOS `NSView`
  cross-process, unsupported Windows WndProc subclassing, no Wayland cross-client
  reparenting. Only usable as a short-term stopgap.
- **Owning a new protocol client** — cleanest long term, but reimplementing the
  protocol/decoders/input is 3–5× the work and loses scrcpy feature parity.
- **Frame-sink engine + shared GPU textures** (helper process) — viable fallback if
  in-process SDL proves unstable; more platform GPU plumbing, not the default.

### 3.3 The Mirror Window (our frame)

A dedicated AndroLaunch window, not a pane inside the Hub:

- Native titlebar replaced with our chrome (traffic lights preserved on macOS),
  device/app selector, quality preset, audio/clipboard/pin/screen-off/fullscreen,
  screenshot/record, and a menu for advanced scrcpy options.
- Video surface fills the window; controls float above it or sit in a compact
  toolbar; a "fit/1:1/stretch" switch and rotation hint.
- Window state (size/position/device/quality) persisted; device disconnect shows an
  in-frame disconnected state instead of a dead window.
- Stock-scrcpy fallback preference (`Mirror → Use standard scrcpy window`) during
  migration.
- Naming: keep existing "Frame Mode" as **App Windows** (rename copy only) and call
  this new surface **Mirror Window**, freeing "frame" for the user's meaning.

Multi-session: the engine supports N sessions, but the first shippable macOS cut is
**one embedded window at a time**; additional devices use stock scrcpy until the
engine pump refactor lands (Phase 3).

### 3.4 Native surface per platform

| Platform | v1 surface | Process boundary | Later |
| --- | --- | --- | --- |
| macOS | `NSView` (embed); overlay chrome as subviews/layers; optional patched SDL3 pane | in-process engine (static lib or dylib) | `CAMetalLayer` custom frame sink for pane layouts and multi-window |
| Windows | child `HWND` created by the app (`ChildHwndSurface.cs`), hosted in the WinUI window (`NativeMirrorWindow.cs`); SDL3 wraps it (`SDL_PROP_WINDOW_CREATE_WIN32_HWND_POINTER` via patch 0001) | in-process engine DLL (`andro_mirror.dll`) + `andro_adb.dll` | swap-chain/`ContentIsland` host if XAML must overlay the video |
| Linux | standalone Qt 6 app (`linux/AndroLaunch.Qt`) with X11 window id (`QWidget::winId()`, `SDL_PROP_WINDOW_CREATE_X11_WINDOW_NUMBER` via patch 0001) | in-process engine library (`libandro_mirror.so`) + `libandro_adb.so` | Wayland `wl_surface` property + renderer (Wayland cannot cross clients); Kirigami chrome |

Windows WinUI caveat: XAML controls cannot reliably draw over a child HWND (airspace).
v1 puts chrome outside the video rect (`NativeMirrorWindow` rows above/below
the video `Grid`); if overlay chrome is required, use `SwapChainPanel` +
engine frame sink (Phase 4b). Linux: the Plasma widget cannot host
arbitrary video on Wayland; a standalone Qt app is the supported product
direction, with the plasmoid acting as launcher/status (Phase 5). The Qt
host's Wayland path is explicitly unsupported until the engine patch sets
`SDL_PROP_WINDOW_CREATE_WAYLAND_WL_SURFACE_POINTER` (`linux/AndroLaunch.Qt`
`src/mirror_host.cpp` refuses Wayland with a descriptive error rather than
rendering into a wrong surface). Windows/Linux build and host-seam status:
§4.3.

### 3.5 Dependency independence

| Dependency | Current | Target | Build/verification |
| --- | --- | --- | --- |
| adb | Google platform-tools 37.0.1 binary spawned as a CLI process | **AOSP adb linked in-process as a library** (`native/adb`): server on a worker thread inside the app, private loopback port, C API consumed by Swift/C#/Qt. Windows via MSYS2 patches + `adbwinapi` built from AOSP sources. | [adb-source-build.md](adb-source-build.md), [adb module](../native/adb/README.md); CI allowlists, help-hash gate, no external adb process |
| scrcpy client | Upstream 5.0.1 prebuilt (static FFmpeg/libusb) | **Our fork** built from source as the engine | meson/cmake CI pins; patch series in `third_party/scrcpy/patches` |
| SDL3 | Homebrew/upstream static (zlib) | Pinned 3.4.18 source; optional pane patch; static link allowed (zlib) | CMake build in CI; licence text |
| FFmpeg | upstream static (LGPL) | **Our own LGPL build, dynamic libs bundled** (never Homebrew FFmpeg — it is GPL) | CI configure `--disable-gpl --disable-version3`; ship dylibs/DLLs/SOs + source offer |
| libusb/AOA | upstream static (LGPL) | **Drop from engine** (`-Dusb=false`; engine talks to adb, not USB). adb's libusb use follows the adb plan (IOKit backend or dynamic libusb) | `otool/ldd` allowlists |
| dav1d | upstream static (BSD-2) | Keep or disable; if kept, ship licence | licence gate |
| scrcpy-server | upstream prebuilt JAR | **Build from source** (Gradle/JDK pinned) or pin upstream Apache-2.0 JAR with checksum as an explicit exception | server/client version equality check |
| Chrome/icons | scrcpy assets | our own or scrcpy Apache-2.0 assets with notice | licence gate |

Every downloaded source archive is checksum-pinned; every produced binary is hashed
in `manifest.json`; CI fails if a build product links outside an allowlist.

---

## 4. Verified spike results

### 4.1 adb from AOSP source (macOS, arm64)

- Built via the nmeum/android-tools 37.0.0p1 CMake port (AOSP `android-17.0.0_r1`,
  adb commit `9084198a…`): 6,609,168-byte arm64 binary, `adb version` =
  `1.0.41 / 37.0.0p1-android-tools`, ad-hoc signature verifies.
- `adb help` body and `adb help all` are **byte-identical to Google 37.0.1**
  (sha256 `9dc80621…` / `041ffdee…`).
- Against the real device through Google's adb server: `devices`, `shell getprop`,
  `shell echo`, `forward --list` (live scrcpy tunnels), `reverse --list`, own
  server start/devices/kill, `mdns check` — all parity.
- Not self-contained yet: the plain build links 86 Homebrew dylibs (protobuf/abseil).
  The pipeline must build static protobuf/abseil and enforce `otool -L` allowlists.
- Windows path exists (MSYS2 recipe rebuilds `AdbWinApi`/`AdbWinUsbApi` from AOSP
  sources); Linux is already shipped by Alpine/Arch/Fedora/Termux using this recipe.

### 4.2 scrcpy source build + embedding (macOS, arm64)

- scrcpy 5.0.1 builds from source with dynamic deps in seconds
  (`meson -Dstatic=false -Dusb=false -Dv4l2=false`), 240 KB binary.
- **Whole-window embedding works with stock SDL3:** the engine wraps the host's
  `NSView`; our AppKit chrome bar was added after the surface and renders above the
  video. Screenshot: [spikes/artifacts/embedded-window-poc.png](spikes/artifacts/embedded-window-poc.png).
- **Pane embedding is broken upstream:** stock SDL3 calls
  `[nswindow setContentView:view]`, reparents the passed view, covers the whole
  content area and resizes the host window. A 133-line / 8-hunk SDL3 patch fixes it
  (host layout preserved, rendering confined to the pane, host window untouched):
  [spikes/artifacts/sdl3-embedding.patch](spikes/artifacts/sdl3-embedding.patch),
  [spikes/artifacts/sdl3-pane-embed-poc.png](spikes/artifacts/sdl3-pane-embed-poc.png).
- Host can drive SDL from its own run loop (60 Hz `NSTimer`/`CVDisplayLink` pump),
  which is the integration model for the engine.
- PoC scrcpy patch (embed property + host-authoritative geometry + library target):
  [spikes/artifacts/scrcpy-embed-window-poc.patch](spikes/artifacts/scrcpy-embed-window-poc.patch).

These results make the in-process fork the lowest-risk path. The remaining risk is
not "can we render" but the session/pump refactor and cross-platform surface glue.


### 4.3 Windows and Linux host seams (source-complete, not device-verified)
The macOS build is the only platform with device evidence. The Windows and
Linux hosts below are source-complete against the ABI 3 header
(`native/engine/include/andro_mirror.h`, `ANDRO_MIRROR_ABI_VERSION 3`) and
were **not compiled or device-tested in the round that landed them** — no
build/test runs were performed, so no runtime claims are made for them.
Both share the pinned engine/adb sources and patch series with macOS; only
the surface glue and build scripts are platform-specific.

- **Windows (WinUI 3, `windows/AndroLaunch.WinUI/Native/`).**
  `NativeMirrorWindow` owns chrome outside the video rect (airspace
  caveat, §3.4); `ChildHwndSurface` creates the child `HWND` that SDL wraps
  (`SDL_PROP_WINDOW_CREATE_WIN32_HWND_POINTER`, patch 0001). The host pumps
  on a `DispatcherQueueTimer` (16 ms), forwards layout changes to
  `andro_mirror_resize()` in logical points (`MirrorEngineHost.Resize`),
  queries decoded size via `andro_mirror_video_size()`, and forwards
  host-translated input via `andro_mirror_send_input()`
  (`AndroMirror.Input`, byte-identical to `struct andro_mirror_input`;
  constants/options struct completed to the ABI 3 layout in the same
  round — the previous file was stale at ABI 2 with a truncated options
  struct). The child `HWND` otherwise receives Win32 input directly through
  SDL. Native artifacts build under MSYS2 UCRT64 from the same pins
  (`windows/native/scripts/build-adb-msys2.sh` →
  `build-engine-msys2.sh` → `verify-win-native.sh`; see
  `windows/native/README.md`): `andro_adb.dll` + `AdbWinApi.dll`/
  `AdbWinUsbApi.dll` from `native/adb/pins.env` + `patches/*.patch`, and
  `andro_mirror.dll` from `native/engine/pins.env` + `patches/000*.patch`
  with the macOS-identical meson flags and an import gate rejecting
  process-spawning symbols. There is no `adb.exe`/`scrcpy.exe` fallback —
  the window reports a prerequisite error when artifacts are absent.
  Per `docs/adb-source-build.md` §2, the MSYS2 recipe compiles mDNS out
  (`ANDROID_TOOLS_ADB_ENABLE_MDNS=OFF`); front-end discovery
  (`_adb-tls-pairing._tcp`) covers pairing in the meantime.
- **Linux (Qt 6, `linux/AndroLaunch.Qt/`).** `src/mirror_host.cpp` owns one
  session, pumps on a `QTimer` (16 ms), hands the engine
  `QWidget::winId()` on X11 (patch 0001 sets
  `SDL_PROP_WINDOW_CREATE_X11_WINDOW_NUMBER`), forwards widget resizes to
  `andro_mirror_resize()`, and maps Qt mouse/wheel/key events to
  `andro_mirror_send_input()` (`src/input_map.h`: SDL button 1/2/3,
  SDL modifiers, USB HID usages). `src/adb_backend.cpp` wires the engine's
  adb vtable to `native/adb` (`libandro_adb.so`). Wayland is deliberately
  **not** faked: it needs `SDL_PROP_WINDOW_CREATE_WAYLAND_WL_SURFACE_POINTER`
  in the engine patch, so `MirrorHost::Start` fails on `wayland`/`wayland-xcb`
  with an explicit error. Build: Ubuntu 22.04 container, glibc 2.35 floor
  (`scripts/build-native-linux.sh` → `scripts/build.sh` →
  `scripts/verify-linux.sh`). Vulkan/VAAPI decode and the Kirigami chrome
  are not in this tree; the deliverable is the X11 standalone host.

- **CLI absence (both).** No `adb`/`scrcpy` executable is downloaded,
  built, staged or executed on either path; the engine's adb operations go
  through the in-process `native/adb` library, and both verify scripts
  (`verify-win-native.sh`, `verify-linux.sh`) fail if a CLI is staged.
  The CDN/CI packaging for these two platforms (P4/P5) is still open —
  see §5.2 and `docs/adb-source-build.md` §§4–5.


---

## 5. Build & CI pipeline

### 5.1 Repositories/artifacts

```
third_party/
  pins.env                     # every version + checksum in one place
  scrcpy/                      # pinned upstream source (tarball, not submodule)
    patches/0001-embed-engine.patch
  sdl3/
    3.4.18.tar.gz.sha256
    patches/0001-pane-embedding.patch
  ffmpeg/
    build.sh                   # LGPL-only configure per platform
  adb/
    pins.env                   # AOSP tag/commit, nmeum tarball, MSYS2 patch set
build/engine/                  # out-of-tree CI outputs, never committed
```

### 5.2 CI matrix (GitHub Actions)

| Job | Runner | Outputs |
| --- | --- | --- |
| `deps-macos` | macOS 14/15 | FFmpeg LGPL dylibs, SDL3 (static), static protobuf/abseil (for adb) |
| `deps-linux` | ubuntu-22.04 container | FFmpeg/SDL3/protobuf static; glibc floor 2.35 |
| `deps-windows` | windows-2022 + MSYS2 UCRT64 | FFmpeg/static deps; AdbWinApi DLLs |
| `engine-macos` | macOS | universal `libandro_mirror` + adb (arm64/x86_64, lipo, sign) |
| `engine-linux` | ubuntu | `libandro_mirror.so` + adb (ldd allowlist) |
| `engine-windows` | windows | `andro_mirror.dll` + adb.exe + DLLs |
| `release` | — | `manifest.json`, sha256s, licences/notices, GitHub release assets |

Gates per job:

- `otool -L` / `ldd` / `objdump -p` allowlist (no `/opt/homebrew`, `/usr/local`,
  `/Users`, no non-system libs beyond bundled set).
- `adb help` golden sha256, `adb -P <free> start-server/devices/kill-server`,
  `adb mdns check`.
- Engine `--version`/library self-check + scrcpy-server/client version equality.
- `cargo-license`/`license-checker` output for adb mDNS Rust crates and any new deps.
- Double-build with `SOURCE_DATE_EPOCH` + `-ZERO_AR_DATE` and compare per-arch hashes
  (determinism gate; may initially be advisory).

### 5.3 App build integration

- `scripts/fetch-bundled-tools.sh` is replaced by `scripts/fetch-engine-deps.sh`:
  downloads **our** pinned release assets (by sha256) and stages
  `Contents/Resources/engine/` + `tools/adb`, never Google's zip.
- `scripts/verify-bundled-tools.sh` becomes `scripts/verify-engine.sh`: checks
  adb allowlist/version/help hash, engine library architecture, server/client match,
  licence/notice presence, and that no Google platform-tools NOTICE remains.
- `scripts/bundle-macos-tools.sh` (Xcode phase) copies/signs the engine + adb; same
  signing rules (universal slices re-signed after lipo).

---

## 6. Licensing & compliance

The app is **AGPL-3.0**, which is compatible with the dependency set. Compliance plan:

1. **adb (Apache-2.0, AOSP):** ship AOSP/third-party NOTICEs; remove
   `android-platform-tools-NOTICE.txt` and all "Google-signed/keeps Google signature"
   logic. libusb nuance: macOS/Windows can avoid LGPL static libusb (IOKit /
   `AdbWinApi`); Linux uses libusb — either bundle the dylib (LGPL dynamic, notices
   + source offer) or keep static and rely on AGPL source availability plus a written
   relink offer. Decide per platform.
2. **Mirror engine (scrcpy, Apache-2.0):** ship Apache-2.0 licence, our fork/modification
   notice (Apache-2.0 §4(b)), and the upstream NOTICE files for included AOSP-ish
   components (none in scrcpy itself).
3. **FFmpeg (LGPL-2.1+):** build **without** `--enable-gpl`/`--enable-version3`, ship it
   as dynamic libs, bundle LGPL text, copyright notices, exact source URLs/tarball
   hashes and our FFmpeg build script; provide a written relink/source offer. Never
   ship Homebrew's GPL FFmpeg.
4. **SDL3 (zlib):** static link allowed; ship licence text and attribution.
5. **dav1d (BSD-2) / protobuf (BSD-3) / abseil (Apache-2.0) / brotli (MIT) / lz4
   (BSD-2) / zstd (BSD-3) / fmt (MIT) / Rust crates (MIT/Apache-2.0):** generate a
   `THIRD-PARTY-NOTICES.md` from pinned builds in CI and bundle it (plus printer-friendly
   licence files) with the app.
6. **AndroLaunch (AGPL-3.0):** bundle the app `LICENSE`, a source offer with the exact
   commit/tag, and surface it in About. Public repo + release source tarball is the
   corresponding source.
7. **Gate:** CI fails if a shipped executable links an unlisted library, if a licence
   file referenced by the manifest is missing, or if Google platform-tools artefacts
   remain in the bundle.

`docs/bundled-tools.md` gets a migration banner pointing at this plan until the
prebuilt path is removed.

---

## 7. Phased roadmap

Estimates assume one experienced engineer; parallel work can compress calendar time.
The critical decision is Phase 1 shape (see §9).

| Phase | Deliverable | Est. | Acceptance |
| --- | --- | --- | --- |
| **P0 (done)** | Research + spikes (this plan; adb parity build; scrcpy embed PoC; SDL3 pane patch) | done | Evidence in §4 |
| **P1 native libraries** | In-process adb module (`native/adb`: verified server thread + shell), engine build pipeline, FFmpeg LGPL + SDL3 source builds, pins/checksums, CI dependency allowlists | 1–2 wk | adb library runs in-process with no adb CLI/process; engine library builds from pinned source; no Google/prebuilt binary in the bundle |
| **P2 macOS native cutover** | In-process adb bridge for device discovery/shell; engine host + `MirrorWindowController` with custom chrome; mirror action routed to the engine; remaining surfaces (camera, notifications, transfer, pairing) still legacy | 3–4 wk | Device discovery and the main mirror run fully in-process (verified); no adb/scrcpy subprocess on the mirror path; remaining legacy call sites and async/multi-session still pending |
| **P3 macOS engine v1** | Session-tagged events + host pump, multi-session, pane embedding (SDL3 patch), camera/app-window cutover, audio/clipboard ownership, remove per-mirror Process code for normal path | 3–4 wk | ≥2 concurrent embedded mirrors; camera and app windows use engine or documented exception; no restart-to-change for window/quality |
| **P4 Windows** | Engine DLL + WinUI host window (child HWND; chrome outside video), adb source build (MSYS2 recipe), packaging/signing, tests | 3–5 wk | Windows custom mirror window on x64; adb from source passes parity/helps gates |
| **P5 Linux** | Standalone Qt/Kirigami app + engine (X11 first, Wayland subsurface/renderer second), adb source build in container, packaging | 3–5 wk | Custom mirror window on X11; Wayland documented/limited or supported via renderer; plasmoid launcher |
| **P6 release** | Remove prebuilt bundling + legacy launch paths, notices/source offer, notarization/signing, docs, migration guide | 1–2 wk | Clean-checkout release build uses only source-built deps; compliance gate green; docs updated |

Total ≈ **12–18 engineer-weeks** depending on multi-session/Windows/Linux scope and
hardware-decoder requirements. A reduced v1 (macOS only, one embedded mirror, no
camera/app-window cutover) is ≈ **4–6 weeks**.

---

## 8. Risks and mitigations

| Risk | Impact | Mitigation |
| --- | --- | --- |
| SDL3/AppKit main-thread, first-responder and focus semantics when embedding | Clicks/keys not delivered, window activation bugs | PoC already runs a host-driven pump; add input/focus soak tests in P2; fall back to frame-sink renderer if unstable |
| Multi-session refactor of scrcpy globals | schedule risk | P2 ships one embedded session; P3 owns refactor behind the same public API |
| Patching SDL3 for pane embedding | maintenance burden | Keep patch ≤150 lines, pin SDL version, add patch-apply CI, consider upstreaming |
| FFmpeg LGPL build/relink obligations | legal risk | dynamic libs + source offer + notices gate; legal review before P6 |
| adb static protobuf/abseil build | self-containment slips | CI builds static prefix; allowlist gate blocks release until clean |
| Windows WinUI child-HWND airspace/DPI | rewrite of chrome layout | P4 starts with chrome outside video rect; swap-chain path deferred |
| Wayland embedding | Linux scope explosion | ship X11 first; standalone Qt app; Wayland renderer as P5b |
| scrcpy-server build from source | Java/Gradle CI complexity | pin upstream JAR with checksum as a temporary explicit exception if needed |
| Binary size (FFmpeg dylibs, universal slices) | installer size | strip/visibility, per-arch packaging, measure; acceptable within ~100–150 MB target |
| Version bump cadence | security/compat drift | single pins file; 0.5–1 day bump runbook; CI parity gates |

---

## 9. Decisions needed (recommendations in bold)

1. **Frame shape:** dedicated **Mirror Window** (bold) vs mirror-as-pane inside the
   Hub vs both. This decides whether the SDL3 pane patch is needed for v1.
2. **v1 concurrency:** **one embedded mirror window; other sessions stock scrcpy**
   (bold) vs all embedded from day one.
3. **Engine strategy:** **fork scrcpy into an in-process C engine** (bold) vs own
   protocol client vs helper-process + shared textures.
4. **adb strategy:** **AOSP source via the nmeum CMake port + MSYS2 Windows patches**
   (bold) vs full Soong (Linux/Windows only) vs keep Google prebuilt with legal
   sign-off.
5. **Dependency build policy:** **build FFmpeg/SDL3/protobuf from pinned source in CI
   and vendor the outputs** (bold) vs consume distro/Homebrew packages at build time.
6. **Recording semantics:** **keep device-side capture for v1** (bold) vs
   frame-exact engine recording (needed for letterboxed/rotated output later).
7. **Linux product shape:** **standalone Qt/Kirigami app** (bold) vs keep trying to
   embed in the Plasma widget (not viable on Wayland).
8. **Wayland:** **X11 first, Wayland follow-up** (bold) vs Wayland required day one.
9. **Naming:** **rename existing "Frame Mode" to "App Windows"; new surface is
   "Mirror Window"** (bold) vs keep existing strings.
10. **AGPL intent:** confirm AndroLaunch stays AGPL-3.0 (matters for source-offer
    obligations and for how much licence bookkeeping the LGPL deps need). If the
    project intends to relicense later, that must be decided before vendoring engines.
11. **SDL3 patch policy:** **vendor the patch, pin SDL 3.4.18, add patch-apply CI**
    (bold) vs wait for upstream.

---

## 10. Appendix — source-level patch points

From the audit and spike (upstream v5.0.1 paths):

- `app/src/scrcpy.c:54-100` — `struct scrcpy` (becomes per-session context).
- `app/src/scrcpy.c:121-163` — blocking `event_loop` → pump/state machine.
- `app/src/scrcpy.c:164-202` — blocking `await_for_server` → async connect state.
- `app/src/scrcpy.c:377-378` — `static struct scrcpy scrcpy;` → heap instance.
- `app/src/screen.c:518-640` — `sc_screen_init` window creation; add native surface
  + host-authoritative geometry; skip `sc_sdl_set_window_size/position/show` when
  embedded.
- `app/src/screen.c:1264` — blocking disconnect → async.
- `app/src/util/sdl.c:sc_sdl_create_window` — add embedded window creation via SDL3
  properties (macOS/Windows/X11/Wayland).
- `app/src/events.c` / `sc_push_event` call sites (18) — session tagging.
- `app/src/input_manager.c` + `controller.c` — expose input injection entry points.
- `app/src/decoder.c`/`hwdec.c` — unchanged; keep VideoToolbox/D3D11/VAAPI paths.
- `app/src/options.c`/`cli.c` — split CLI parsing from engine options struct.

SDL3 pane patch: `spikes/artifacts/sdl3-embedding.patch` (host layout, view bounds,
no host-window resizing). scrcpy PoC patch:
`spikes/artifacts/scrcpy-embed-window-poc.patch`.

Platform hosts (§4.3): Windows WinUI host in
`../windows/AndroLaunch.WinUI/Native/` with MSYS2 builds in
`../windows/native/`; Linux Qt host in `../linux/AndroLaunch.Qt/`. The
Wayland `wl_surface` property and the Vulkan NativeSurface paths are the
documented gaps; neither is faked.

## 11. References

- Audit: `/tmp/mirror-ui-audit.md` (445 lines; repo map, 13 launch sites, feature
  matrix, per-platform cutover, milestones).
- scrcpy embedding research: `/tmp/scrcpy-embed-report.md` (469 lines; experiments
  E1–E10, session-refactor design, options matrix).
- adb research: [adb-source-build.md](adb-source-build.md) and
  `/tmp/aosp-adb-report.md` (437 lines; verified macOS build, Windows recipe, CI).
- Spike recordings: `docs/spikes/` (patches, screenshots, commands).
- Existing bundling work: [bundled-tools.md](bundled-tools.md).
