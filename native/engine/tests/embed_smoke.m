/*
 * embed_smoke.m — device smoke test for the AndroLaunch in-process mirror
 * engine (native/engine).
 *
 * It demonstrates and verifies the production seam:
 *
 *   1. an AppKit window with custom chrome is created and shown by the host,
 *   2. the AndroLaunch-owned NSView is handed to libandro_mirror,
 *   3. all adb work (devices, push of scrcpy-server, reverse/forward tunnel and
 *      the device-server launch) goes through the host vtable implemented over
 *      native/adb, which runs AOSP adb inside this same process,
 *   4. live device video renders inside that view (no scrcpy window, no adb
 *      child process, no scrcpy CLI),
 *   5. the session ends on window close, --duration, SIGTERM or SIGINT.
 *
 * This is a test host, not app code: it lives only under native/engine/tests
 * and is built by native/engine/scripts/build.sh.
 *
 * Usage:
 *   embed_smoke --server <path/to/scrcpy-server>
 *               [--serial <adb-serial>] [--duration <seconds>]
 *               [--adb-port <port>] [--force-forward] [--log-level <n>]
 */

#import <Cocoa/Cocoa.h>

#include <errno.h>
#include <inttypes.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "andro_adb.h"
#include "andro_mirror.h"

#define SMOKE_DEFAULT_ADB_PORT 5041
#define SMOKE_DEFAULT_DURATION 0 // 0 = until window close / signal

/* ------------------------------------------------------------------------- */
/* In-process adb backend                                                     */
/* ------------------------------------------------------------------------- */

struct smoke_backend {
    andro_adb_server *adb;
    char *serial;
};

static char *
dup_string(const char *string) {
    size_t len = strlen(string);
    char *copy = malloc(len + 1);
    if (!copy) {
        return NULL;
    }
    memcpy(copy, string, len + 1);
    return copy;
}

static int
backend_start_server(void *userdata) {
    (void) userdata;
    // The smoke starts the in-process adb server before the engine runs; this
    // callback only reports that the host adb is ready.
    return 0;
}

static int
backend_kill_server(void *userdata) {
    (void) userdata;
    // The host owns the embedded adb server lifetime, not the engine.
    return 0;
}

static int
backend_forward(void *userdata, const char *serial, uint16_t local_port,
                const char *device_socket_name) {
    struct smoke_backend *backend = userdata;
    char local[16];
    char remote[128];
    snprintf(local, sizeof(local), "tcp:%" PRIu16, local_port);
    snprintf(remote, sizeof(remote), "localabstract:%s", device_socket_name);

    char *error = NULL;
    int r = andro_adb_forward(backend->adb, serial, local, remote, NULL, &error);
    if (r) {
        fprintf(stderr, "[smoke] adb forward failed: %s\n",
                error ? error : andro_adb_last_error());
    }
    andro_adb_string_free(error);
    return r;
}

static int
backend_forward_remove(void *userdata, const char *serial,
                       uint16_t local_port) {
    struct smoke_backend *backend = userdata;
    char local[16];
    snprintf(local, sizeof(local), "tcp:%" PRIu16, local_port);

    char *error = NULL;
    int r = andro_adb_forward_remove(backend->adb, serial, local, &error);
    if (r) {
        fprintf(stderr, "[smoke] adb forward --remove failed: %s\n",
                error ? error : andro_adb_last_error());
    }
    andro_adb_string_free(error);
    return r;
}

static int
backend_reverse(void *userdata, const char *serial, uint16_t local_port,
                const char *device_socket_name) {
    struct smoke_backend *backend = userdata;
    char local[16];
    char remote[128];
    snprintf(local, sizeof(local), "tcp:%" PRIu16, local_port);
    snprintf(remote, sizeof(remote), "localabstract:%s", device_socket_name);

    char *error = NULL;
    int r = andro_adb_reverse(backend->adb, serial, remote, local, NULL, &error);
    if (r) {
        fprintf(stderr, "[smoke] adb reverse failed: %s\n",
                error ? error : andro_adb_last_error());
    }
    andro_adb_string_free(error);
    return r;
}

static int
backend_reverse_remove(void *userdata, const char *serial,
                       const char *device_socket_name) {
    struct smoke_backend *backend = userdata;
    char remote[128];
    snprintf(remote, sizeof(remote), "localabstract:%s", device_socket_name);

    char *error = NULL;
    int r = andro_adb_reverse_remove(backend->adb, serial, remote, &error);
    if (r) {
        fprintf(stderr, "[smoke] adb reverse --remove failed: %s\n",
                error ? error : andro_adb_last_error());
    }
    andro_adb_string_free(error);
    return r;
}

static int
backend_push(void *userdata, const char *serial, const char *local_path,
             const char *remote_path) {
    struct smoke_backend *backend = userdata;
    char *error = NULL;
    int r = andro_adb_push(backend->adb, serial, local_path, remote_path,
                           &error);
    if (r) {
        fprintf(stderr, "[smoke] adb push %s -> %s failed: %s\n", local_path,
                remote_path, error ? error : andro_adb_last_error());
    }
    andro_adb_string_free(error);
    return r;
}

static int
backend_install(void *userdata, const char *serial, const char *local_path) {
    (void) userdata;
    (void) serial;
    (void) local_path;
    // Not needed by the mirror path; native/adb has no typed install yet.
    return -1;
}

/*
 * Execute an adb-style argv (without the adb executable) through native/adb.
 *
 * Supported shapes used by the mirror engine:
 *   { "devices", "-l" }
 *   { "-s", <serial>, "shell", <command...> }
 *   { "connect" | "disconnect" | "tcpip", ... }  (not used by v1)
 */
static int
backend_execute(void *userdata, const char *const argv[], char **out_stdout,
                char **out_stderr, int *out_exit_code) {
    struct smoke_backend *backend = userdata;

    if (out_stdout) {
        *out_stdout = NULL;
    }
    if (out_stderr) {
        *out_stderr = NULL;
    }
    if (out_exit_code) {
        *out_exit_code = -1;
    }

    if (!argv || !argv[0]) {
        return -1;
    }

    const char *serial = backend->serial;
    size_t i = 0;

    if (!strcmp(argv[0], "devices")) {
        char *out = NULL;
        char *error = NULL;
        int r = andro_adb_devices(backend->adb, &out, &error);
        if (r) {
            if (out_stderr) {
                *out_stderr = dup_string(error ? error
                                               : andro_adb_last_error());
            }
            andro_adb_string_free(error);
            return r;
        }
        // scrcpy parses `adb devices -l` CLI output, which starts with this
        // header; native/adb returns the raw host:devices-l payload.
        static const char header[] = "List of devices attached\n";
        char *with_header = malloc(sizeof(header) - 1 + strlen(out) + 1);
        if (!with_header) {
            andro_adb_string_free(out);
            return -1;
        }
        memcpy(with_header, header, sizeof(header) - 1);
        strcpy(with_header + sizeof(header) - 1, out);
        andro_adb_string_free(out);

        if (out_stdout) {
            *out_stdout = with_header;
        } else {
            free(with_header);
        }
        if (out_exit_code) {
            *out_exit_code = 0;
        }
        return 0;
    }

    if (!strcmp(argv[0], "-s")) {
        serial = argv[1];
        i = 2;
    }

    if (argv[i] && !strcmp(argv[i], "shell")) {
        // Join the shell arguments exactly like the adb CLI does: the command
        // is sent to the device as one string.
        size_t len = 0;
        for (size_t j = i + 1; argv[j]; ++j) {
            len += strlen(argv[j]) + 1;
        }
        char *command = malloc(len + 1);
        if (!command) {
            return -1;
        }
        command[0] = '\0';
        for (size_t j = i + 1; argv[j]; ++j) {
            if (j > i + 1) {
                strcat(command, " ");
            }
            strcat(command, argv[j]);
        }

        char *out = NULL;
        char *error = NULL;
        int r = andro_adb_shell(backend->adb, serial, command, &out, &error);
        free(command);

        if (r) {
            if (out_stderr) {
                *out_stderr = dup_string(error ? error
                                               : andro_adb_last_error());
            }
            andro_adb_string_free(error);
            return r;
        }
        if (out_stdout) {
            *out_stdout = out;
        } else {
            andro_adb_string_free(out);
        }
        if (out_exit_code) {
            *out_exit_code = 0;
        }
        return 0;
    }

    // connect/disconnect/tcpip and other commands are not exercised by the
    // device-USB mirror path.
    if (out_stderr) {
        *out_stderr = dup_string("unsupported adb command in the smoke backend");
    }
    return -1;
}

static void
backend_free_string(void *userdata, char *string) {
    (void) userdata;
    andro_adb_string_free(string);
}

static const struct andro_mirror_adb_backend smoke_backend_vtable = {
    .userdata = NULL, // set at runtime
    .start_server = backend_start_server,
    .kill_server = backend_kill_server,
    .forward = backend_forward,
    .forward_remove = backend_forward_remove,
    .reverse = backend_reverse,
    .reverse_remove = backend_reverse_remove,
    .push = backend_push,
    .install = backend_install,
    .execute = backend_execute,
    .free_string = backend_free_string,
};

/* ------------------------------------------------------------------------- */
/* Signals: convert SIGTERM/SIGINT into a clean engine stop                   */
/* ------------------------------------------------------------------------- */

static void *
signal_thread(void *userdata) {
    (void) userdata;
    sigset_t set;
    sigemptyset(&set);
    sigaddset(&set, SIGTERM);
    sigaddset(&set, SIGINT);

    for (;;) {
        int signum = 0;
        if (sigwait(&set, &signum) != 0) {
            return NULL;
        }
        fprintf(stderr, "[smoke] signal %d: requesting engine stop\n", signum);
        andro_mirror_request_stop();
    }
    return NULL;
}

/* ------------------------------------------------------------------------- */
/* Host window (custom chrome + engine view)                                  */
/* ------------------------------------------------------------------------- */

static NSView *g_chrome;
static NSTextField *g_status_label;

static void
add_chrome_overlay(NSWindow *window, const char *serial) {
    if (g_chrome) {
        return;
    }

    NSView *host = window.contentView;
    const CGFloat bar_height = 46;

    NSView *bar = [[NSView alloc]
        initWithFrame:NSMakeRect(0, host.bounds.size.height - bar_height,
                                 host.bounds.size.width, bar_height)];
    bar.wantsLayer = YES;
    bar.layer.backgroundColor =
        [NSColor colorWithCalibratedRed:0.075 green:0.082 blue:0.105
                                  alpha:0.96].CGColor;
    bar.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    bar.layer.zPosition = 100;

    NSTextField *title =
        [NSTextField labelWithString:@"AndroLaunch — In-Process Mirror Engine"];
    title.textColor = [NSColor whiteColor];
    title.font = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold];
    title.frame = NSMakeRect(14, 22, 330, 16);
    [bar addSubview:title];

    NSTextField *status = [NSTextField
        labelWithString:[NSString stringWithFormat:@"host chrome · in-process adb · %s",
                                                   serial]];
    status.textColor = [NSColor colorWithCalibratedWhite:0.65 alpha:1.0];
    status.font = [NSFont systemFontOfSize:10];
    status.frame = NSMakeRect(14, 8, 360, 13);
    [bar addSubview:status];
    g_status_label = status;

    NSButton *stop = [NSButton buttonWithTitle:@"Stop"
                                       target:nil
                                       action:nil];
    stop.frame = NSMakeRect(host.bounds.size.width - 74, 12, 60, 22);
    stop.autoresizingMask = NSViewMinXMargin;
    [host addSubview:bar];

    g_chrome = bar;
}

/* ------------------------------------------------------------------------- */
/* Helpers                                                                    */
/* ------------------------------------------------------------------------- */

static void
usage(const char *argv0) {
    fprintf(stderr,
            "Usage: %s --server <scrcpy-server> [--serial <s>] "
            "[--duration <seconds>] [--adb-port <port>] [--force-forward] "
            "[--log-level <0-4>] [--async] [--sessions <n>] [--camera] "
            "[--start-app <package>]\n",
            argv0);
}

static char *
first_device_serial(andro_adb_server *adb) {
    char *devices = NULL;
    char *error = NULL;
    int r = andro_adb_devices(adb, &devices, &error);
    if (r) {
        fprintf(stderr, "[smoke] could not list devices: %s\n",
                error ? error : andro_adb_last_error());
        andro_adb_string_free(error);
        return NULL;
    }

    char *serial = NULL;
    char *line = devices;
    while (line && *line) {
        char *newline = strchr(line, '\n');
        if (newline) {
            *newline = '\0';
        }
        char *space = strchr(line, ' ');
        if (space) {
            *space = '\0';
            if (*line) {
                serial = dup_string(line);
                break;
            }
        }
        line = newline ? newline + 1 : NULL;
    }

    andro_adb_string_free(devices);
    return serial;
}

struct stop_job {
    andro_adb_server *adb;
    dispatch_semaphore_t done;
};

static void *
stop_job_run(void *userdata) {
    struct stop_job *job = userdata;
    andro_adb_server_stop(job->adb);
    dispatch_semaphore_signal(job->done);
    return NULL;
}

static void
stop_adb_with_watchdog(andro_adb_server *adb) {
    if (!adb) {
        return;
    }

    struct stop_job job = {
        .adb = adb,
        .done = dispatch_semaphore_create(0),
    };

    pthread_t thread;
    if (pthread_create(&thread, NULL, stop_job_run, &job) != 0) {
        andro_adb_server_stop(adb);
        return;
    }

    // The embedded adb server stops quickly on the normal path. If a leaked
    // long-running command still owns the client connection, do not hang the
    // smoke: report it and let process exit reclaim everything.
    long timed_out = dispatch_semaphore_wait(
        job.done,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t) 5 * NSEC_PER_SEC));

    if (timed_out) {
        fprintf(stderr,
                "[smoke] warning: embedded adb server did not stop within 5s "
                "(leaked server command); exiting anyway\n");
        fflush(stderr);
        return;
    }

    pthread_join(thread, NULL);
}

/* ------------------------------------------------------------------------- */
/* Async pump mode                                                            */
/* ------------------------------------------------------------------------- */

struct async_ctx {
    NSWindow *window;
    const char *serial;
    andro_mirror *session;
    int duration; /* seconds, 0 = until stopped/signal */
    int session_index;
    CFAbsoluteTime start_time;
    _Atomic(bool) stop_requested;
    _Atomic(bool) finished;
};

static void
async_set_status(struct async_ctx *ctx, NSString *text) {
    (void) ctx;
    if (g_status_label) {
        g_status_label.stringValue = text;
    }
}

static void
async_on_state(void *userdata, enum andro_mirror_state state) {
    struct async_ctx *ctx = userdata;

    switch (state) {
        case ANDRO_MIRROR_STATE_CONNECTING:
            async_set_status(ctx, @"connecting to device…");
            break;
        case ANDRO_MIRROR_STATE_STREAMING:
            if (!g_chrome) {
                add_chrome_overlay(ctx->window, ctx->serial);
            }
            break;
        case ANDRO_MIRROR_STATE_DISCONNECTED:
            async_set_status(ctx, @"device disconnected");
            break;
        case ANDRO_MIRROR_STATE_ERROR:
            async_set_status(ctx, @"engine error (see log)");
            break;
        case ANDRO_MIRROR_STATE_STOPPED:
            async_set_status(ctx, @"stopped");
            break;
        case ANDRO_MIRROR_STATE_IDLE:
        default:
            break;
    }
}

static void
async_on_connected(void *userdata, const char *device_name) {
    struct async_ctx *ctx = userdata;

    if (!g_chrome) {
        add_chrome_overlay(ctx->window, ctx->serial);
    }
    async_set_status(ctx, [NSString
        stringWithFormat:@"streaming · %s · host-pumped",
                         device_name && *device_name ? device_name
                                                     : ctx->serial]);
}

static void
async_on_finished(void *userdata, int result) {
    struct async_ctx *ctx = userdata;
    async_set_status(ctx, [NSString stringWithFormat:@"finished (%d)", result]);
}

static void
async_wake_run_loop(void) {
    [NSApp stop:nil];
    // NSApp only returns from -run after processing one more event.
    NSEvent *event = [NSEvent
        otherEventWithType:NSEventTypeApplicationDefined
                  location:NSZeroPoint
             modifierFlags:0
                 timestamp:0
              windowNumber:0
                   context:nil
                   subtype:0
                     data1:0
                     data2:0];
    [NSApp postEvent:event atStart:NO];
}

/*
 * Run one or more async sessions through the real AppKit run loop:
 *   - a 60 Hz timer calls andro_mirror_pump(session, 0),
 *   - a 10 Hz timer enforces --duration by calling andro_mirror_stop(),
 *   - the engine callbacks update the host chrome,
 *   - when pump reports FINISHED the app loop is stopped and the session
 *     destroyed; --sessions > 1 creates a second session afterwards to prove
 *     sequential sessions in one process.
 */
static int
run_async_sessions(NSWindow *window, NSView *content,
                   struct andro_mirror_options *options,
                   struct andro_mirror_adb_backend *vtable, int duration,
                   int sessions) {
    int overall = ANDRO_MIRROR_OK;

    for (int i = 0; i < sessions; ++i) {
        if (g_chrome) {
            [g_chrome removeFromSuperview];
            g_chrome = nil;
            g_status_label = nil;
        }

        struct async_ctx ctx = {
            .window = window,
            .serial = options->serial,
            .duration = duration,
            .session_index = i,
        };
        atomic_init(&ctx.stop_requested, false);
        atomic_init(&ctx.finished, false);

        struct andro_mirror_callbacks callbacks = {
            .userdata = &ctx,
            .on_state_changed = async_on_state,
            .on_device_connected = async_on_connected,
            .on_finished = async_on_finished,
        };

        fprintf(stderr, "[smoke] async session %d/%d: create\n", i + 1,
                sessions);
        fflush(stderr);

        ctx.session = andro_mirror_create(options, vtable,
                                          (__bridge void *) content,
                                          &callbacks);
        if (!ctx.session) {
            const char *error = andro_mirror_last_error();
            fprintf(stderr, "[smoke] async create failed: %s\n",
                    error && *error ? error : "(no error)");
            fflush(stderr);
            return ANDRO_MIRROR_ERROR;
        }

        ctx.start_time = CFAbsoluteTimeGetCurrent();

        struct async_ctx *ctx_ptr = &ctx;

        __block NSTimer *pump_timer =
            [NSTimer scheduledTimerWithTimeInterval:1.0 / 60.0
                                            repeats:YES
                                              block:^(NSTimer *timer) {
            struct async_ctx *c = ctx_ptr;
            int r = andro_mirror_pump(c->session, 0);
            if (r == ANDRO_MIRROR_PUMP_FINISHED) {
                [timer invalidate];
                atomic_store(&c->finished, true);
                async_wake_run_loop();
            }
        }];

        __block NSTimer *duration_timer = nil;
        if (duration > 0) {
            duration_timer =
                [NSTimer scheduledTimerWithTimeInterval:0.1
                                                repeats:YES
                                                  block:^(NSTimer *timer) {
                struct async_ctx *c = ctx_ptr;
                if (CFAbsoluteTimeGetCurrent() - c->start_time
                        >= c->duration
                        && !atomic_load(&c->stop_requested)) {
                    atomic_store(&c->stop_requested, true);
                    fprintf(stderr,
                            "[smoke] async duration reached: "
                            "andro_mirror_stop()\n");
                    fflush(stderr);
                    andro_mirror_stop(c->session);
                    [timer invalidate];
                }
            }];
        }

        // Drive the host's own run loop; SDL's events are pumped from within
        // andro_mirror_pump() in the timer above.
        if (!andro_mirror_is_finished(ctx.session)) {
            [NSApp run];
        }

        [pump_timer invalidate];
        [duration_timer invalidate];

        // Safety net: finish the teardown if the loop was interrupted early.
        while (!andro_mirror_is_finished(ctx.session)) {
            andro_mirror_pump(ctx.session, 100);
        }

        int result = andro_mirror_result(ctx.session);
        const char *error = andro_mirror_last_error();
        andro_mirror_destroy(ctx.session);

        fprintf(stderr, "[smoke] async session %d finished: result=%d%s%s\n",
                i + 1, result, error && *error ? " — " : "",
                error ? error : "");
        fflush(stderr);

        overall = result;
        if (result != ANDRO_MIRROR_OK && result != ANDRO_MIRROR_DISCONNECTED) {
            break;
        }
    }

    return overall;
}

/* ------------------------------------------------------------------------- */
/* main                                                                       */
/* ------------------------------------------------------------------------- */

int
main(int argc, char *argv[]) {
    const char *server_path = NULL;
    const char *serial_arg = NULL;
    const char *log_level_arg = NULL;
    int duration = SMOKE_DEFAULT_DURATION;
    int adb_port = SMOKE_DEFAULT_ADB_PORT;
    bool force_forward = false;
    bool async_mode = false;
    int sessions = 1;
    bool camera = false;
    const char *start_app = NULL;

    for (int i = 1; i < argc; ++i) {
        if (!strcmp(argv[i], "--server") && i + 1 < argc) {
            server_path = argv[++i];
        } else if (!strcmp(argv[i], "--serial") && i + 1 < argc) {
            serial_arg = argv[++i];
        } else if (!strcmp(argv[i], "--duration") && i + 1 < argc) {
            duration = atoi(argv[++i]);
        } else if (!strcmp(argv[i], "--adb-port") && i + 1 < argc) {
            adb_port = atoi(argv[++i]);
        } else if (!strcmp(argv[i], "--log-level") && i + 1 < argc) {
            log_level_arg = argv[++i];
        } else if (!strcmp(argv[i], "--force-forward")) {
            force_forward = true;
        } else if (!strcmp(argv[i], "--async")) {
            async_mode = true;
        } else if (!strcmp(argv[i], "--sessions") && i + 1 < argc) {
            sessions = atoi(argv[++i]);
            if (sessions < 1) {
                sessions = 1;
            }
        } else if (!strcmp(argv[i], "--camera")) {
            camera = true;
        } else if (!strcmp(argv[i], "--start-app") && i + 1 < argc) {
            start_app = argv[++i];
        } else if (!strcmp(argv[i], "--help") || !strcmp(argv[i], "-h")) {
            usage(argv[0]);
            return 2;
        } else {
            fprintf(stderr, "[smoke] unknown argument: %s\n", argv[i]);
            usage(argv[0]);
            return 2;
        }
    }

    if (!server_path) {
        fprintf(stderr, "[smoke] --server is required\n");
        usage(argv[0]);
        return 2;
    }

    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];

        fprintf(stderr, "[smoke] %s\n", andro_mirror_version());

        // Block the termination signals in all threads we create; a dedicated
        // thread turns them into a clean engine stop.
        sigset_t sigs;
        sigemptyset(&sigs);
        sigaddset(&sigs, SIGTERM);
        sigaddset(&sigs, SIGINT);
        pthread_sigmask(SIG_BLOCK, &sigs, NULL);

        pthread_t sig_thread;
        if (pthread_create(&sig_thread, NULL, signal_thread, NULL) != 0) {
            fprintf(stderr, "[smoke] could not start signal thread\n");
            return 1;
        }

        andro_adb_server *adb = NULL;
        int r = andro_adb_server_start(adb_port, &adb);
        if (r) {
            fprintf(stderr, "[smoke] could not start in-process adb server "
                            "(port %d): %s\n",
                    adb_port, andro_adb_last_error());
            return 1;
        }
        fprintf(stderr, "[smoke] in-process adb server port=%d (%s)\n",
                andro_adb_server_port(adb), andro_adb_version());

        char *serial = serial_arg ? dup_string(serial_arg)
                                  : first_device_serial(adb);
        if (!serial) {
            fprintf(stderr, "[smoke] no adb device found over the in-process "
                            "adb (USB)\n");
            stop_adb_with_watchdog(adb);
            return 1;
        }
        fprintf(stderr, "[smoke] device serial=%s\n", serial);

        struct smoke_backend backend = {
            .adb = adb,
            .serial = serial,
        };
        struct andro_mirror_adb_backend vtable = smoke_backend_vtable;
        vtable.userdata = &backend;

        // Host-owned window with our own chrome. The engine renders into the
        // content view; AppKit owns geometry, visibility and focus.
        NSRect rect = NSMakeRect(120, 80, 520, 940);
        NSWindow *window = [[NSWindow alloc]
            initWithContentRect:rect
                      styleMask:(NSWindowStyleMaskTitled
                                 | NSWindowStyleMaskClosable
                                 | NSWindowStyleMaskResizable
                                 | NSWindowStyleMaskMiniaturizable)
                        backing:NSBackingStoreBuffered
                          defer:NO];
        window.title = @"AndroLaunch — In-Process Mirror (engine smoke)";
        window.releasedWhenClosed = NO;

        NSView *content = window.contentView;
        content.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

        [window makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES];

        // Let AppKit lay the window out once before SDL takes over its view.
        [NSApp nextEventMatchingMask:NSEventMaskAny
                           untilDate:[NSDate dateWithTimeIntervalSinceNow:0.2]
                              inMode:NSDefaultRunLoopMode
                             dequeue:YES];

        // SDL wraps this window when the engine starts and adds its Metal view
        // above the existing subviews; add our chrome overlay afterwards so it
        // stays above the video. In blocking mode this timer runs on the host
        // run loop, which SDL pumps; in async mode the connected callback adds
        // the chrome instead.
        if (!async_mode) {
            [NSTimer scheduledTimerWithTimeInterval:0.7
                                            repeats:NO
                                              block:^(NSTimer *timer) {
                (void) timer;
                add_chrome_overlay(window, serial);
            }];
        }

        printf("WINDOW_ID=%d\n", (int) window.windowNumber);
        fflush(stdout);

        struct andro_mirror_options options = {
            .serial = serial,
            .server_path = server_path,
            .max_size = 0,
            .max_fps = 0,
            .video_bit_rate = 0,
            .audio = false,
            .force_adb_forward = force_forward,
            .time_limit_ms = (!async_mode && duration > 0)
                                 ? (uint32_t) duration * 1000u
                                 : 0,
            .log_level = log_level_arg ? (enum andro_mirror_log_level)
                                             atoi(log_level_arg)
                                       : ANDRO_MIRROR_LOG_INFO,
            .video_source = camera ? ANDRO_MIRROR_VIDEO_SOURCE_CAMERA
                                   : ANDRO_MIRROR_VIDEO_SOURCE_DISPLAY,
            .start_app = start_app,
        };

        fprintf(stderr, "[smoke] running engine: serial=%s server=%s "
                        "duration=%ds force_forward=%d mode=%s sessions=%d\n",
                serial, server_path, duration, (int) force_forward,
                async_mode ? "async-pump" : "blocking", sessions);
        fflush(stderr);

        int result;
        if (async_mode) {
            result = run_async_sessions(window, content, &options, &vtable,
                                        duration, sessions);
        } else {
            result = andro_mirror_run(&options, &vtable,
                                      (__bridge void *) content);
        }

        const char *error = andro_mirror_last_error();
        fprintf(stderr, "[smoke] engine returned %d%s%s\n", result,
                error && *error ? " — " : "", error ? error : "");
        fflush(stderr);

        // The host owns window teardown.
        if (g_chrome) {
            [g_chrome removeFromSuperview];
            g_chrome = nil;
        }
        [window orderOut:nil];
        [window close];

        stop_adb_with_watchdog(adb);

        printf("SMOKE_RESULT=%d\n", result);
        fflush(stdout);

        // A disconnected device or a clean stop is a successful smoke run:
        // the point is that the engine rendered without subprocesses.
        return (result == ANDRO_MIRROR_OK
                || result == ANDRO_MIRROR_DISCONNECTED) ? 0 : 1;
    }
}
