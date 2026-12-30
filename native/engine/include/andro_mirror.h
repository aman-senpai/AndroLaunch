/*
 * andro_mirror.h — AndroLaunch in-process mirror engine (scrcpy-derived).
 *
 * The engine renders the device screen into a native view owned by the host
 * application (an NSView on macOS, HWND on Windows, X11/Wayland surface on
 * Linux). It never creates, shows, hides, resizes or moves a host window, and
 * it never executes an `adb` or `scrcpy` program: every adb operation goes
 * through the host-supplied backend vtable below (AndroLaunch wires it to the
 * in-process `native/adb` library).
 *
 * Two ways to run a session:
 *
 *   Async (recommended, what the app uses):
 *     andro_mirror *m = andro_mirror_create(&options, &backend, view, &cbs);
 *     // from the host main run loop, e.g. a 60 Hz timer / display link:
 *     while (andro_mirror_pump(m, 0) == ANDRO_MIRROR_PUMP_ACTIVE) { ... }
 *     andro_mirror_stop(m);
 *     andro_mirror_destroy(m);
 *
 *   Blocking (kept for tests and simple hosts):
 *     int rc = andro_mirror_run(&options, &backend, view);
 *
 * THREADING CONTRACT
 * ------------------
 *  - andro_mirror_create/pump/destroy and andro_mirror_run must be called from
 *    the host UI/main thread (the AppKit main thread on macOS).
 *  - andro_mirror_stop / andro_mirror_request_stop may be called from any
 *    thread. They only request a stop; the session ends during pump().
 *  - Callbacks are invoked synchronously from andro_mirror_pump() (therefore on
 *    the main thread); they may call the engine API except create/destroy of
 *    the same session.
 *  - The engine uses no threads of its own for SDL: SDL video/event calls run
 *    inside pump(), on the main thread. scrcpy's device-server thread (adb
 *    push/tunnel/server launch) is internal to the fork and unchanged.
 *
 * HOW THE ASYNC PUMP WORKS (implementation contract)
 * --------------------------------------------------
 *  scrcpy's fork is written as a blocking program: it awaits the device
 *  connection in SDL_WaitEvent() and then runs a blocking SDL event loop. To
 *  keep that code (and its protocol/decoder/input logic) intact while exposing
 *  an async API, the engine runs the fork's entry point inside a coroutine on
 *  the host main thread. At the two points where the fork would block on
 *  sc_sdl_wait_event(), the coroutine suspends and returns control to
 *  andro_mirror_pump(); pump() performs the actual SDL_WaitEventTimeout() (on
 *  the real main stack, so SDL/Cocoa see their normal main thread) and resumes
 *  the coroutine with the next event. All SDL/AppKit work therefore happens on
 *  the main thread.
 *
 * C ABI: consumed from Swift (bridging header), C# (P/Invoke) and Qt.
 */
#ifndef ANDRO_MIRROR_H
#define ANDRO_MIRROR_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * Engine ABI version. Version 4 adds the audio output routing option.
 * Bump when struct layouts or semantics change.
 */
#define ANDRO_MIRROR_ABI_VERSION 4

/* ------------------------------------------------------------------------- */
/* Results and states                                                         */
/* ------------------------------------------------------------------------- */

enum {
    /* Session ran and ended normally (host requested stop, time limit). */
    ANDRO_MIRROR_OK = 0,

    /* The session ended because the device disconnected. */
    ANDRO_MIRROR_DISCONNECTED = 1,

    /* Generic failure (connection, decoder, SDL, invalid state). */
    ANDRO_MIRROR_ERROR = -1,
    ANDRO_MIRROR_ERROR_INVALID_ARGUMENT = -2,
    /* A session is already running in this process. */
    ANDRO_MIRROR_ERROR_BUSY = -3,
    /* No adb backend was supplied or it lacks a required callback. */
    ANDRO_MIRROR_ERROR_NO_BACKEND = -4,
    /* The engine could not start the device server (push/tunnel/launch). */
    ANDRO_MIRROR_ERROR_SERVER = -5,
};

enum andro_mirror_state {
    /* Created but not started (transient; create() starts connecting). */
    ANDRO_MIRROR_STATE_IDLE = 0,
    /* Device discovery, server push, tunnel and device-server launch. */
    ANDRO_MIRROR_STATE_CONNECTING = 1,
    /* Device server connected; video (and optionally audio) is being decoded. */
    ANDRO_MIRROR_STATE_STREAMING = 2,
    /* Session finished normally (host stop, time limit). */
    ANDRO_MIRROR_STATE_STOPPED = 3,
    /* Session finished because the device disconnected. */
    ANDRO_MIRROR_STATE_DISCONNECTED = 4,
    /* Session finished with an error. */
    ANDRO_MIRROR_STATE_ERROR = 5,
};

enum andro_mirror_pump_result {
    /* The session is alive; keep calling pump from the host run loop. */
    ANDRO_MIRROR_PUMP_ACTIVE = 0,
    /* The session finished; read andro_mirror_result(), then destroy. */
    ANDRO_MIRROR_PUMP_FINISHED = 1,
};

/* ------------------------------------------------------------------------- */
/* Options                                                                    */
/* ------------------------------------------------------------------------- */

/*
 * Log levels, ordered from most to least verbose. The values match scrcpy's
 * internal enum so the engine can forward them without a translation table.
 */
enum andro_mirror_log_level {
    ANDRO_MIRROR_LOG_VERBOSE = 0,
    ANDRO_MIRROR_LOG_DEBUG = 1,
    ANDRO_MIRROR_LOG_INFO = 2,
    ANDRO_MIRROR_LOG_WARN = 3,
    ANDRO_MIRROR_LOG_ERROR = 4,
};

enum andro_mirror_video_source {
    /* Mirror the device display (default). */
    ANDRO_MIRROR_VIDEO_SOURCE_DISPLAY = 0,
    /* Capture a device camera instead of the display. */
    ANDRO_MIRROR_VIDEO_SOURCE_CAMERA = 1,
};

enum andro_mirror_camera_facing {
    ANDRO_MIRROR_CAMERA_FACING_ANY = 0,
    ANDRO_MIRROR_CAMERA_FACING_FRONT = 1,
    ANDRO_MIRROR_CAMERA_FACING_BACK = 2,
    ANDRO_MIRROR_CAMERA_FACING_EXTERNAL = 3,
};

/* ------------------------------------------------------------------------- */
/* Session callbacks (C ABI; no AppKit types)                                 */
/* ------------------------------------------------------------------------- */

/*
 * Session state/events. Callbacks are optional and are invoked from
 * andro_mirror_pump() on the host main thread. `userdata` is the value from the
 * callbacks struct passed to andro_mirror_create().
 */
struct andro_mirror_callbacks {
    void *userdata;

    /*
     * Session state changed. Called for CONNECTING, STREAMING and one final
     * state (STOPPED / DISCONNECTED / ERROR). Initial CONNECTING is delivered
     * by the first pump after create().
     */
    void (*on_state_changed)(void *userdata, enum andro_mirror_state state);

    /*
     * The device server is connected and streaming is starting. `device_name`
     * is the model/name the device reported (never NULL; may be empty).
     */
    void (*on_device_connected)(void *userdata, const char *device_name);

    /* Session finished. `result` is one of the ANDRO_MIRROR_* result codes. */
    void (*on_finished)(void *userdata, int result);
};

/* ------------------------------------------------------------------------- */
/* Session options                                                            */
/* ------------------------------------------------------------------------- */

/*
 * All string pointers are copied by andro_mirror_create(): the caller may free
 * them as soon as create() returns.
 */
struct andro_mirror_options {
    /*
     * Device serial exactly as returned by adb (required). For a wireless
     * device this is the mDNS or `ip:port` serial.
     */
    const char *serial;

    /*
     * Host path of the scrcpy-server jar to push to the device (required).
     * AndroLaunch bundles it next to the engine; the engine pushes it with the
     * supplied adb backend and launches it in-process (no scrcpy CLI).
     */
    const char *server_path;

    /* Maximum video dimension in pixels (0 = device native size). */
    uint16_t max_size;

    /* Maximum frame rate (0 = unlimited, scrcpy/server default). */
    uint16_t max_fps;

    /* Video bit rate in bits per second (0 = server default, 8 Mbps). */
    uint32_t video_bit_rate;

    /* Enable audio capture/playback for this session (default: false). */
    bool audio;

    /*
     * Force the `adb forward` tunnel instead of `adb reverse`. Leave false to
     * let the engine prefer reverse and fall back to forward when the backend
     * reports reverse as unsupported.
     */
    bool force_adb_forward;

    /*
     * Abort the session after this many milliseconds (0 = unlimited). This is
     * the engine equivalent of scrcpy's --time-limit; it exists for automated
     * smoke tests and for host-side watchdog policies.
     */
    uint32_t time_limit_ms;

    /* Engine log level. */
    enum andro_mirror_log_level log_level;

    /* ---- stream source -------------------------------------------------- */

    /* Display mirror (default) or camera capture. */
    enum andro_mirror_video_source video_source;

    /* Camera selection (only used when video_source == CAMERA). */
    enum andro_mirror_camera_facing camera_facing;
    const char *camera_id;    /* exact camera id, optional */
    const char *camera_size;  /* e.g. "1920x1080", optional */
    const char *camera_ar;    /* e.g. "16:9", optional */
    uint16_t camera_fps;      /* 0 = default */
    const char *camera_zoom;  /* e.g. "2.0x", optional (scrcpy syntax) */
    bool camera_torch;        /* enable camera torch if available */

    /* ---- virtual display / app window ---------------------------------- */

    /*
     * Launch this app package on the device after connecting (scrcpy's
     * --start-app). Used by the App Window surface.
     */
    const char *start_app;

    /*
     * Create a new virtual display instead of mirroring the main display
     * (scrcpy's --new-display, e.g. "1280x720/240"). Needs a recent Android.
     */
    const char *new_display;

    /* Let the new virtual display resize itself with the host window. */
    bool flex_display;

    /*
     * Window title hint (scrcpy's --window-title). Embedded sessions never set
     * the host window title; exposed for host chrome/logging and future
     * compositor surfaces.
     */
    const char *window_title;

    /* ---- feature toggles ----------------------------------------------- */
    /*
     * These are "disable" flags on purpose: zero-initialised option structs
     * keep the v1 defaults (video on, window on, input on, clipboard on), so
     * existing embedders do not change behaviour when they recompile against
     * this header.
     */

    /* Disable input injection (default: enabled). Required for start_app and
     * clipboard sync; disabling it turns the session into a passive viewer. */
    bool no_control;

    /* Disable video decoding/rendering (default: video enabled). */
    bool no_video;

    /*
     * Do not create a host view session (default: window enabled). Use for
     * headless/audio-only or clipboard-only sessions; `native_view` may then
     * be NULL and video rendering is disabled automatically.
     */
    bool no_window;

    /* Disable bidirectional clipboard sync (default: enabled). */
    bool disable_clipboard_autosync;

    /* Capture transform: 0/90/180/270, flip variants, optional @ lock. */
    const char *capture_orientation;
    const char *record_path; /* .mp4 or .mkv container, optional */
    bool turn_screen_off;
    bool no_keyboard;
    /* Host forwards input explicitly; suppress duplicate SDL native input. */
    bool host_input;
    /* Route audio to the separately installed BlackHole 2ch loopback. */
    bool audio_to_blackhole;
};

/* ------------------------------------------------------------------------- */
/* Host adb backend                                                           */
/* ------------------------------------------------------------------------- */

/*
 * The engine performs every adb operation through this vtable. AndroLaunch
 * backs it with the in-process `native/adb` library; nothing in the engine
 * forks or execs a process.
 *
 * Conventions:
 *  - All callbacks return 0 on success and a negative value on failure.
 *  - Callbacks are invoked from engine worker threads (scrcpy's server thread)
 *    and from the host main thread during pump(); they must be thread-safe and
 *    must not call back into the engine.
 *  - `serial` is always the serial from andro_mirror_options.serial.
 *  - Strings returned by `execute` are released with free_string when set,
 *    otherwise with free(3).
 */
struct andro_mirror_adb_backend {
    /* Host context passed as the first argument of every callback. */
    void *userdata;

    int (*start_server)(void *userdata);
    int (*kill_server)(void *userdata);

    /*
     * adb forward [--remove] <serial> tcp:<local_port> localabstract:<name>
     */
    int (*forward)(void *userdata, const char *serial, uint16_t local_port,
                   const char *device_socket_name);
    int (*forward_remove)(void *userdata, const char *serial,
                          uint16_t local_port);

    /*
     * adb reverse [--remove] <serial> localabstract:<name> tcp:<local_port>
     */
    int (*reverse)(void *userdata, const char *serial, uint16_t local_port,
                   const char *device_socket_name);
    int (*reverse_remove)(void *userdata, const char *serial,
                          const char *device_socket_name);

    /*
     * adb push <serial> <local_path> <remote_path>
     */
    int (*push)(void *userdata, const char *serial, const char *local_path,
                const char *remote_path);

    /*
     * adb install -r <serial> <local_path>
     */
    int (*install)(void *userdata, const char *serial, const char *local_path);

    /*
     * Run an arbitrary adb command and capture its output.
     *
     * `argv` is the argument vector WITHOUT the adb executable and is
     * NULL-terminated, e.g. {"devices", "-l"} or
     * {"-s", serial, "shell", "getprop", "ro.build.version.sdk"}. The callback
     * must block until the command completes, including long-running commands
     * (the device server), and must write heap-allocated NUL-terminated
     * stdout/stderr when the out parameters are non-NULL.
     * `*out_exit_code` receives the exit status (0 on success).
     *
     * `devices -l` output must include the standard "List of devices attached"
     * header, because the engine parses adb CLI output.
     */
    int (*execute)(void *userdata, const char *const argv[],
                   char **out_stdout, char **out_stderr, int *out_exit_code);

    /* Release a string returned by execute(). NULL -> free(3). */
    void (*free_string)(void *userdata, char *string);
};

/* ------------------------------------------------------------------------- */
/* Async session API                                                          */
/* ------------------------------------------------------------------------- */

typedef struct andro_mirror andro_mirror;

/*
 * Create a session. Fast: it validates options, copies strings, installs the
 * adb backend and starts the engine state machine up to the first wait (device
 * discovery/push/tunnel/server launch continue on the fork's worker thread).
 * Must be called from the host main thread.
 *
 * native_view    Host-owned view receiving the video (NSView* on macOS; HWND /
 *                X11 Window for the ports). Required when options->window and
 *                options->video are true; may be NULL for a clipboard-only or
 *                headless session.
 * callbacks      Optional state/event callbacks (invoked from pump).
 *
 * Returns NULL on failure; andro_mirror_last_error() has the reason. Only one
 * session can exist per process in this milestone.
 */
andro_mirror *
andro_mirror_create(const struct andro_mirror_options *options,
                    const struct andro_mirror_adb_backend *backend,
                    void *native_view,
                    const struct andro_mirror_callbacks *callbacks);

/*
 * Advance the session, from the host main run loop.
 *
 * timeout_ms < 0  block until the session finishes (pump returns FINISHED)
 * timeout_ms == 0 process pending SDL events and return immediately
 * timeout_ms > 0  wait up to timeout_ms for events, then return
 *
 * This is the only function that drives SDL's event loop; host chrome and
 * AppKit timers keep running while it waits (SDL pumps the Cocoa run loop).
 * Returns ANDRO_MIRROR_PUMP_ACTIVE or ANDRO_MIRROR_PUMP_FINISHED.
 */
int
andro_mirror_pump(andro_mirror *session, int timeout_ms);

/*
 * Request a clean stop. Thread-safe, idempotent, a no-op after the session
 * finished. The session ends on the next pump() call.
 */
void
andro_mirror_stop(andro_mirror *session);

/* Final result once andro_mirror_pump() returned FINISHED (else ANDRO_MIRROR_OK). */
int
andro_mirror_result(const andro_mirror *session);

/* Current state. */
enum andro_mirror_state
andro_mirror_state(const andro_mirror *session);

/* Device name reported after connecting, or "" before that. */
const char *
andro_mirror_device_name(const andro_mirror *session);

/* True once the session finished (call andro_mirror_destroy next). */
bool
andro_mirror_is_finished(const andro_mirror *session);

/*
 * Main-thread native input. Coordinates are logical points in the embedded
 * view, top-left origin; scrcpy applies Retina scaling, letterboxing and rotation.
 * Key codes use USB HID usages (SDL scancodes), modifiers use SDL's stable mask.
 * `button` is an SDL button number (1=left, 2=middle, 3=right, 4/5=back/forward).
 * Double-click is inferred by the engine: a DOWN of the same button within
 * 500 ms of the previous DOWN within 4 logical pixels is delivered with
 * clicks = 2. `text` is UTF-8, NUL-terminated, at most 255 bytes.
 * Input is rejected while the session is not streaming, after finish, when
 * no_control is set, or (for key/text) when no_keyboard is set.
 */
enum andro_mirror_input_type {
    ANDRO_MIRROR_INPUT_MOTION = 1, ANDRO_MIRROR_INPUT_DOWN,
    ANDRO_MIRROR_INPUT_UP, ANDRO_MIRROR_INPUT_SCROLL,
    ANDRO_MIRROR_INPUT_KEY_DOWN, ANDRO_MIRROR_INPUT_KEY_UP,
    ANDRO_MIRROR_INPUT_TEXT,
};
struct andro_mirror_input {
    enum andro_mirror_input_type type;
    float x, y, delta_x, delta_y;
    uint32_t buttons;
    uint16_t key, modifiers;
    uint8_t button;
    bool repeat;
    char text[256]; /* UTF-8, NUL terminated */
};
bool andro_mirror_send_input(andro_mirror *session, const struct andro_mirror_input *input);
/* Injects a direct Android keycode (Home=3, Back=4, App Switch/Recents=187) into scrcpy controller. */
bool andro_mirror_inject_keycode(andro_mirror *session, uint16_t keycode);
/* Injects native back action or wakes device screen. */
bool andro_mirror_inject_back(andro_mirror *session);
/* Host view geometry in points. Never resizes the host NSWindow. */
/* Pass logical points (matching SDL_SetWindowSize), not backing pixels; */
/* the host tracks backingScale separately to detect scale changes. */
void andro_mirror_resize(andro_mirror *session, int width, int height);
/* Most recently decoded video dimensions, 0 until the first frame. */
bool andro_mirror_video_size(andro_mirror *session, uint16_t *width, uint16_t *height);

/*
 * Destroy the session and release everything (device server teardown, adb
 * tunnel, window/renderer state, native strings). If the session is still
 * running it is stopped first and pumped to completion, so this may take as
 * long as the shutdown sequence (usually well under a second).
 *
 * Must be called from the host main thread. The `native_view` belongs to the
 * host and is not destroyed.
 */
void
andro_mirror_destroy(andro_mirror *session);

/* Thread-safe raw error text for the last failure on the calling thread. */
const char *
andro_mirror_last_error(void);

/* Engine version, e.g. "andro-mirror/0.2.0 (scrcpy 5.0.1)". */
const char *
andro_mirror_version(void);

/* ABI version the library was built with. */
int
andro_mirror_abi_version(void);

/* ------------------------------------------------------------------------- */
/* Compatibility API (v1, still supported)                                    */
/* ------------------------------------------------------------------------- */

/*
 * Install the adb backend used when andro_mirror_create/run is called with a
 * NULL backend. Passing NULL clears it. Returns ANDRO_MIRROR_OK or
 * ANDRO_MIRROR_ERROR_BUSY while a session is alive.
 */
int andro_mirror_set_adb_backend(const struct andro_mirror_adb_backend *backend);

/*
 * Run one session synchronously: create + pump loop + destroy. Equivalent to
 *   create(); while (pump(m, 1000) == ACTIVE) {} destroy();
 * Returns ANDRO_MIRROR_OK, ANDRO_MIRROR_DISCONNECTED or a negative error.
 */
int andro_mirror_run(const struct andro_mirror_options *options,
                     const struct andro_mirror_adb_backend *backend,
                     void *native_view);

/*
 * Stop the current session (if any). Kept for v1 hosts; prefer
 * andro_mirror_stop(session).
 */
void andro_mirror_request_stop(void);

/* True while a session exists (created and not yet destroyed). */
bool andro_mirror_is_running(void);

/* ------------------------------------------------------------------------- */
/* Next milestone (not in this ABI yet)                                       */
/* ------------------------------------------------------------------------- */
/*
 * Multi-session. The pump/coroutine architecture above already isolates the
 * blocking fork per session, but real concurrency still needs the refactors
 * tracked in docs/mirror-engine-plan.md §3.1:
 *   1. replace the fork's `static struct scrcpy` (app/src/scrcpy.c) with a heap
 *      session context (scrcpy() -> sc_mirror_session_create()),
 *   2. session-tag sc_push_event() payloads (18 call sites) and route SDL
 *      user events by session id,
 *   3. route SDL window events by SDL_WindowID to the owning session's pump,
 *   4. one sc_main_thread_init/dispatch context per process instead of per
 *      session (sc_run_on_main_thread currently uses one global mutex/stopped
 *      flag),
 *   5. per-session adb backend selection (the fork's adb dispatch currently
 *      uses one process-global backend pointer) and per-session device server
 *      command handles.
 * Until then concurrent sessions fail with ANDRO_MIRROR_ERROR_BUSY.
 * Hosts must never fall back to an external scrcpy process.
 */

#ifdef __cplusplus
}
#endif

#endif /* ANDRO_MIRROR_H */
