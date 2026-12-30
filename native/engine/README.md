# AndroLaunch Mirror Engine (`native/engine`)

In-process, subprocess-free scrcpy engine for AndroLaunch. The engine is a fork
of **scrcpy 5.0.1** compiled as `libandro_mirror.dylib`; it renders the device
screen into a native view owned by the host application and performs every adb
operation through a host-supplied callback vtable. The host backs that vtable
with [`native/adb`](../adb/), which embeds AOSP adb inside the same process.

There is **no `adb` executable, no `scrcpy` executable, no child process and no
scrcpy window** anywhere on the mirror path. `scripts/build.sh` gates the build
on that: the produced dylib must not reference `fork`/`execv*`/`posix_spawn`/
`system`/`popen`.

- Architecture and roadmap: [docs/mirror-engine-plan.md](../../docs/mirror-engine-plan.md)
- Embedding spike evidence: [docs/spikes/mirror-embedding-poc.md](../../docs/spikes/mirror-embedding-poc.md)

**Status (2026-11-11, engine 0.2): async session/pump API working on macOS.**
The host drives `andro_mirror_pump()` from its own AppKit run loop; live video
renders into an AndroLaunch-owned window, session callbacks update host chrome,
and `andro_mirror_stop()` ends the session cleanly. Verified on a USB device
(Xiaomi M2007J17I, Android 12):

| Surface | Evidence |
| --- | --- |
| display mirror, async pump, custom chrome | [engine-async-smoke.png](tests/artifacts/engine-async-smoke.png) |
| display mirror, blocking compat API | [engine-smoke.png](tests/artifacts/engine-smoke.png) |
| camera source (`video_source = CAMERA`) | [engine-camera-smoke.png](tests/artifacts/engine-camera-smoke.png) |
| `start_app = com.android.settings` | device `mResumedActivity = com.android.settings/.MainSettings` |

Remaining work is the multi-session refactor, the source-built LGPL dependency
chain, and the Windows/Linux surfaces — see
[Remaining work](#remaining-work).

## Layout

```
native/engine/
  pins.env                 # scrcpy/server/SDL3/FFmpeg/dav1d pins + sha256
  patches/                 # clean-upstream scrcpy 5.0.1 patch series (4 patches)
  include/andro_mirror.h   # stable C API (options, backend vtable, async session)
  src/andro_mirror.c       # session coroutine, options translation, pump/stop
  src/sc_process_stub.c    # no-subprocess replacement for scrcpy's process layer
  scripts/build.sh         # fetch + verify + patch + meson + dylib + smoke
  tests/embed_smoke.m      # AppKit host: blocking and async-pump modes
  tests/artifacts/         # smoke evidence (screenshots)
```

Everything under `.build-cache/` is regenerated and not committed:
`engine-src/` (pinned upstream + patches) and `build/engine/` (outputs).

## Build

```sh
# once, if the in-process adb library is not built yet:
native/adb/scripts/build.sh

# build the engine library + smoke harness (seconds after the first clone):
native/engine/scripts/build.sh --clean
```

`build.sh` is reproducible from `pins.env`:

1. downloads `scrcpy-v5.0.1.tar.gz`, verifies sha256
   `a24b996a…88ee5`, caches it in `.build-cache/native/engine-src/`;
2. extracts a clean tree (or re-extracts with `--clean`), applies
   `patches/000{1,2,3,4}-*.patch` in order, records a patch stamp;
3. verifies the bundled `scrcpy-server` sha256 (`764eb6f7…c536`) and that
   `libandro_adb.dylib` exists;
4. stages `native/engine/{include,src}` into the fork as `app/engine/`;
5. `meson setup --buildtype=release -Dcompile_server=false -Dstatic=false
   -Dusb=false -Dv4l2=false -Dengine_lib=true
   -Dprebuilt_server=<scrcpy-server>` then `ninja`;
6. compiles `tests/embed_smoke.m` against the new dylib and `native/adb`;
7. fails the build if the dylib references a process-spawning API.

Outputs:

```
.build-cache/native/build/engine/app/libandro_mirror.dylib
.build-cache/native/build/engine/app/scrcpy            # patched CLI, reference only
.build-cache/native/build/engine/embed_smoke
```

Homebrew/SDK **dynamic** dependencies are used for this development milestone
(`ffmpeg` 9.x, `sdl3` 3.4.16). The shipped engine must link our own LGPL FFmpeg
build and the pinned SDL 3.4.18.

## Async session API (engine 0.2)

```c
enum andro_mirror_state {
    ANDRO_MIRROR_STATE_IDLE, CONNECTING, STREAMING,
    STOPPED, DISCONNECTED, ERROR
};

struct andro_mirror_callbacks {
    void *userdata;
    void (*on_state_changed)(void *, enum andro_mirror_state state);
    void (*on_device_connected)(void *, const char *device_name);
    void (*on_finished)(void *, int result);
};

andro_mirror *m = andro_mirror_create(&options, &backend, view, &callbacks);
// ... from the host main run loop (60 Hz timer / CVDisplayLink / NSView draw):
int pump = andro_mirror_pump(m, 0);       /* ACTIVE or FINISHED */
andro_mirror_stop(m);                     /* from any thread */
while (!andro_mirror_is_finished(m)) andro_mirror_pump(m, 100);
andro_mirror_destroy(m);
```

- `andro_mirror_create()` is fast: it validates/copies options, installs the
  adb backend, starts the fork's session state machine and returns once the
  session is waiting for the device connection. Device discovery, server push,
  tunnel setup and the device-server launch continue on scrcpy's existing
  worker thread.
- `andro_mirror_pump(session, timeout_ms)` is the only function that drives
  SDL. `timeout_ms == 0` processes pending events and returns immediately;
  `> 0` waits up to that long; `< 0` blocks until the session finishes.
- `andro_mirror_stop()` is thread-safe and idempotent; the session ends on the
  next pump. Window close, SIGTERM and app quit should call it.
- `andro_mirror_result()`, `andro_mirror_state()`, `andro_mirror_device_name()`
  and `andro_mirror_is_finished()` expose the session outcome.
- Callbacks run synchronously inside `pump()`, so they may update AppKit chrome
  directly. No AppKit types cross the C boundary.

### App integration sketch

```swift
// Swift: timer / display link on the main thread
let callbacks = andro_mirror_callbacks(
    userdata: Unmanaged.passUnretained(self).toOpaque(),
    on_state_changed: { ctx, state in /* update chrome */ },
    on_device_connected: { ctx, name in /* show device */ },
    on_finished: { ctx, result in /* close window */ })

session = andro_mirror_create(&options, &backend, view, &callbacks)

timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { _ in
    if andro_mirror_pump(session, 0) == ANDRO_MIRROR_PUMP_FINISHED {
        andro_mirror_destroy(session)
    }
}
```

### THREADING CONTRACT

| Call | Thread | Notes |
| --- | --- | --- |
| `andro_mirror_create` | host main thread | runs SDL_Init(EVENTS) and the fork's fast setup |
| `andro_mirror_pump` | host main thread | performs `SDL_WaitEventTimeout()`; SDL/Cocoa/AppKit main-thread rules satisfied |
| `andro_mirror_destroy` | host main thread | may pump the shutdown sequence |
| `andro_mirror_stop` / `request_stop` | any thread | flag + SDL_EVENT_QUIT wake |
| callbacks | main thread, inside `pump` | safe for AppKit/SwiftUI updates |
| adb backend callbacks | scrcpy worker thread + main thread | must be thread-safe (see vtable) |
| scrcpy server thread | internal worker | push/tunnel/device-server launch (unchanged) |

### How the async pump works (implementation contract)

scrcpy's fork is a blocking program: it awaits the device in `SDL_WaitEvent()`
and then runs a blocking SDL event loop. Rewriting that into a hand-written
state machine would mean splitting a ~700-line function and re-validating its
teardown ordering. Instead patch 0004 adds one seam,
`sc_sdl_wait_event()` / `sc_sdl_notify_connected()`. With no hook installed
(stock CLI) it is exactly `SDL_WaitEvent()`.

The engine installs a hook and runs the fork's entry point **inside a ucontext
coroutine on the host main thread**. At every event wait the coroutine
suspends back to `andro_mirror_pump()`, which executes `SDL_WaitEventTimeout()`
on the real main stack and then resumes the coroutine with the next event.
Every SDL/AppKit call still runs on the main OS thread; only the call stack
differs. Consequences:

- host AppKit timers, chrome and animations keep running while the mirror is
  live (the smoke updates its chrome from callbacks while pumping);
- no scrcpy code was rewritten, so its protocol/decoder/input/teardown logic
  stays upstream;
- `ucontext` is deprecated on macOS (but functional on arm64 and used by many
  runtimes). If Apple removes it, the fallback is the state-machine refactor
  tracked in the roadmap; the public API would not change.

## Session options

All strings are copied by `create()`; callers may free them immediately.
New fields are additive. The four feature toggles are **disable flags** so that
zero-initialised option structs keep the v1 defaults (video, window, input and
clipboard on).

| Field | Meaning |
| --- | --- |
| `serial` | required adb serial |
| `server_path` | required host path of `scrcpy-server` (engine pushes it) |
| `max_size`, `max_fps`, `video_bit_rate` | stream size/fps/bitrate (0 = default) |
| `audio` | enable audio capture/playback (default off) |
| `force_adb_forward` | skip reverse-tunnel preference |
| `time_limit_ms` | engine-side watchdog (`0` = none; host stop is preferred) |
| `log_level` | `ANDRO_MIRROR_LOG_*` |
| `video_source` | `DISPLAY` (default) or `CAMERA` |
| `camera_facing` | `ANY`/`FRONT`/`BACK`/`EXTERNAL` |
| `camera_id`, `camera_size`, `camera_ar`, `camera_fps`, `camera_zoom`, `camera_torch` | camera selection/format (scrcpy syntax) |
| `start_app` | launch this package after connecting (App Window surface) |
| `new_display` | create a virtual display (e.g. `"1280x720/240"`) |
| `flex_display` | let the virtual display follow the host view size |
| `window_title` | chrome/log hint (embedded sessions never rename the host window) |
| `no_control` | disable input injection |
| `no_video` | disable video rendering |
| `no_window` | headless session (audio/clipboard only; `native_view` may be NULL) |
| `disable_clipboard_autosync` | disable bidirectional clipboard sync |

Audio source is resolved without the CLI: camera sessions use `MIC`, display
sessions use `OUTPUT` when `audio` is on.

**Clipboard-only session feasibility:** `no_window = true` (with
`no_video = true` if no audio is wanted) is a supported engine configuration —
scrcpy initializes SDL video for clipboard sync and runs its event loop without
a screen. It is implemented and documented but not device-tested in this round
(it needs a host clipboard bridge; the smoke keeps a window session).

## States and callbacks

| State | Meaning |
| --- | --- |
| `CONNECTING` | device discovery / server push / tunnel / device-server launch |
| `STREAMING` | connected; video (and optional audio) decoding |
| `STOPPED` | finished normally (host stop / time limit) |
| `DISCONNECTED` | device went away |
| `ERROR` | session failed (see `andro_mirror_last_error()` / engine log) |

`on_device_connected` reports the model name scrcpy got from the device.
`on_finished` reports `ANDRO_MIRROR_OK`, `ANDRO_MIRROR_DISCONNECTED` or a
negative error.

## Compatibility API (v1, still supported)

```c
int rc = andro_mirror_run(&options, &backend, view);   /* create + pump + destroy */
andro_mirror_request_stop();                           /* v1 global stop */
andro_mirror_is_running();
```

`andro_mirror_run()` is implemented on top of the async API and keeps v1
semantics (blocking, one session). The smoke harness's default mode exercises
it.

### ABI changes from engine 0.1

- `ANDRO_MIRROR_ABI_VERSION` is now **2**.
- `struct andro_mirror_options` **grew** (camera/app-window/window toggles
  appended). Source-compatible for designated initializers; binary-compatible
  only if the caller is rebuilt. The appended toggles are inverted ("no_*") so
  a zero-initialised struct keeps v1 behaviour.
- All v1 functions and result codes are unchanged; `andro_mirror_run()` no
  longer requires the caller to see a blocking-only implementation.
- New symbols: `andro_mirror_create/pump/stop/destroy/result/state/
  device_name/is_finished`, `andro_mirror_callbacks`, `andro_mirror_state`.

## Host ownership of the window

The host creates, shows, sizes, moves and closes its window; the engine only
renders into the view. When embedded, the patch removes scrcpy's geometry,
visibility and fullscreen authority:

- no `SDL_ShowWindow`/`SDL_HideWindow`/`SDL_SetWindowSize`/`SDL_SetWindowPosition`
  / `SDL_SetWindowFullscreen`, no aspect-ratio lock, no icon/title changes;
- no auto-resize when the video frame size changes (the host layout wins);
- the video viewport follows the host view bounds (resize/rotate still render
  correctly, including pixel-density changes).

The host's `NSWindow` delegate is owned by SDL while the session runs (SDL wraps
the host window and returns `NO` from `windowShouldClose:`, emitting
`SDL_EVENT_QUIT` instead). Host chrome must therefore be added *after* the
engine has created its rendering subview — the async smoke does this from
`on_state_changed(STREAMING)`/`on_device_connected`; the blocking smoke uses a
0.7 s run-loop timer. The host should restore its own delegate after the
session ends.

## Adb backend vtable

```c
struct andro_mirror_adb_backend {
    void *userdata;
    int (*start_server)(void *);
    int (*kill_server)(void *);
    int (*forward)(void *, const char *serial, uint16_t port, const char *socket);
    int (*forward_remove)(void *, const char *serial, uint16_t port);
    int (*reverse)(void *, const char *serial, uint16_t port, const char *socket);
    int (*reverse_remove)(void *, const char *serial, const char *socket);
    int (*push)(void *, const char *serial, const char *local, const char *remote);
    int (*install)(void *, const char *serial, const char *local);
    int (*execute)(void *, const char *const argv[], char **out_stdout,
                   char **out_stderr, int *out_exit_code);
    void (*free_string)(void *, char *);
};
```

All callbacks return 0 on success and are called from engine threads (the
scrcpy server thread and the main thread), so they must be thread-safe.
`execute()` receives the adb arguments *without* the adb executable and must
block until the command completes, like the adb CLI; `devices -l` output must
include the usual `List of devices attached` header (scrcpy parses CLI output).
The engine uses `execute()` for device selection, `getprop`/`ip route` if a
future option needs them, and — on a worker thread — the long-running device
server launch. The smoke maps all of this onto `native/adb`:

| callback | native/adb call |
| --- | --- |
| devices / execute `devices -l` | `andro_adb_devices` |
| forward / reverse (+remove) | `andro_adb_forward` / `andro_adb_reverse` (+remove) |
| push scrcpy-server | `andro_adb_push` |
| execute `-s S shell …` | `andro_adb_shell` |
| start/kill-server | no-op: the host owns the embedded adb server |

## Patch series

Generated against a clean scrcpy 5.0.1 tree, applied with `patch -p1` in order:
each patch's header documents every hunk.

1. **0001-embedded-native-surface-and-engine-options.patch** — native-view
   window creation (`util/sdl.{c,h}`), embedded screen behaviour
   (`screen.{c,h}`), engine option plumbing (`options.h`, `scrcpy.c`).
2. **0002-host-adb-backend.patch** — backend dispatch in `adb.{c,h}`, the new
   `adb_process.c` (host-thread vs subprocess command handles), and
   `server.{c,h}`: server jar path from options, server launch through
   `sc_adb_process_*`, and tunnel lifetime adjusted for the serialized
   in-process adb client.
3. **0003-engine-library-build.patch** — meson `engine_lib` option, source-list
   split (CLI `main.c`/subprocess layer vs engine library) and the
   `libandro_mirror` target.
4. **0004-async-pump-and-session-events.patch** — `sc_sdl_wait_event()` /
   `sc_sdl_notify_connected()` seam (`util/sdl.{c,h}`, `scrcpy.c`,
   `screen.c`), per-run session-context reset and one-time `atexit(SDL_Quit)`.

The engine library target links `src/sc_process_stub.c` instead of
`src/util/process.c` + `src/sys/*/process.c`, so the mirror engine contains no
subprocess code at all, not merely "does not call it".

## Run the smoke against a device

Prerequisite (USB device, adb daemon authorized). **Stop any external adb
server first** — a system/IDE adb server claims the USB interface and the
in-process server then sees no device:

```sh
.build-cache/bundled-tools/tools/adb kill-server   # only as cleanup, not the engine path

native/engine/scripts/build.sh --clean
SMOKE=.build-cache/native/build/engine/embed_smoke
SERVER=.build-cache/bundled-tools/tools/scrcpy-server

# async pump (host run loop + 60 Hz pump + callbacks): what the app uses
$SMOKE --server $SERVER --serial 9ce66ab6 --duration 25 --async

# blocking compatibility path
$SMOKE --server $SERVER --serial 9ce66ab6 --duration 10

# camera surface
$SMOKE --server $SERVER --serial 9ce66ab6 --duration 20 --async --camera

# app window surface (launches an app after connecting)
$SMOKE --server $SERVER --serial 9ce66ab6 --duration 12 --async \
    --start-app com.android.settings

# two sequential sessions in one process
$SMOKE --server $SERVER --serial 9ce66ab6 --duration 8 --async --sessions 2
```

What happens: the smoke starts the in-process adb server on a private port
(default 5041) and discovers the USB serial through it; creates and shows an
`NSWindow` with custom chrome; in async mode creates the session and drives
`andro_mirror_pump()` from a 60 Hz `NSTimer` inside `[NSApp run]`; the engine
pushes `scrcpy-server` (file-sync), establishes the reverse tunnel and launches
the device server through `execute()`; scrcpy's Metal renderer decodes
VideoToolbox frames into the host view; the state/connected callbacks update
the chrome label; a 10 Hz timer enforces `--duration` by calling
`andro_mirror_stop()`.

Observed (async, USB Xiaomi M2007J17I / Android 12; screenshot captured with
`screencapture -x -l <window-id>` while the session was live):

```
[smoke] andro-mirror/0.2.0 (scrcpy 5.0.1)
[smoke] in-process adb server port=5041 (andro-adb/1 …)
[smoke] device serial=9ce66ab6
WINDOW_ID=2766
[smoke] running engine: … mode=async-pump sessions=1
[smoke] async session 1/1: create
INFO: ADB device found:  -->   (usb)  9ce66ab6  device  M2007J17I
INFO: Renderer: metal
INFO: Video decoding: videotoolbox
INFO: Texture (VideoToolbox): 1080x2400
[server] INFO: Device: [Xiaomi] Xiaomi M2007J17I (Android 12)
[smoke] async duration reached: andro_mirror_stop()
[smoke] async session 1 finished: result=0
[smoke] engine returned 0
SMOKE_RESULT=0
```

Chrome label during the session: `streaming · M2007J17I · host-pumped`.
Camera run reported `[server] INFO: Using camera '0'` and a 2400×1080 texture
(the device's MediaCodec retried twice with scrcpy's downsize-on-error path
before rendering; screenshot in `tests/artifacts/engine-camera-smoke.png`).
`--start-app com.android.settings` left the device with
`mResumedActivity = com.android.settings/.MainSettings`.

Proof of "no subprocess" for a run:

```sh
nm -u .build-cache/native/build/engine/app/libandro_mirror.dylib \
  | grep -E '_(fork|vfork|execv|execve|execl|posix_spawn|system|popen)$'
# no output (build.sh fails if this is non-empty)
pgrep -P <embed_smoke pid>     # no children while mirroring
```

## Current limitations

1. **One session per process.** The fork still keeps `static struct scrcpy` and
   a process-global SDL event queue / main-thread dispatcher, so only one
   session can exist. Sequential sessions in one process work (verified with
   `--sessions 2`); concurrent sessions need the multi-session refactor
   documented at the end of `include/andro_mirror.h`.
2. **ucontext coroutine.** The pump relies on a deprecated (but functional)
   main-thread stack switch. The public API is designed so a future
   state-machine refactor is invisible to hosts.
3. **Device-server cancellation is best-effort.** `execute()` has no cancel
   callback, so a device server that does not exit after its sockets are closed
   cannot be killed from the engine; the command handle is abandoned and the
   session returns. The ADB tunnel is then deliberately left in place to avoid
   deadlocking the serialized in-process adb client. `native/adb` should grow a
   cancellable shell/file-sync stream to remove this.
4. **Serialized adb client (native/adb).** While the device-server shell runs,
   other adb calls block internally; the engine does all adb setup before the
   server starts and removes the tunnel afterwards, so this is invisible, but
   it constrains future multi-session/file-push work.
5. **adb command surface is CLI-shaped.** `execute()` must speak adb's CLI
   output format; the smoke adapts `native/adb` (e.g. the `devices -l` header).
   Long-running `execute()` captures the device server's stdout and prints it
   when the command ends, so server logs are not streamed live.
6. **Host window delegate ownership.** SDL takes the `NSWindow` delegate during
   the session; hosts add chrome after engine start and restore their delegate
   afterwards.
7. **Dynamic dev dependencies.** FFmpeg 9.x and SDL3 3.4.16 come from Homebrew
   for this milestone; release builds must link the pinned LGPL FFmpeg and SDL
   3.4.18 builds.
8. **macOS only.** `HWND`/X11 window creation branches are compile-guarded in
   patch 0001 but not built or tested.
9. **Untested in this round:** `new_display` (needs a newer Android on the
   test device), clipboard-only sessions, audio playback, recording, camera
   torch/zoom/torch beyond the tested default camera, input routing/focus soak.

## Remaining work

- Multi-session refactor (heap session context, session-tagged events,
  per-session pump routing, per-session adb backend selection) — plan in
  `include/andro_mirror.h`.
- `native/adb`: cancellable shell streams; typed install/tcpip/connect.
- Own dependency builds: LGPL FFmpeg dylibs, pinned SDL 3.4.18 (with the pane
  patch if the mirror becomes a pane), licences/notices + `otool -L` allowlist.
- App integration: wire the async API into `MirrorEngineService` /
  `MirrorWindowController` (state-driven chrome), then remove the stock-scrcpy
  launch path for the normal mirror flow.
- Windows child-HWND surface and Linux X11 (then Wayland) surfaces.
- Camera/virtual-display/audio/recording/input test matrix on more devices.
