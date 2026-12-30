/*
 * andro_adb.h — in-process AOSP adb for AndroLaunch.
 *
 * The library starts the adb host server on a worker thread inside the
 * application process and exposes the operations AndroLaunch needs. It never
 * launches an external `adb` executable and never requires the user to install
 * platform-tools. One server instance per process is supported.
 *
 * The API is C so it can be consumed from Swift (bridging header), C# (P/Invoke)
 * and Qt without language bindings.
 */
#ifndef ANDRO_ADB_H
#define ANDRO_ADB_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct andro_adb_server andro_adb_server;

enum {
    ANDRO_ADB_OK = 0,
    ANDRO_ADB_ERROR = -1,
    ANDRO_ADB_INVALID_ARGUMENT = -2,
    ANDRO_ADB_ALREADY_RUNNING = -3,
    ANDRO_ADB_NOT_RUNNING = -4,
    ANDRO_ADB_CANCELLED = -5,
};

/*
 * Start the embedded adb server.
 *
 * port        Loopback TCP port for the private adb server (1..65535). Use a
 *             port that is not 5037 so a system adb installation cannot
 *             interfere with the app's server.
 * out_server  Receives the server handle on success.
 *
 * Must be called once per process. The server runs on an internal thread; the
 * calling thread is not blocked after startup completes.
 */
int andro_adb_server_start(int port, andro_adb_server **out_server);

/* Stop the embedded server and join its thread. Safe on a NULL handle. */
void andro_adb_server_stop(andro_adb_server *server);

/* Port the server is listening on, or -1. */
int andro_adb_server_port(const andro_adb_server *server);

/*
 * Cancellation token for long-running device operations.
 *
 * An operation polls the token and registers the file descriptors it is
 * blocked on. andro_adb_op_cancel() may be called from any thread; it shuts
 * the registered descriptors down so a blocking read or wait returns
 * promptly. The caller owns the token and must not free it while an operation
 * that receives it is still running.
 */
typedef struct andro_adb_op andro_adb_op;

andro_adb_op *andro_adb_op_create(void);

/* Mark cancelled and unblock in-flight I/O. Idempotent; NULL is ignored. */
void andro_adb_op_cancel(andro_adb_op *op);

/* 1 if cancelled, 0 otherwise (also 0 for NULL). */
int andro_adb_op_cancelled(const andro_adb_op *op);

/* Release a token. Does not cancel operations (see the ownership note). */
void andro_adb_op_free(andro_adb_op *op);

/*
 * Run a raw adb host service request against the in-process server, e.g.
 * "host:devices-l", "host:version", "host:kill". The returned string is
 * heap-allocated (NUL terminated) and must be released with
 * andro_adb_string_free(). On failure *out_error is set when non-NULL.
 */
int andro_adb_query(andro_adb_server *server, const char *service,
                    char **out, char **out_error);

/* "host:devices-l" convenience wrapper. */
int andro_adb_devices(andro_adb_server *server, char **out,
                      char **out_error);

/*
 * Run a remote shell command on one device and return its combined output.
 * `serial` must be a serial from andro_adb_devices().
 */
int andro_adb_shell(andro_adb_server *server, const char *serial,
                    const char *command, char **out, char **out_error);

/*
 * Streaming shell session.
 *
 * The session uses the adb shell-v2 protocol when the device supports it,
 * which keeps stdout and stderr separate and reports the remote exit status.
 * If the device rejects shell v2, the session degrades to the raw shell
 * service (merged output, no exit status).
 *
 * I/O is not serialized against other adb client operations: only transport
 * selection and connection happen inside the client lock. andro_adb_shell_*
 * calls are safe to use from multiple threads as long as reads are issued by
 * one thread at a time; wait may drain remaining output on another thread.
 * close and cancel may be called while a read or wait is blocked.
 */
typedef struct andro_adb_shell_handle andro_adb_shell_handle;

enum {
    /* out_stream value: no more data (end of stream). */
    ANDRO_ADB_STREAM_NONE = 0,
    ANDRO_ADB_STREAM_STDOUT = 1,
    ANDRO_ADB_STREAM_STDERR = 2,
};

/*
 * Open a shell session for `command`. Returns ANDRO_ADB_OK and a handle on
 * success. The handle must be released with andro_adb_shell_close().
 */
int andro_adb_shell_open(andro_adb_server *server, const char *serial,
                         const char *command,
                         andro_adb_shell_handle **out_handle,
                         char **out_error);

/*
 * Same as andro_adb_shell_open(), but allows the connection phase (transport
 * selection and shell service open) to be cancelled through `op`. The token
 * only covers open; use andro_adb_shell_cancel() for the session afterwards.
 */
int andro_adb_shell_open_op(andro_adb_server *server, const char *serial,
                            const char *command, andro_adb_op *op,
                            andro_adb_shell_handle **out_handle,
                            char **out_error);

/*
 * Block until output is available, the remote shell ends, or the handle is
 * cancelled. At most `capacity` bytes are written to `buffer`; *out_size is
 * set to the byte count and *out_stream to ANDRO_ADB_STREAM_STDOUT or
 * ANDRO_ADB_STREAM_STDERR. End of stream returns ANDRO_ADB_OK with
 * *out_size = 0 and *out_stream = ANDRO_ADB_STREAM_NONE. A cancelled session
 * returns ANDRO_ADB_CANCELLED.
 */
int andro_adb_shell_read(andro_adb_shell_handle *handle, char *buffer,
                         size_t capacity, size_t *out_size, int *out_stream,
                         char **out_error);

/*
 * Block until the remote shell ends, discarding any output that has not been
 * read yet, and store its exit status. *out_exit_code is -1 when the device
 * did not report a status (raw fallback, cancellation, or disconnect).
 * Returns ANDRO_ADB_OK; a cancelled session still reports -1.
 */
int andro_adb_shell_wait(andro_adb_shell_handle *handle, int *out_exit_code,
                         char **out_error);

/* Thread-safe cancellation: unblocks a pending read/wait. NULL is ignored. */
void andro_adb_shell_cancel(andro_adb_shell_handle *handle);

/*
 * Cancel and release a handle. No other call may use the handle afterwards.
 * A read blocked in another thread observes cancellation; its state is kept
 * alive until it returns.
 */
void andro_adb_shell_close(andro_adb_shell_handle *handle);

/*
 * Run a shell command to completion, returning separate stdout/stderr byte
 * buffers and the remote exit status. `op` may be NULL. A cancelled operation
 * returns ANDRO_ADB_CANCELLED and no output. Buffers are heap-allocated,
 * NUL-terminated and released with andro_adb_string_free(); the length
 * arguments exclude the NUL when non-NULL.
 */
int andro_adb_shell_bytes(andro_adb_server *server, const char *serial,
                          const char *command, andro_adb_op *op,
                          char **out_stdout, size_t *out_stdout_len,
                          char **out_stderr, size_t *out_stderr_len,
                          int *out_exit_code, char **out_error);

/*
 * Establish an adb forward: local (e.g. "tcp:27183" or "tcp:0") -> remote
 * (e.g. "localabstract:scrcpy_1234"). If the local port was 0, *out_resolved
 * receives the port chosen by the server. The strings are heap-allocated and
 * must be released with andro_adb_string_free().
 */
int andro_adb_forward(andro_adb_server *server, const char *serial,
                      const char *local, const char *remote,
                      char **out_resolved, char **out_error);

/* Remove a forward previously created for the device. */
int andro_adb_forward_remove(andro_adb_server *server, const char *serial,
                             const char *local, char **out_error);

/*
 * Establish an adb reverse: remote device socket (e.g.
 * "localabstract:scrcpy_1234") <- local host socket (e.g. "tcp:27183").
 */
int andro_adb_reverse(andro_adb_server *server, const char *serial,
                      const char *remote, const char *local,
                      char **out_resolved, char **out_error);

/* Remove a reverse previously created for the device. */
int andro_adb_reverse_remove(andro_adb_server *server, const char *serial,
                             const char *remote, char **out_error);

/*
 * Push one local file to the device. Uses adb's file-sync protocol, so it works
 * for the scrcpy-server jar and app APKs without a shell/base64 workaround.
 */
int andro_adb_push(andro_adb_server *server, const char *serial,
                   const char *local_path, const char *remote_path,
                   char **out_error);

/*
 * Pull one device file to the host through adb's file-sync protocol.
 */
int andro_adb_pull(andro_adb_server *server, const char *serial,
                   const char *remote_path, const char *local_path,
                   char **out_error);

/*
 * Cancellable pull of one remote file or directory tree. Uses its own file-sync
 * connection so the transfer holds no process-global adb client state and other
 * adb calls keep working. `op` may be NULL. Destination handling matches
 * `adb pull`: an existing local directory receives the remote basename,
 * otherwise `local_path` is the destination.
 */
int andro_adb_pull_op(andro_adb_server *server, const char *serial,
                      const char *remote_path, const char *local_path,
                      andro_adb_op *op, char **out_error);

/*
 * Install one APK. Implemented as a file-sync push to a temporary device path
 * followed by `pm install -r -t`; the temporary file is removed afterwards.
 */
int andro_adb_install(andro_adb_server *server, const char *serial,
                      const char *apk_path, char **out_error);

/*
 * Install several APKs atomically with `pm install-multiple -r -t`. Each APK is
 * pushed with the file-sync protocol, then all temporary files are removed.
 * `op` may be NULL and is polled between steps.
 */
int andro_adb_install_multiple(andro_adb_server *server, const char *serial,
                               const char *const *apk_paths, size_t count,
                               andro_adb_op *op, char **out_error);

/*
 * Run an arbitrary device service and return its raw output bytes, e.g.
 * "exec:screencap -p", "tcpip:5555", "shell,v2,raw:getprop ro.product.model".
 * The output is binary-safe and heap-allocated (NUL terminated); *out_len
 * excludes the terminator. `op` may be NULL.
 *
 * A service beginning with "emu:" is routed to the emulator console instead of
 * the device transport: the remainder is the console command with ':' mapped
 * to spaces ("emu:kill", "emu:avd:name").
 */
int andro_adb_device_service(andro_adb_server *server, const char *serial,
                             const char *service, andro_adb_op *op, char **out,
                             size_t *out_len, char **out_error);

/*
 * Run a command through the device's exec service (the in-process equivalent
 * of `adb exec-out`) and return its raw stdout bytes.
 */
int andro_adb_exec_out(andro_adb_server *server, const char *serial,
                       const char *command, andro_adb_op *op, char **out,
                       size_t *out_len, char **out_error);

/*
 * Send one command to the emulator console and return the console output.
 * `serial` must identify an emulator ("emulator-5554") or be NULL when exactly
 * one emulator is connected. Authentication uses the standard
 * ~/.emulator_console_auth_token file.
 */
int andro_adb_emu_command(andro_adb_server *server, const char *serial,
                          const char *command, andro_adb_op *op, char **out,
                          size_t *out_len, char **out_error);

/* `emu kill` convenience wrapper. */
int andro_adb_emu_kill(andro_adb_server *server, const char *serial,
                       char **out_error);

/*
 * Restart adbd in TCP mode on `port` (the in-process equivalent of
 * `adb tcpip PORT`). *out receives the device response when non-NULL.
 */
int andro_adb_tcpip(andro_adb_server *server, const char *serial, int port,
                    char **out, char **out_error);

/*
 * Run one host service (e.g. "connect:host:port", "disconnect:serial",
 * "pair:code:host:port", "mdns:check") and return its response string. This is
 * the in-process equivalent of the corresponding adb client command; no adb
 * executable is spawned.
 */
int andro_adb_host_command(andro_adb_server *server, const char *service,
                           char **out, char **out_error);

/* Free strings returned by this API. NULL is ignored. */
void andro_adb_string_free(char *string);

/* Library and underlying adb version, e.g. "andro-adb/1 37.0.0p1". */
const char *andro_adb_version(void);

/* Last error recorded by any API call on the current thread, or "". */
const char *andro_adb_last_error(void);

#ifdef __cplusplus
}
#endif

#endif /* ANDRO_ADB_H */
