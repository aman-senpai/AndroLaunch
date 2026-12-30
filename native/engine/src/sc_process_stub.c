/*
 * sc_process_stub.c — no-subprocess implementation of scrcpy's process layer.
 *
 * libandro_mirror must never fork or exec: adb is provided in-process by the
 * host backend (see andro_mirror_adb_backend). The upstream fork still contains
 * app/src/util/process.c for the stock CLI build, but the engine library target
 * excludes it and compiles this file instead, so the resulting dylib has no
 * references to fork/exec/posix_spawn at all.
 *
 * Every entry point fails loudly instead of silently spawning something. The
 * engine legitimately reaches these functions only through paths that are
 * disabled by the embedded build (the stock adb subprocess fallback); if a code
 * path ever calls one, it is a bug we want to see immediately.
 */

#include "util/process.h"

#include <stdbool.h>
#include <stddef.h>
#include <sys/types.h>

#include "util/log.h"

#define PROCESS_DISABLED(what) \
    LOGE("%s called, but this build of the mirror engine never spawns " \
         "processes (adb goes through the host backend)", what)

enum sc_process_result
sc_process_execute(const char *const argv[], sc_pid *pid, unsigned flags) {
    (void) argv;
    (void) flags;
    PROCESS_DISABLED("sc_process_execute()");
    if (pid) {
        *pid = SC_PROCESS_NONE;
    }
    return SC_PROCESS_ERROR_GENERIC;
}

enum sc_process_result
sc_process_execute_p(const char *const argv[], sc_pid *pid, unsigned flags,
                     sc_pipe *pin, sc_pipe *pout, sc_pipe *perr) {
    (void) argv;
    (void) flags;
    (void) pin;
    (void) pout;
    (void) perr;
    PROCESS_DISABLED("sc_process_execute_p()");
    if (pid) {
        *pid = SC_PROCESS_NONE;
    }
    return SC_PROCESS_ERROR_GENERIC;
}

bool
sc_process_terminate(sc_pid pid) {
    (void) pid;
    PROCESS_DISABLED("sc_process_terminate()");
    return false;
}

sc_exit_code
sc_process_wait(sc_pid pid, bool close) {
    (void) pid;
    (void) close;
    PROCESS_DISABLED("sc_process_wait()");
    return SC_EXIT_CODE_NONE;
}

void
sc_process_close(sc_pid pid) {
    (void) pid;
    PROCESS_DISABLED("sc_process_close()");
}

ssize_t
sc_pipe_read(sc_pipe pipe, char *data, size_t len) {
    (void) pipe;
    (void) data;
    (void) len;
    PROCESS_DISABLED("sc_pipe_read()");
    return -1;
}

ssize_t
sc_pipe_read_all(sc_pipe pipe, char *data, size_t len) {
    (void) pipe;
    (void) data;
    (void) len;
    PROCESS_DISABLED("sc_pipe_read_all()");
    return -1;
}

void
sc_pipe_close(sc_pipe pipe) {
    (void) pipe;
    PROCESS_DISABLED("sc_pipe_close()");
}

bool
sc_process_observer_init(struct sc_process_observer *observer, sc_pid pid,
                         const struct sc_process_listener *listener,
                         void *listener_userdata) {
    (void) observer;
    (void) pid;
    (void) listener;
    (void) listener_userdata;
    PROCESS_DISABLED("sc_process_observer_init()");
    return false;
}

bool
sc_process_observer_timedwait(struct sc_process_observer *observer,
                              sc_tick deadline) {
    (void) observer;
    (void) deadline;
    return false;
}

void
sc_process_observer_join(struct sc_process_observer *observer) {
    (void) observer;
}

void
sc_process_observer_destroy(struct sc_process_observer *observer) {
    (void) observer;
}
