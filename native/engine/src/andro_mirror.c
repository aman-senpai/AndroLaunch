/*
 * andro_mirror.c — AndroLaunch in-process mirror engine.
 *
 * Production glue between the host application and the pinned scrcpy 5.0.1
 * fork compiled into this library:
 *
 *   1. validate + copy the host options and the adb backend,
 *   2. install the backend into the fork (patched app/src/adb/adb.c), so no
 *      code path can spawn an adb process,
 *   3. translate andro_mirror_options into scrcpy's options struct,
 *   4. run one session with the host's native view embedded, driven from the
 *      host main run loop through andro_mirror_pump(),
 *   5. map scrcpy's exit codes onto the stable public API.
 *
 * How the blocking fork becomes async
 * -----------------------------------
 * scrcpy is a blocking program: it waits for the device connection with
 * SDL_WaitEvent() and then runs a blocking SDL event loop. Rewriting that into
 * a hand-written state machine would mean splitting a ~700-line function and
 * re-validating all of its teardown ordering. Instead the fork exposes one
 * seam: sc_sdl_wait_event() (patched in util/sdl.c; used by the two blocking
 * call sites in scrcpy.c and the disconnection wait in screen.c). When no hook
 * is installed (stock CLI) it is exactly SDL_WaitEvent().
 *
 * The engine installs a hook and runs scrcpy() inside a ucontext coroutine on
 * the host main thread:
 *
 *   create()   -> starts the coroutine; it runs SDL_Init(EVENTS), the server
 *                 init/start, then suspends at the first event wait. Returns
 *                 immediately (device discovery/push/tunnel/server launch run
 *                 on scrcpy's existing worker thread).
 *   pump()     -> resumes the coroutine; when it suspends, pump() executes
 *                 SDL_WaitEventTimeout() on the real main stack (so SDL/Cocoa
 *                 see their normal main thread) and resumes the coroutine with
 *                 the next event. Host AppKit timers keep running.
 *   stop()     -> sets a flag + pushes SDL_EVENT_QUIT; the next suspended wait
 *                 is resumed with QUIT and the fork tears down normally.
 *   destroy()  -> finishes the session if necessary, then frees the coroutine.
 *
 * Every SDL/AppKit call still executes on the main OS thread; only the call
 * stack differs. scrcpy's internal device-server thread is unchanged.
 *
 * v1 limitation: one session per process (the fork still has a static session
 * context; see the multi-session plan in andro_mirror.h).
 */

#include "../include/andro_mirror.h"

#include <assert.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

#include <SDL3/SDL_events.h>
#include <SDL3/SDL_init.h>
#include <SDL3/SDL_video.h>
#include <SDL3/SDL_keyboard.h>

/* ucontext is deprecated but still available (and works on arm64 macOS). */
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#include <ucontext.h>
#pragma clang diagnostic pop

#include "adb/adb.h"
#include "controller.h"
#include "control_msg.h"
#include "android/keycodes.h"
#include "events.h"
#include "options.h"
#include "scrcpy.h"
#include "server.h"
#include "util/log.h"
#include "util/net.h"
#include "util/sdl.h"
#include "util/tick.h"

#define ANDRO_MIRROR_VERSION_STRING \
    "andro-mirror/0.2.0 (scrcpy " SCRCPY_VERSION ")"

/* Coroutine stack for the fork's blocking entry point. */
#define SESSION_STACK_SIZE (1024 * 1024)

struct andro_mirror {
    /* Deep-copied options (string fields point into the str_* members). */
    struct andro_mirror_options options;
    struct andro_mirror_callbacks callbacks;

    const struct andro_mirror_adb_backend *backend;
    void *native_view;

    /* Strings duplicated from options; owned by the session. */
    char *str_serial;
    char *str_server_path;
    char *str_camera_id;
    char *str_camera_size;
    char *str_camera_ar;
    char *str_camera_zoom;
    char *str_start_app;
    char *str_new_display;
    char *str_window_title;
    char *str_capture_orientation;
    char *str_record_path;

    /* scrcpy's own options, derived once at create(). */
    struct scrcpy_options scrcpy_options;
    char max_fps[16];

    /* Coroutine state. */
    ucontext_t host_ctx;
    ucontext_t fiber_ctx;
    void *stack;
    bool fiber_waiting;
    bool finished;

    SDL_Event delivered_event;
    bool delivered_ok;
    struct andro_mirror_input input_queue[256];
    unsigned input_read, input_write;
    int64_t last_click_ms;
    float last_click_x, last_click_y;
    uint8_t last_click_button;

    /* Session state reported to the host. */
    enum andro_mirror_state state;
    enum andro_mirror_state dispatched_state;
    char device_name[SC_DEVICE_NAME_FIELD_LENGTH];
    bool pending_device_name;
    bool finish_dispatched;
    int result;

    _Atomic(bool) stop_requested;

    /*
     * Host view geometry requested through andro_mirror_resize(). The session
     * reports STREAMING before sc_screen_init() creates the SDL window, so a
     * resize may arrive while there is no window to apply it to. Keep it here
     * and let the pump apply it as soon as the window exists; otherwise the
     * first frame would render at the size captured when the window was
     * created and the video would be cropped by the host view.
     */
    int pending_resize_width;
    int pending_resize_height;

    char error[512];
};

/* Only one session per process in this milestone (see header). */
static _Atomic(andro_mirror *) active_session;

/* Backend installed by andro_mirror_set_adb_backend(). */
static const struct andro_mirror_adb_backend *default_backend;

/* Human-readable failure reason for the calling thread. */
static _Thread_local char android_mirror_error[512];
static _Thread_local int android_mirror_create_error;

static void
set_error(const char *format, const char *detail) {
    if (detail) {
        snprintf(android_mirror_error, sizeof(android_mirror_error), format,
                 detail);
    } else {
        snprintf(android_mirror_error, sizeof(android_mirror_error), "%s",
                 format);
    }
}

static void
session_set_error(andro_mirror *session, const char *message) {
    snprintf(session->error, sizeof(session->error), "%s", message);
}

static char *
copy_string(const char *string) {
    if (!string) {
        return NULL;
    }
    size_t len = strlen(string);
    char *copy = malloc(len + 1);
    if (!copy) {
        return NULL;
    }
    memcpy(copy, string, len + 1);
    return copy;
}

static enum sc_log_level
to_sc_log_level(enum andro_mirror_log_level level) {
    switch (level) {
        case ANDRO_MIRROR_LOG_VERBOSE:
            return SC_LOG_LEVEL_VERBOSE;
        case ANDRO_MIRROR_LOG_DEBUG:
            return SC_LOG_LEVEL_DEBUG;
        case ANDRO_MIRROR_LOG_INFO:
            return SC_LOG_LEVEL_INFO;
        case ANDRO_MIRROR_LOG_WARN:
            return SC_LOG_LEVEL_WARN;
        case ANDRO_MIRROR_LOG_ERROR:
        default:
            return SC_LOG_LEVEL_ERROR;
    }
}

static bool
backend_is_usable(const struct andro_mirror_adb_backend *backend) {
    return backend && backend->execute
        && backend->forward && backend->reverse
        && backend->push;
}

/* Translate the public options into the fork's options struct. */
static void
build_scrcpy_options(andro_mirror *session) {
    const struct andro_mirror_options *opts = &session->options;
    struct scrcpy_options *out = &session->scrcpy_options;

    *out = scrcpy_options_default;

    out->serial = session->str_serial;
    out->server_path = session->str_server_path;
    out->embed_native_view = session->native_view;

    out->update_terminal_title = false;
    out->start_fps_counter = false;
    out->log_level = to_sc_log_level(opts->log_level);

    out->max_size = opts->max_size;
    out->video_bit_rate = opts->video_bit_rate;
    out->force_adb_forward = opts->force_adb_forward;
    out->time_limit = SC_TICK_FROM_MS(opts->time_limit_ms);

    if (opts->max_fps) {
        snprintf(session->max_fps, sizeof(session->max_fps), "%u",
                 (unsigned) opts->max_fps);
        out->max_fps = session->max_fps;
    }

    /* Video / window mode (flags are inverted so zero = v1 defaults). */
    out->video = !opts->no_video;
    out->window = !opts->no_window;
    out->video_playback = !opts->no_video && !opts->no_window;
    out->control = !opts->no_control;
    out->clipboard_autosync = !opts->disable_clipboard_autosync;

    /*
     * scrcpy's CLI resolves AUTO input modes before calling scrcpy(); the
     * library path must do the same. In scrcpy.c, only SDK/UHID creates a
     * mouse/key processor. Leaving AUTO here leaves im->mp/im->kp NULL, and
     * sc_input_manager silently drops every host-forwarded mouse and key
     * event. That was the no-input root cause.
     */
    if (out->control && opts->video_source == ANDRO_MIRROR_VIDEO_SOURCE_DISPLAY) {
        if (out->keyboard_input_mode == SC_KEYBOARD_INPUT_MODE_AUTO) {
            out->keyboard_input_mode = SC_KEYBOARD_INPUT_MODE_SDK;
        }
        if (out->mouse_input_mode == SC_MOUSE_INPUT_MODE_AUTO) {
            out->mouse_input_mode = out->video_playback
                ? SC_MOUSE_INPUT_MODE_SDK : SC_MOUSE_INPUT_MODE_DISABLED;
        }
        /*
         * The CLI's default SDK mouse bindings (app/src/cli.c). scrcpy's
         * input manager asserts that bindings are never AUTO once the SDK
         * processor exists.
         */
        if (out->mouse_input_mode == SC_MOUSE_INPUT_MODE_SDK
                && out->mouse_bindings.pri.right_click == SC_MOUSE_BINDING_AUTO) {
            out->mouse_bindings.pri = (struct sc_mouse_binding_set){
                .right_click = SC_MOUSE_BINDING_BACK,
                .middle_click = SC_MOUSE_BINDING_HOME,
                .click4 = SC_MOUSE_BINDING_APP_SWITCH,
                .click5 = SC_MOUSE_BINDING_EXPAND_NOTIFICATION_PANEL,
            };
            out->mouse_bindings.sec = (struct sc_mouse_binding_set){
                .right_click = SC_MOUSE_BINDING_CLICK,
                .middle_click = SC_MOUSE_BINDING_CLICK,
                .click4 = SC_MOUSE_BINDING_CLICK,
                .click5 = SC_MOUSE_BINDING_CLICK,
            };
        }
    } else {
        out->keyboard_input_mode = SC_KEYBOARD_INPUT_MODE_DISABLED;
        out->mouse_input_mode = SC_MOUSE_INPUT_MODE_DISABLED;
    }

    /* Audio. */
    out->audio = opts->audio;
    out->audio_playback = opts->audio;
    out->require_audio = opts->audio && opts->audio_to_blackhole;
    out->audio_output_device = out->require_audio ? "BlackHole 2ch" : NULL;
    if (opts->audio) {
        // The CLI resolves AUTO for us; without CLI parsing do it here.
        out->audio_source =
            (opts->audio_to_blackhole ||
                opts->video_source == ANDRO_MIRROR_VIDEO_SOURCE_CAMERA)
                ? SC_AUDIO_SOURCE_MIC
                : SC_AUDIO_SOURCE_OUTPUT;
    }

    /* Stream source. */
    out->video_source =
        opts->video_source == ANDRO_MIRROR_VIDEO_SOURCE_CAMERA
            ? SC_VIDEO_SOURCE_CAMERA
            : SC_VIDEO_SOURCE_DISPLAY;

    switch (opts->camera_facing) {
        case ANDRO_MIRROR_CAMERA_FACING_FRONT:
            out->camera_facing = SC_CAMERA_FACING_FRONT;
            break;
        case ANDRO_MIRROR_CAMERA_FACING_BACK:
            out->camera_facing = SC_CAMERA_FACING_BACK;
            break;
        case ANDRO_MIRROR_CAMERA_FACING_EXTERNAL:
            out->camera_facing = SC_CAMERA_FACING_EXTERNAL;
            break;
        case ANDRO_MIRROR_CAMERA_FACING_ANY:
        default:
            out->camera_facing = SC_CAMERA_FACING_ANY;
            break;
    }

    out->camera_id = session->str_camera_id;
    out->camera_size = session->str_camera_size;
    out->camera_ar = session->str_camera_ar;
    out->camera_zoom = session->str_camera_zoom;
    out->camera_fps = opts->camera_fps;
    out->camera_torch = opts->camera_torch;

    /* App window / virtual display / chrome hint. */
    out->start_app = session->str_start_app;
    out->new_display = session->str_new_display;
    out->flex_display = opts->flex_display;
    out->window_title = session->str_window_title;
    out->turn_screen_off = opts->turn_screen_off;
    if (opts->no_keyboard) out->keyboard_input_mode = SC_KEYBOARD_INPUT_MODE_DISABLED;
    out->record_filename = session->str_record_path;
    if (out->record_filename) {
        const char *ext = strrchr(out->record_filename, '.');
        out->record_format = ext && !strcmp(ext, ".mkv") ? SC_RECORD_FORMAT_MKV : SC_RECORD_FORMAT_MP4;
    }
    const char *orientation = session->str_capture_orientation;
    if (orientation && *orientation) {
        if (*orientation == '@') {
            ++orientation;
            out->capture_orientation_lock = *orientation ? SC_ORIENTATION_LOCKED_VALUE : SC_ORIENTATION_LOCKED_INITIAL;
        }
        bool flip = !strncmp(orientation, "flip", 4);
        if (flip) orientation += 4;
        unsigned rotation = !strcmp(orientation, "90") ? 1 : !strcmp(orientation, "180") ? 2 : !strcmp(orientation, "270") ? 3 : 0;
        out->capture_orientation = (enum sc_orientation)(rotation | (flip ? 4 : 0));
    }
}

/* ------------------------------------------------------------------------- */
/* Coroutine seam                                                             */
/* ------------------------------------------------------------------------- */

static bool
engine_wait_event(SDL_Event *event, void *userdata) {
    andro_mirror *session = userdata;

    // Suspend the fork here; pump() runs SDL_WaitEventTimeout() on the main
    // stack and then resumes us with the next event.
    session->fiber_waiting = true;
    swapcontext(&session->fiber_ctx, &session->host_ctx);
    session->fiber_waiting = false;

    if (!session->delivered_ok) {
        return false;
    }

    *event = session->delivered_event;
    session->delivered_ok = false;
    return true;
}

static void
engine_connected(void *userdata, const char *device_name) {
    andro_mirror *session = userdata;

    snprintf(session->device_name, sizeof(session->device_name), "%s",
             device_name ? device_name : "");
    session->pending_device_name = true;
    session->state = ANDRO_MIRROR_STATE_STREAMING;
}

static int
map_exit_code(enum scrcpy_exit_code exit_code) {
    switch (exit_code) {
        case SCRCPY_EXIT_SUCCESS:
            return ANDRO_MIRROR_OK;
        case SCRCPY_EXIT_DISCONNECTED:
            return ANDRO_MIRROR_DISCONNECTED;
        case SCRCPY_EXIT_FAILURE:
        default:
            return ANDRO_MIRROR_ERROR;
    }
}

static void
fiber_main(void) {
    andro_mirror *session = atomic_load(&active_session);
    assert(session);

    // Install the host backend before the fork can touch adb.
    sc_adb_set_backend(session->backend);

    if (!net_init()) {
        session_set_error(session,
                          "could not initialize the network layer");
        session->result = ANDRO_MIRROR_ERROR;
        goto done;
    }

    sc_set_log_level(to_sc_log_level(session->options.log_level));
    sc_log_configure();

    if (!sc_main_thread_init()) {
        session_set_error(session,
                          "could not initialize the main-thread dispatcher");
        session->result = ANDRO_MIRROR_ERROR;
        goto net_cleanup;
    }

    session->result = map_exit_code(scrcpy(&session->scrcpy_options));

    sc_main_thread_destroy();

net_cleanup:
    net_cleanup();

done:
    sc_adb_set_backend(NULL);

    if (session->result == ANDRO_MIRROR_ERROR && !session->error[0]) {
        session_set_error(session, "scrcpy session failed (see the engine log "
                                   "for the cause)");
    }

    switch (session->result) {
        case ANDRO_MIRROR_DISCONNECTED:
            session->state = ANDRO_MIRROR_STATE_DISCONNECTED;
            break;
        case ANDRO_MIRROR_ERROR:
            session->state = ANDRO_MIRROR_STATE_ERROR;
            break;
        case ANDRO_MIRROR_OK:
        default:
            session->state = ANDRO_MIRROR_STATE_STOPPED;
            break;
    }

    session->finished = true;
    // Returning resumes the host context (uc_link).
}

static void
dispatch_pending(andro_mirror *session) {
    const struct andro_mirror_callbacks *cbs = &session->callbacks;

    if (session->state != session->dispatched_state) {
        session->dispatched_state = session->state;
        if (cbs->on_state_changed) {
            cbs->on_state_changed(cbs->userdata, session->state);
        }
    }

    if (session->pending_device_name) {
        session->pending_device_name = false;
        if (cbs->on_device_connected) {
            cbs->on_device_connected(cbs->userdata, session->device_name);
        }
    }

    if (session->finished && !session->finish_dispatched) {
        session->finish_dispatched = true;
        if (cbs->on_finished) {
            cbs->on_finished(cbs->userdata, session->result);
        }
    }
}

static int64_t
now_ms(void) {
    return (int64_t) SC_TICK_TO_MS(sc_tick_now());
}

/* ------------------------------------------------------------------------- */
/* Deep copy / free                                                           */
/* ------------------------------------------------------------------------- */

static bool
session_copy_options(andro_mirror *session,
                     const struct andro_mirror_options *options) {
    session->options = *options;

    struct {
        char **target;
        const char *source;
    } strings[] = {
        { &session->str_serial, options->serial },
        { &session->str_server_path, options->server_path },
        { &session->str_camera_id, options->camera_id },
        { &session->str_camera_size, options->camera_size },
        { &session->str_camera_ar, options->camera_ar },
        { &session->str_camera_zoom, options->camera_zoom },
        { &session->str_start_app, options->start_app },
        { &session->str_new_display, options->new_display },
        { &session->str_window_title, options->window_title },
        { &session->str_capture_orientation, options->capture_orientation },
        { &session->str_record_path, options->record_path },
    };

    for (size_t i = 0; i < sizeof(strings) / sizeof(strings[0]); ++i) {
        *strings[i].target = copy_string(strings[i].source);
        if (strings[i].source && !*strings[i].target) {
            return false;
        }
    }

    // Re-point the copied options at the owned strings.
    session->options.serial = session->str_serial;
    session->options.server_path = session->str_server_path;
    session->options.camera_id = session->str_camera_id;
    session->options.camera_size = session->str_camera_size;
    session->options.camera_ar = session->str_camera_ar;
    session->options.camera_zoom = session->str_camera_zoom;
    session->options.start_app = session->str_start_app;
    session->options.new_display = session->str_new_display;
    session->options.window_title = session->str_window_title;
    session->options.capture_orientation = session->str_capture_orientation;
    session->options.record_path = session->str_record_path;

    return true;
}

static void
session_destroy(andro_mirror *session) {
    sc_sdl_set_engine_hooks(NULL, NULL, NULL);

    if (atomic_load(&active_session) == session) {
        atomic_store(&active_session, NULL);
    }

    free(session->stack);
    free(session->str_serial);
    free(session->str_server_path);
    free(session->str_camera_id);
    free(session->str_camera_size);
    free(session->str_camera_ar);
    free(session->str_camera_zoom);
    free(session->str_start_app);
    free(session->str_new_display);
    free(session->str_window_title);
    free(session->str_capture_orientation);
    free(session->str_record_path);
    free(session);
}

/* ------------------------------------------------------------------------- */
/* Public API                                                                 */
/* ------------------------------------------------------------------------- */

static void
set_create_error(int code, const char *format, const char *detail) {
    android_mirror_create_error = code;
    set_error(format, detail);
}

andro_mirror *
andro_mirror_create(const struct andro_mirror_options *options,
                    const struct andro_mirror_adb_backend *backend,
                    void *native_view,
                    const struct andro_mirror_callbacks *callbacks) {
    android_mirror_create_error = ANDRO_MIRROR_ERROR;
    android_mirror_error[0] = '\0';

    if (atomic_load(&active_session)) {
        set_create_error(ANDRO_MIRROR_ERROR_BUSY,
                         "a mirror session already exists in this process",
                         NULL);
        return NULL;
    }

    if (!options) {
        set_create_error(ANDRO_MIRROR_ERROR_INVALID_ARGUMENT,
                         "options must not be NULL", NULL);
        return NULL;
    }
    if (options->capture_orientation) {
        const char *value = options->capture_orientation;
        if (*value == '@') ++value;
        if (!strncmp(value, "flip", 4)) value += 4;
        if (*value && strcmp(value, "0") && strcmp(value, "90")
                && strcmp(value, "180") && strcmp(value, "270")) {
            set_create_error(ANDRO_MIRROR_ERROR_INVALID_ARGUMENT, "invalid capture orientation", NULL);
            return NULL;
        }
    }
    if (!options->serial || !*options->serial) {
        set_create_error(ANDRO_MIRROR_ERROR_INVALID_ARGUMENT,
                         "options->serial is required", NULL);
        return NULL;
    }
    if (!options->server_path || !*options->server_path) {
        set_create_error(ANDRO_MIRROR_ERROR_INVALID_ARGUMENT,
                         "options->server_path is required (the engine pushes "
                         "it itself)", NULL);
        return NULL;
    }

    bool needs_view = !options->no_window && !options->no_video;
    if (needs_view && !native_view) {
        set_create_error(ANDRO_MIRROR_ERROR_INVALID_ARGUMENT,
                         "native_view is required for a windowed video session "
                         "(the host owns the window)", NULL);
        return NULL;
    }

    const struct andro_mirror_adb_backend *adb_backend =
        backend ? backend : default_backend;
    if (!adb_backend) {
        set_create_error(ANDRO_MIRROR_ERROR_NO_BACKEND,
                         "no adb backend: pass one to andro_mirror_create() or "
                         "call andro_mirror_set_adb_backend()", NULL);
        return NULL;
    }
    if (!backend_is_usable(adb_backend)) {
        set_create_error(ANDRO_MIRROR_ERROR_NO_BACKEND,
                         "adb backend is missing required callbacks (execute, "
                         "forward, reverse, push)", NULL);
        return NULL;
    }

    andro_mirror *session = calloc(1, sizeof(*session));
    if (!session) {
        set_create_error(ANDRO_MIRROR_ERROR, "out of memory", NULL);
        return NULL;
    }

    session->backend = adb_backend;
    session->native_view = native_view;
    if (callbacks) {
        session->callbacks = *callbacks;
    }

    if (!session_copy_options(session, options)) {
        session_set_error(session, "out of memory");
        session_destroy(session);
        set_create_error(ANDRO_MIRROR_ERROR, "out of memory", NULL);
        return NULL;
    }

    build_scrcpy_options(session);

    session->stack = malloc(SESSION_STACK_SIZE);
    if (!session->stack) {
        session->stack = NULL;
        session_set_error(session, "out of memory");
        session_destroy(session);
        set_create_error(ANDRO_MIRROR_ERROR, "out of memory", NULL);
        return NULL;
    }

    // SDL events are needed from the first pump on; flush anything left over
    // from a previous session so a stale QUIT cannot end the new one.
    if (!SDL_Init(SDL_INIT_EVENTS)) {
        session_set_error(session, "could not initialize SDL events");
        session_destroy(session);
        set_create_error(ANDRO_MIRROR_ERROR,
                         "could not initialize SDL events: %s",
                         SDL_GetError());
        return NULL;
    }
    SDL_FlushEvents(SDL_EVENT_FIRST, SDL_EVENT_LAST);

    if (getcontext(&session->fiber_ctx) != 0) {
        session_set_error(session, "could not create the engine coroutine");
        session_destroy(session);
        set_create_error(ANDRO_MIRROR_ERROR,
                         "could not create the engine coroutine", NULL);
        return NULL;
    }
    session->fiber_ctx.uc_stack.ss_sp = session->stack;
    session->fiber_ctx.uc_stack.ss_size = SESSION_STACK_SIZE;
    session->fiber_ctx.uc_stack.ss_flags = 0;
    session->fiber_ctx.uc_link = &session->host_ctx;
    makecontext(&session->fiber_ctx, fiber_main, 0);

    session->state = ANDRO_MIRROR_STATE_CONNECTING;
    session->dispatched_state = ANDRO_MIRROR_STATE_IDLE;
    session->result = ANDRO_MIRROR_OK;

    atomic_store(&active_session, session);
    sc_sdl_set_engine_hooks(engine_wait_event, engine_connected, session);

    // Run the fast setup phase (SDL events, server thread start) until the
    // coroutine suspends waiting for the device connection.
    swapcontext(&session->host_ctx, &session->fiber_ctx);

    return session;
}

static SDL_Window *
session_window(andro_mirror *session) {
    if (!session || session->state != ANDRO_MIRROR_STATE_STREAMING) return NULL;
    int count = 0;
    SDL_Window **windows = SDL_GetWindows(&count);
    SDL_Window *result = count == 1 ? windows[0] : NULL;
    SDL_free(windows);
    return result;
}

bool
andro_mirror_send_input(andro_mirror *session, const struct andro_mirror_input *input) {
    if (!session || !input || session->finished || session->options.no_control
            || session->state != ANDRO_MIRROR_STATE_STREAMING) {
        return false;
    }
    switch (input->type) {
        case ANDRO_MIRROR_INPUT_MOTION:
        case ANDRO_MIRROR_INPUT_DOWN:
        case ANDRO_MIRROR_INPUT_UP:
        case ANDRO_MIRROR_INPUT_SCROLL:
            if (!isfinite(input->x) || !isfinite(input->y)
                    || !isfinite(input->delta_x) || !isfinite(input->delta_y)) {
                return false;
            }
            if ((input->type == ANDRO_MIRROR_INPUT_DOWN
                 || input->type == ANDRO_MIRROR_INPUT_UP)
                && (input->button < 1 || input->button > 5)) {
                return false;
            }
            break;
        case ANDRO_MIRROR_INPUT_KEY_DOWN:
        case ANDRO_MIRROR_INPUT_KEY_UP:
            // Shortcut key combinations (MOD+key, e.g. Home/Back/Recents) are
            // control commands, not text keyboard input; allow them even when
            // no_keyboard is set.
            if ((session->options.no_keyboard && (input->modifiers & 0x0200) == 0)
                    || input->key == 0) {
                return false;
            }
            break;
        case ANDRO_MIRROR_INPUT_TEXT:
            if (session->options.no_keyboard || !input->text[0]
                    || !memchr(input->text, '\0', sizeof(input->text))) {
                return false;
            }
            break;
        default:
            return false;
    }
    unsigned next = (session->input_write + 1) % 256;
    if (next == session->input_read) return false;
    session->input_queue[session->input_write] = *input;
    session->input_queue[session->input_write].text[255] = '\0';
    session->input_write = next;
    return true;
}

bool
andro_mirror_inject_keycode(andro_mirror *session, uint16_t keycode) {
    if (!session || session->finished || session->state != ANDRO_MIRROR_STATE_STREAMING) {
        return false;
    }
    SDL_Window *window = session_window(session);
    if (!window) return false;
    SDL_PropertiesID props = SDL_GetWindowProperties(window);
    struct sc_controller *controller =
        (struct sc_controller *) SDL_GetPointerProperty(props, "andro.controller", NULL);
    if (!controller) return false;

    struct sc_control_msg msg_down;
    memset(&msg_down, 0, sizeof(msg_down));
    msg_down.type = SC_CONTROL_MSG_TYPE_INJECT_KEYCODE;
    msg_down.inject_keycode.action = AKEY_EVENT_ACTION_DOWN;
    msg_down.inject_keycode.keycode = (enum android_keycode) keycode;
    msg_down.inject_keycode.repeat = 0;
    msg_down.inject_keycode.metastate = 0;

    struct sc_control_msg msg_up;
    memset(&msg_up, 0, sizeof(msg_up));
    msg_up.type = SC_CONTROL_MSG_TYPE_INJECT_KEYCODE;
    msg_up.inject_keycode.action = AKEY_EVENT_ACTION_UP;
    msg_up.inject_keycode.keycode = (enum android_keycode) keycode;
    msg_up.inject_keycode.repeat = 0;
    msg_up.inject_keycode.metastate = 0;

    bool ok1 = sc_controller_push_msg(controller, &msg_down);
    bool ok2 = sc_controller_push_msg(controller, &msg_up);
    return ok1 && ok2;
}

bool
andro_mirror_inject_back(andro_mirror *session) {
    if (!session || session->finished || session->state != ANDRO_MIRROR_STATE_STREAMING) {
        return false;
    }
    SDL_Window *window = session_window(session);
    if (!window) return false;
    SDL_PropertiesID props = SDL_GetWindowProperties(window);
    struct sc_controller *controller =
        (struct sc_controller *) SDL_GetPointerProperty(props, "andro.controller", NULL);
    if (!controller) return false;

    struct sc_control_msg msg_down;
    memset(&msg_down, 0, sizeof(msg_down));
    msg_down.type = SC_CONTROL_MSG_TYPE_BACK_OR_SCREEN_ON;
    msg_down.back_or_screen_on.action = AKEY_EVENT_ACTION_DOWN;

    struct sc_control_msg msg_up;
    memset(&msg_up, 0, sizeof(msg_up));
    msg_up.type = SC_CONTROL_MSG_TYPE_BACK_OR_SCREEN_ON;
    msg_up.back_or_screen_on.action = AKEY_EVENT_ACTION_UP;

    bool ok1 = sc_controller_push_msg(controller, &msg_down);
    bool ok2 = sc_controller_push_msg(controller, &msg_up);
    return ok1 && ok2;
}

void
andro_mirror_resize(andro_mirror *session, int width, int height) {
    if (!session || width <= 0 || height <= 0) {
        return;
    }
    SDL_Window *window = session_window(session);
    if (window) {
        SDL_SetWindowSize(window, width, height);
        session->pending_resize_width = 0;
        session->pending_resize_height = 0;
    } else {
        // The SDL window does not exist yet (or the session is not streaming
        // anymore): remember the host geometry so the pump can apply it when
        // the window becomes available.
        session->pending_resize_width = width;
        session->pending_resize_height = height;
    }
}

static void
apply_pending_resize(andro_mirror *session) {
    if (!session->pending_resize_width || !session->pending_resize_height) {
        return;
    }
    SDL_Window *window = session_window(session);
    if (!window) {
        return;
    }
    int width = session->pending_resize_width;
    int height = session->pending_resize_height;
    session->pending_resize_width = 0;
    session->pending_resize_height = 0;
    SDL_SetWindowSize(window, width, height);
}

bool
andro_mirror_video_size(andro_mirror *session, uint16_t *width, uint16_t *height) {
    if (!session || !width || !height) {
        return false;
    }
    SDL_Window *window = session_window(session);
    if (!window) {
        return false;
    }
    SDL_PropertiesID props = SDL_GetWindowProperties(window);
    *width = (uint16_t) SDL_GetNumberProperty(props, "andro.video.width", 0);
    *height = (uint16_t) SDL_GetNumberProperty(props, "andro.video.height", 0);
    return *width && *height;
}

static bool
native_input_event(andro_mirror *session, SDL_Event *event) {
    if (session->input_read == session->input_write) return false;
    struct andro_mirror_input *in = &session->input_queue[session->input_read];
    if ((in->type == ANDRO_MIRROR_INPUT_KEY_DOWN
         || in->type == ANDRO_MIRROR_INPUT_KEY_UP) && in->key == 0) {
        session->input_read = (session->input_read + 1) % 256;
        return false;
    }
    SDL_Window *window = session_window(session);
    if (!window) return false;
    memset(event, 0, sizeof(*event));
    SDL_WindowID id = SDL_GetWindowID(window);
    SDL_SetModState((SDL_Keymod)in->modifiers);
    switch (in->type) {
        case ANDRO_MIRROR_INPUT_MOTION:
            event->type = SDL_EVENT_MOUSE_MOTION;
            event->motion.windowID = id;
            event->motion.x = in->x; event->motion.y = in->y;
            event->motion.xrel = in->delta_x; event->motion.yrel = in->delta_y;
            event->motion.state = in->buttons;
            break;
        case ANDRO_MIRROR_INPUT_DOWN:
        case ANDRO_MIRROR_INPUT_UP:
            event->type = in->type == ANDRO_MIRROR_INPUT_DOWN ? SDL_EVENT_MOUSE_BUTTON_DOWN : SDL_EVENT_MOUSE_BUTTON_UP;
            event->button.windowID = id;
            event->button.x = in->x; event->button.y = in->y;
            event->button.button = in->button;
            event->button.down = in->type == ANDRO_MIRROR_INPUT_DOWN;
            event->button.clicks = 1;
            if (in->type == ANDRO_MIRROR_INPUT_DOWN) {
                int64_t click_ms = now_ms();
                bool double_click = in->button == session->last_click_button
                    && click_ms >= session->last_click_ms
                    && click_ms - session->last_click_ms <= 500
                    && fabsf(in->x - session->last_click_x) <= 4.0f
                    && fabsf(in->y - session->last_click_y) <= 4.0f;
                if (double_click) {
                    event->button.clicks = 2;
                }
                session->last_click_ms = click_ms;
                session->last_click_x = in->x;
                session->last_click_y = in->y;
                session->last_click_button = in->button;
            }
            break;
        case ANDRO_MIRROR_INPUT_SCROLL:
            event->type = SDL_EVENT_MOUSE_WHEEL;
            event->wheel.windowID = id;
            event->wheel.x = in->delta_x; event->wheel.y = in->delta_y;
            event->wheel.mouse_x = in->x; event->wheel.mouse_y = in->y;
            break;
        case ANDRO_MIRROR_INPUT_KEY_DOWN:
        case ANDRO_MIRROR_INPUT_KEY_UP:
            event->type = in->type == ANDRO_MIRROR_INPUT_KEY_DOWN ? SDL_EVENT_KEY_DOWN : SDL_EVENT_KEY_UP;
            event->key.windowID = id;
            event->key.scancode = (SDL_Scancode)in->key;
            event->key.mod = (SDL_Keymod)in->modifiers;
            event->key.key = SDL_GetKeyFromScancode(event->key.scancode, event->key.mod, false);
            event->key.down = in->type == ANDRO_MIRROR_INPUT_KEY_DOWN;
            event->key.repeat = in->repeat;
            break;
        case ANDRO_MIRROR_INPUT_TEXT:
            event->type = SDL_EVENT_TEXT_INPUT;
            event->text.windowID = id;
            event->text.text = in->text;
            break;
        default:
            session->input_read = (session->input_read + 1) % 256;
            return false;
    }
    session->input_read = (session->input_read + 1) % 256;
    return true;
}

int
andro_mirror_pump(andro_mirror *session, int timeout_ms) {
    if (!session) {
        return ANDRO_MIRROR_PUMP_FINISHED;
    }
    dispatch_pending(session);

    int64_t deadline =
        timeout_ms < 0 ? -1 : now_ms() + (int64_t) timeout_ms;

    for (;;) {
        if (session->finished) {
            dispatch_pending(session);
            return ANDRO_MIRROR_PUMP_FINISHED;
        }

        // A host resize may have arrived before the engine's window existed.
        // Apply it now that the streaming state can expose that window.
        apply_pending_resize(session);

        if (!session->fiber_waiting) {
            // The coroutine has work to do: run it until it waits again (or
            // until it finishes and resumes this context through uc_link).
            swapcontext(&session->host_ctx, &session->fiber_ctx);
            dispatch_pending(session);
            if (session->finished || !session->fiber_waiting) {
                continue;
            }
        }

        // The coroutine is suspended in sc_sdl_wait_event(): give it an event.
        if (atomic_load(&session->stop_requested)) {
            memset(&session->delivered_event, 0, sizeof(session->delivered_event));
            session->delivered_event.type = SDL_EVENT_QUIT;
            session->delivered_ok = true;
        } else {
            int wait_ms;
            if (timeout_ms < 0) {
                wait_ms = -1; // block until an event arrives
            } else {
                int64_t remaining = deadline - now_ms();
                wait_ms = remaining > 0 ? (int) remaining : 0;
            }

            SDL_Event event;
            if (native_input_event(session, &event)) {
                session->delivered_event = event;
                session->delivered_ok = true;
                swapcontext(&session->host_ctx, &session->fiber_ctx);
                dispatch_pending(session);
                continue;
            }
            if (!SDL_WaitEventTimeout(&event, wait_ms)) {
                if (timeout_ms >= 0) {
                    return ANDRO_MIRROR_PUMP_ACTIVE;
                }
                continue; // blocking pump: keep waiting (re-checks stop flag)
            }
            if (session->options.host_input &&
                    ((event.type >= SDL_EVENT_KEY_DOWN && event.type <= SDL_EVENT_TEXT_INPUT)
                     || (event.type >= SDL_EVENT_MOUSE_MOTION && event.type <= SDL_EVENT_MOUSE_WHEEL))) {
                if (timeout_ms >= 0 && now_ms() >= deadline) return ANDRO_MIRROR_PUMP_ACTIVE;
                continue;
            }
            session->delivered_event = event;
            session->delivered_ok = true;
        }

        swapcontext(&session->host_ctx, &session->fiber_ctx);
        dispatch_pending(session);
        if (!session->finished && timeout_ms >= 0 && now_ms() >= deadline) {
            return ANDRO_MIRROR_PUMP_ACTIVE;
        }
    }
}

void
andro_mirror_stop(andro_mirror *session) {
    if (!session || session->finished) {
        return;
    }

    atomic_store(&session->stop_requested, true);
    session->input_read = session->input_write;

    // Best-effort wake for a pump blocked in SDL_WaitEventTimeout().
    SDL_Event event;
    memset(&event, 0, sizeof(event));
    event.type = SDL_EVENT_QUIT;
    SDL_PushEvent(&event);
}

int
andro_mirror_result(const andro_mirror *session) {
    return session ? session->result : ANDRO_MIRROR_ERROR;
}

enum andro_mirror_state
andro_mirror_state(const andro_mirror *session) {
    return session ? session->state : ANDRO_MIRROR_STATE_IDLE;
}

const char *
andro_mirror_device_name(const andro_mirror *session) {
    return session ? session->device_name : "";
}

bool
andro_mirror_is_finished(const andro_mirror *session) {
    return session ? session->finished : true;
}

void
andro_mirror_destroy(andro_mirror *session) {
    if (!session) {
        return;
    }

    if (!session->finished) {
        andro_mirror_stop(session);
        // Blocking pump: runs the fork's shutdown until the coroutine returns.
        while (!session->finished) {
            andro_mirror_pump(session, -1);
        }
    }

    dispatch_pending(session);

    if (session->result != ANDRO_MIRROR_OK && session->error[0]) {
        set_error("%s", session->error);
    }

    session_destroy(session);
}

int
andro_mirror_set_adb_backend(const struct andro_mirror_adb_backend *backend) {
    if (atomic_load(&active_session)) {
        set_error("cannot change the adb backend while a session exists", NULL);
        return ANDRO_MIRROR_ERROR_BUSY;
    }

    default_backend = backend;
    return ANDRO_MIRROR_OK;
}

int
andro_mirror_run(const struct andro_mirror_options *options,
                 const struct andro_mirror_adb_backend *backend,
                 void *native_view) {
    android_mirror_create_error = ANDRO_MIRROR_ERROR;
    android_mirror_error[0] = '\0';

    andro_mirror *session =
        andro_mirror_create(options, backend, native_view, NULL);
    if (!session) {
        return android_mirror_create_error;
    }

    while (!andro_mirror_is_finished(session)) {
        andro_mirror_pump(session, 1000);
    }

    int result = andro_mirror_result(session);
    andro_mirror_destroy(session);
    return result;
}

void
andro_mirror_request_stop(void) {
    andro_mirror *session = atomic_load(&active_session);
    if (session) {
        andro_mirror_stop(session);
    }
}

bool
andro_mirror_is_running(void) {
    return atomic_load(&active_session) != NULL;
}

const char *
andro_mirror_last_error(void) {
    return android_mirror_error;
}

const char *
andro_mirror_version(void) {
    return ANDRO_MIRROR_VERSION_STRING;
}

int
andro_mirror_abi_version(void) {
    return ANDRO_MIRROR_ABI_VERSION;
}
