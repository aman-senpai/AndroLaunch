# Spike: embedding scrcpy in an AndroLaunch-owned window

**Status:** Proof of concept (not production code). Two independent spikes on
2026-11-10 established that the architecture in
[mirror-engine-plan.md](../mirror-engine-plan.md) is feasible. Patches and
screenshots are kept in [artifacts/](artifacts/) so the work is reproducible.

Nothing in this folder is linked into the app or its build.

---

## 1. Goal

Verify, before committing to a multi-week engine refactor, that:

1. scrcpy 5.0.1 can be built from source with dynamic dependencies (no upstream
   prebuilt binary, no static FFmpeg/libusb).
2. scrcpy's video can render inside a native window **owned by our app**, with our
   own chrome drawn over/around it.
3. A host app can drive SDL's event pump from its own run loop (required for an
   in-process engine).
4. The known risks (SDL taking over the host window, host window resizing) are
   patchable with a small, contained diff.

## 2. Spike A — whole-window embedding (Lead)

Source tree: scrcpy 5.0.1, meson, dynamic Homebrew deps
(`ffmpeg 9.0.2`, `sdl3 3.4.16`, `libusb 1.0.30`), `-Dcompile_server=false`
with the bundled `scrcpy-server` as `-Dprebuilt_server`.

Changes (see [artifacts/scrcpy-embed-window-poc.patch](artifacts/scrcpy-embed-window-poc.patch)):

- `app/src/util/sdl.{c,h}` — `sc_sdl_create_window_embedded()`: build the SDL window
  with `SDL_CreateWindowWithProperties` and the platform-native property
  (`SDL_PROP_WINDOW_CREATE_COCOA_VIEW_POINTER` on macOS; HWND / X11 Window stubs for
  the other platforms).
- `app/src/screen.{c,h}` — a global embedded-view setter for the spike, use of the
  embedded window, and no-ops for SDL window size/position/show/fullscreen and
  auto-resize when embedded, so the host stays the geometry authority.
- `app/poc/embed_host.m` + meson static-library target — an AppKit host that creates
  a window with a custom header bar, passes its content view to the engine, and adds
  the chrome after SDL wraps the view (SDL calls `[nswindow setContentView:]`).
  `main()` is renamed to `scrcpy_cli_main` so the host can call it in-process.
- `meson.build`/`app/meson.build` — `objc` language and the `scrcpy_lib` +
  `embed-host` targets.

Result: the device mirrors inside our own `NSWindow`; the custom chrome bar with a
button renders above the video. Screenshot:
[artifacts/embedded-window-poc.png](artifacts/embedded-window-poc.png).

Commands (macOS, connected device):

```sh
meson setup /tmp/scrcpy-build --buildtype=release \
  -Dcompile_server=false -Dprebuilt_server=/path/to/scrcpy-server
ninja -C /tmp/scrcpy-build
ADB=/path/to/adb SCRCPY_SERVER_PATH=/path/to/scrcpy-server \
  /tmp/scrcpy-build/app/embed-host <device-serial>
```

Limitations found: SDL replaces the window's content view (so chrome is added after
the surface exists), the video fills the whole content area (chrome overlays it rather
than shrinking it), and the static `struct scrcpy` + global event loop mean only one
session per process with the stock code.

## 3. Spike B — pane embedding and the SDL3 patch (research teammate)

Independent experiments (`/tmp/scrcpy-research/`) on SDL 3.4.18 showed:

| ID | Experiment | Result |
| --- | --- | --- |
| E1 | scrcpy release binary links SDL/FFmpeg/dav1d/libusb statically | confirmed with `otool -L` |
| E2 | bundle ships no dependency licence texts | confirmed (only scrcpy Apache + platform-tools NOTICE) |
| E3 | scrcpy has no external video-sink/window-handle API | confirmed in `doc/develop.md`, `app/src/*` |
| E4 | scrcpy 5.0.1 builds from source with dynamic deps | ✅ 240 KB binary, seconds |
| E5 | stock SDL3 whole-window embedding on macOS | ✅ host content view/subviews survive |
| E6 | stock SDL3 **sub-view** embedding | ❌ reparents the view, covers the whole window |
| E7 | `SDL_SetWindowSize()` on an external SDL window | ❌ resizes the host `NSWindow` (900×632 → 700×432) |
| E8 | 133-line / 8-hunk SDL3 patch | ✅ host layout preserved, rendering confined to the pane, host window untouched |
| E9 | host-driven SDL pump (`NSTimer` at 60 Hz / `CVDisplayLink`) | ✅ SDL events delivered, host window alive |
| E10 | cross-process Windows `WndProc` subclassing for helper-process embedding | ❌ unsupported by Microsoft docs |

Artifacts:

- [artifacts/sdl3-embedding.patch](artifacts/sdl3-embedding.patch) — SDL 3.4.18 pane
  patch (host layout preserved, SDL window = subview bounds, no host-window resizes).
- [artifacts/sdl3-pane-embed-poc.png](artifacts/sdl3-pane-embed-poc.png) — patched
  sub-view embedding: video confined to a 600×500 region, chrome bar intact.

Conclusion: **whole-window** embedding works with stock SDL3 (fastest macOS MVP);
**pane** embedding needs the small vendored SDL patch (needed if the mirror becomes a
pane inside the Hub or a multi-pane layout). Host-driven pumping is the integration
model for the engine.

## 4. What this proves / does not prove

Proved:

- The engine can be built from source with dynamic dependencies.
- scrcpy can render into a host-owned AppKit surface, and host chrome can overlay it.
- The host run loop can pump SDL, which is the required lifecycle for an in-process
  library.
- The main SDL3 embedding bug is fixable with a small patch.

Not proved (production work remains):

- Multi-session support (needs the session-tagged event/pump refactor of scrcpy's
  globals; the PoC is single-session).
- Input/focus/keyboard-capture correctness under the host's event routing.
- Audio ownership and per-session routing.
- Camera preview and per-app windows through the engine.
- Windows child-HWND and Linux/X11/Wayland surface glue.
- FFmpeg LGPL dynamic build and licence/notice packaging (planned).
- Camera/app-window cutover and removal of the stock-scrcpy launch paths.

## 5. Reproduce

The patches target upstream scrcpy 5.0.1 and SDL 3.4.18; apply them to clean upstream
tarballs:

```sh
tar xzf scrcpy-5.0.1.tar.gz
patch -p1 -d scrcpy-5.0.1 < artifacts/scrcpy-embed-window-poc.patch

tar xzf SDL-release-3.4.18.tar.gz
patch -p1 -d SDL-release-3.4.18 < artifacts/sdl3-embedding.patch
```

The PoC host is single-session and macOS-only; it is evidence, not a shippable
component. See [mirror-engine-plan.md](../mirror-engine-plan.md) for the production
design.
