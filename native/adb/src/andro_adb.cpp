// In-process AOSP adb embedding for AndroLaunch.
//
// This translation unit is the only place that knows about adb's C++ host
// library. It starts the adb server on a worker thread, serializes client
// access to adb's process-global transport state and exposes a small stable C
// surface (andro_adb.h) to the app.

#include "andro_adb.h"

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <memory>
#include <mutex>
#include <new>
#include <set>
#include <string>
#include <sys/stat.h>
#include <thread>
#include <vector>

#include "adb.h"
#include "adb_io.h"
#include "adb_utils.h"
#include "client/file_sync_client.h"
#include "file_sync_protocol.h"
#include "client/adb_client.h"
#include "shell_protocol.h"
#include "socket_spec.h"
#include "sysdeps.h"
#include "sysdeps/network.h"

// Implemented by the AOSP patch in patches/adb-embedded.patch.
extern "C" void adb_set_embedded_mode(int enabled);
extern "C" int adb_is_embedded_mode();

struct ShellState;

// Outlives the server object so operations that are still unwinding after
// andro_adb_server_stop() never touch freed memory.
struct OpRegistry {
    std::mutex mutex;
    std::set<andro_adb_op*> active;
    bool stopping = false;
};

struct andro_adb_server {
    int port = -1;
    std::string socket_spec;
    std::thread server_thread;
    std::atomic<bool> running{false};
    // Serializes adb's process-global transport selection. Held only while a
    // transport is selected and a service is opened, never for command I/O.
    std::mutex client_mutex;
    std::thread::id server_thread_id;
    // Shell sessions opened against this server. stop() cancels them so a
    // blocked reader does not keep the server alive.
    std::mutex handles_mutex;
    std::vector<std::weak_ptr<ShellState>> shell_handles;
    std::shared_ptr<OpRegistry> op_registry = std::make_shared<OpRegistry>();
};

struct andro_adb_op {
    mutable std::mutex mutex;
    bool cancelled = false;
    std::set<int> fds;

    void attach(int fd) {
        std::lock_guard<std::mutex> lock(mutex);
        if (cancelled) {
            adb_shutdown(fd, SHUT_RDWR);
        } else {
            fds.insert(fd);
        }
    }

    void detach(int fd) {
        std::lock_guard<std::mutex> lock(mutex);
        fds.erase(fd);
    }

    void cancel() {
        std::lock_guard<std::mutex> lock(mutex);
        cancelled = true;
        for (int fd : fds) {
            adb_shutdown(fd, SHUT_RDWR);
        }
    }

    bool is_cancelled() const {
        std::lock_guard<std::mutex> lock(mutex);
        return cancelled;
    }
};

// Shared by a C handle and any read/wait call in flight. The fd is closed only
// when the last reference disappears, i.e. after blocked I/O has returned.
struct ShellState {
    std::mutex mutex;
    std::mutex io_mutex;
    unique_fd fd;
    bool protocol_v2 = false;
    std::unique_ptr<ShellProtocol> protocol;
    bool cancelled = false;
    bool shutdown_done = false;
    bool finished = false;
    bool have_exit_code = false;
    int exit_code = -1;
    std::string pending;
    int pending_stream = ANDRO_ADB_STREAM_NONE;
};

struct andro_adb_shell_handle {
    std::shared_ptr<ShellState> state;
};

namespace {

std::mutex g_lifecycle_mutex;
andro_adb_server* g_server = nullptr;
thread_local std::string t_last_error;

void set_last_error(const std::string& error) {
    t_last_error = error;
}

char* dup_c_string(const std::string& value) {
    char* out = static_cast<char*>(std::malloc(value.size() + 1));
    if (!out) {
        return nullptr;
    }
    std::memcpy(out, value.data(), value.size());
    out[value.size()] = '\0';
    return out;
}

int fail_with(int code, const std::string& error, char** out_error) {
    set_last_error(error);
    if (out_error) {
        *out_error = dup_c_string(error);
    }
    return code;
}

int fail(const std::string& error, char** out_error) {
    return fail_with(ANDRO_ADB_ERROR, error, out_error);
}

bool wait_for_listener(int port, int timeout_ms) {
    const auto deadline = std::chrono::steady_clock::now() +
                          std::chrono::milliseconds(timeout_ms);
    while (std::chrono::steady_clock::now() < deadline) {
        std::string error;
        int fd = network_loopback_client(port, SOCK_STREAM, &error);
        if (fd >= 0) {
            unix_close(fd);
            return true;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(25));
    }
    return false;
}

char* dup_bytes(const std::string& value, size_t* out_len) {
    char* out = static_cast<char*>(std::malloc(value.size() + 1));
    if (!out) {
        if (out_len) *out_len = 0;
        return nullptr;
    }
    std::memcpy(out, value.data(), value.size());
    out[value.size()] = '\0';
    if (out_len) *out_len = value.size();
    return out;
}

// Registers an operation's cancellation token with the server so
// andro_adb_server_stop() can cancel it. The registry is shared so a thread
// that is still unwinding after stop() does not touch freed server memory.
struct OpUse {
    std::shared_ptr<OpRegistry> registry;
    andro_adb_op* op = nullptr;
    bool accepted = true;

    OpUse(andro_adb_server* server, andro_adb_op* token)
        : registry(server->op_registry), op(token) {
        if (!op) {
            return;
        }
        std::lock_guard<std::mutex> lock(registry->mutex);
        if (registry->stopping) {
            accepted = false;
            return;
        }
        registry->active.insert(op);
    }

    ~OpUse() {
        if (!op) {
            return;
        }
        std::lock_guard<std::mutex> lock(registry->mutex);
        registry->active.erase(op);
    }
};

// Makes a blocking fd watchable by a cancellation token for the duration of a
// single I/O call.
struct OpFdScope {
    andro_adb_op* op;
    int fd;

    OpFdScope(andro_adb_op* token, int descriptor) : op(token), fd(descriptor) {
        if (op) {
            op->attach(fd);
        }
    }

    ~OpFdScope() {
        if (op) {
            op->detach(fd);
        }
    }
};

// Opens one device service without touching adb's process-global transport
// state: the transport is selected explicitly in the tport handshake and the
// returned fd is independent of any global. Blocking steps register the socket
// with `op`, so cancellation interrupts even transport selection.
unique_fd connect_serial_service(andro_adb_server* server, const char* serial,
                                 const std::string& service, andro_adb_op* op,
                                 std::string* error) {
    std::string reason;
    unique_fd fd;
    if (!socket_spec_connect(&fd, server->socket_spec, nullptr, nullptr,
                             &reason)) {
        *error = "cannot connect to in-process adb server: " + reason;
        return {};
    }

    OpFdScope scope(op, fd.get());
    std::string transport = std::string("host:tport:serial:") + serial;
    if (!SendProtocolString(fd, transport)) {
        *error = "write failure while selecting adb transport";
        return {};
    }
    if (!adb_status(fd, error)) {
        return {};
    }
    TransportId transport_id = 0;
    if (!ReadFdExactly(fd, &transport_id, sizeof(transport_id))) {
        *error = "failed to read transport id from adb server";
        return {};
    }
    if (!SendProtocolString(fd, service)) {
        *error = "write failure while opening adb service";
        return {};
    }
    if (!adb_status(fd, error)) {
        return {};
    }
    return fd;
}

// Must be called with server->client_mutex held: adb_query uses process-global
// transport state internally.
bool host_query_locked(andro_adb_server* server, const std::string& service,
                       std::string* result, std::string* error) {
    std::lock_guard<std::mutex> lock(server->client_mutex);
    std::string host_service = service.rfind("host:", 0) == 0
                                   ? service
                                   : std::string("host:") + service;
    return adb_query(host_service, result, error);
}

int shell_open_impl(andro_adb_server* server, const char* serial,
                    const char* command, andro_adb_op* op,
                    std::shared_ptr<ShellState>* out_state,
                    std::string* error) {
    const std::string v2_service = std::string("shell,v2,raw:") + command;
    const std::string raw_service = std::string("shell,raw:") + command;

    std::string first_error;
    unique_fd fd = connect_serial_service(server, serial, v2_service, op,
                                          &first_error);
    bool protocol_v2 = fd >= 0;
    if (fd < 0) {
        if (op && op->is_cancelled()) {
            *error = "shell cancelled";
            return ANDRO_ADB_CANCELLED;
        }
        std::string fallback_error;
        fd = connect_serial_service(server, serial, raw_service, op,
                                    &fallback_error);
        if (fd < 0) {
            if (op && op->is_cancelled()) {
                *error = "shell cancelled";
                return ANDRO_ADB_CANCELLED;
            }
            *error = first_error.empty()
                         ? fallback_error
                         : first_error + " (raw fallback: " + fallback_error + ")";
            return ANDRO_ADB_ERROR;
        }
    }

    auto state = std::make_shared<ShellState>();
    state->protocol_v2 = protocol_v2;
    state->fd = std::move(fd);
    if (protocol_v2) {
        state->protocol = std::make_unique<ShellProtocol>(state->fd.get());
    }

    {
        std::lock_guard<std::mutex> lock(server->handles_mutex);
        auto& handles = server->shell_handles;
        handles.erase(std::remove_if(handles.begin(), handles.end(),
                                     [](const std::weak_ptr<ShellState>& weak) {
                                         return weak.expired();
                                     }),
                      handles.end());
        handles.push_back(state);
    }

    *out_state = std::move(state);
    return ANDRO_ADB_OK;
}

void cancel_shell_state(const std::shared_ptr<ShellState>& state) {
    std::lock_guard<std::mutex> lock(state->mutex);
    state->cancelled = true;
    if (!state->shutdown_done && state->fd >= 0) {
        state->shutdown_done = true;
        adb_shutdown(state->fd.get(), SHUT_RDWR);
    }
}

// Caller holds state->mutex.
void finish_shell_locked(ShellState* state) {
    state->finished = true;
    if (!state->have_exit_code) {
        state->exit_code = -1;
    }
}

int shell_read_some(const std::shared_ptr<ShellState>& state, char* buffer,
                    size_t capacity, size_t* out_size, int* out_stream,
                    andro_adb_op* op, std::string* error) {
    std::lock_guard<std::mutex> io(state->io_mutex);
    for (;;) {
        {
            std::lock_guard<std::mutex> lock(state->mutex);
            if (state->cancelled) {
                *error = "shell cancelled";
                return ANDRO_ADB_CANCELLED;
            }
            if (!state->pending.empty()) {
                size_t count = std::min(capacity, state->pending.size());
                std::memcpy(buffer, state->pending.data(), count);
                state->pending.erase(0, count);
                *out_size = count;
                *out_stream = state->pending_stream;
                if (state->pending.empty()) {
                    state->pending_stream = ANDRO_ADB_STREAM_NONE;
                }
                return ANDRO_ADB_OK;
            }
            if (state->finished) {
                *out_size = 0;
                *out_stream = ANDRO_ADB_STREAM_NONE;
                return ANDRO_ADB_OK;
            }
        }

        if (op && op->is_cancelled()) {
            *error = "shell cancelled";
            return ANDRO_ADB_CANCELLED;
        }

        if (state->protocol) {
            bool packet_ok;
            {
                OpFdScope scope(op, state->fd.get());
                packet_ok = state->protocol->Read();
            }
            if (!packet_ok) {
                std::lock_guard<std::mutex> lock(state->mutex);
                if (state->cancelled || (op && op->is_cancelled())) {
                    *error = "shell cancelled";
                    return ANDRO_ADB_CANCELLED;
                }
                finish_shell_locked(state.get());
                *out_size = 0;
                *out_stream = ANDRO_ADB_STREAM_NONE;
                return ANDRO_ADB_OK;
            }

            int id = state->protocol->id();
            const char* data = state->protocol->data();
            size_t length = state->protocol->data_length();
            if (id == ShellProtocol::kIdStdout ||
                id == ShellProtocol::kIdStderr) {
                if (length == 0) {
                    continue;
                }
                std::lock_guard<std::mutex> lock(state->mutex);
                size_t count = std::min(capacity, length);
                std::memcpy(buffer, data, count);
                if (length > count) {
                    state->pending.assign(data + count, length - count);
                    state->pending_stream = id;
                }
                *out_size = count;
                *out_stream = id == ShellProtocol::kIdStdout
                                  ? ANDRO_ADB_STREAM_STDOUT
                                  : ANDRO_ADB_STREAM_STDERR;
                return ANDRO_ADB_OK;
            }
            if (id == ShellProtocol::kIdExit) {
                std::lock_guard<std::mutex> lock(state->mutex);
                if (length >= 1) {
                    state->exit_code = static_cast<unsigned char>(data[0]);
                    state->have_exit_code = true;
                }
                finish_shell_locked(state.get());
                *out_size = 0;
                *out_stream = ANDRO_ADB_STREAM_NONE;
                return ANDRO_ADB_OK;
            }
            // Window-size/stdin packets are not expected from the device.
            continue;
        }

        int count;
        {
            OpFdScope scope(op, state->fd.get());
            count = adb_read(state->fd.get(), buffer,
                             static_cast<int>(std::min<size_t>(capacity, 1 << 20)));
        }
        if (count > 0) {
            *out_size = static_cast<size_t>(count);
            *out_stream = ANDRO_ADB_STREAM_STDOUT;
            return ANDRO_ADB_OK;
        }
        std::lock_guard<std::mutex> lock(state->mutex);
        if (state->cancelled || (op && op->is_cancelled())) {
            *error = "shell cancelled";
            return ANDRO_ADB_CANCELLED;
        }
        finish_shell_locked(state.get());
        *out_size = 0;
        *out_stream = ANDRO_ADB_STREAM_NONE;
        return ANDRO_ADB_OK;
    }
}

int shell_wait_state(const std::shared_ptr<ShellState>& state,
                     int* out_exit_code, andro_adb_op* op,
                     std::string* error) {
    std::lock_guard<std::mutex> io(state->io_mutex);
    for (;;) {
        {
            std::lock_guard<std::mutex> lock(state->mutex);
            if (state->cancelled || (op && op->is_cancelled())) {
                *out_exit_code = -1;
                return ANDRO_ADB_OK;
            }
            if (state->finished) {
                *out_exit_code = state->exit_code;
                return ANDRO_ADB_OK;
            }
        }

        if (state->protocol) {
            bool packet_ok;
            {
                OpFdScope scope(op, state->fd.get());
                packet_ok = state->protocol->Read();
            }
            if (!packet_ok) {
                std::lock_guard<std::mutex> lock(state->mutex);
                if (state->cancelled || (op && op->is_cancelled())) {
                    *out_exit_code = -1;
                    return ANDRO_ADB_OK;
                }
                finish_shell_locked(state.get());
                *out_exit_code = state->exit_code;
                return ANDRO_ADB_OK;
            }
            if (state->protocol->id() == ShellProtocol::kIdExit) {
                std::lock_guard<std::mutex> lock(state->mutex);
                if (state->protocol->data_length() >= 1) {
                    state->exit_code = static_cast<unsigned char>(
                        state->protocol->data()[0]);
                    state->have_exit_code = true;
                }
                finish_shell_locked(state.get());
                *out_exit_code = state->exit_code;
                return ANDRO_ADB_OK;
            }
            continue;
        }

        char discard[4096];
        int count;
        {
            OpFdScope scope(op, state->fd.get());
            count = adb_read(state->fd.get(), discard, sizeof(discard));
        }
        if (count <= 0) {
            std::lock_guard<std::mutex> lock(state->mutex);
            if (state->cancelled || (op && op->is_cancelled())) {
                *out_exit_code = -1;
                return ANDRO_ADB_OK;
            }
            finish_shell_locked(state.get());
            *out_exit_code = state->exit_code;
            return ANDRO_ADB_OK;
        }
    }
}

// ----- File-sync pull (cancellable) -----

bool sync_send(borrowed_fd fd, uint32_t id, const std::string& path,
               andro_adb_op* op, std::string* error) {
    if (path.size() > 1024) {
        *error = "remote path too long for adb sync protocol";
        return false;
    }
    SyncRequest request;
    request.id = id;
    request.path_length = static_cast<uint32_t>(path.size());
    OpFdScope scope(op, fd.get());
    if (!WriteFdExactly(fd, &request, sizeof(request)) ||
        (!path.empty() && !WriteFdExactly(fd, path))) {
        *error = op && op->is_cancelled() ? "pull cancelled"
                                          : "write failure to adb sync service";
        return false;
    }
    return true;
}

bool sync_read_exact(borrowed_fd fd, void* buffer, size_t size,
                     andro_adb_op* op, std::string* error) {
    OpFdScope scope(op, fd.get());
    if (!ReadFdExactly(fd, buffer, size)) {
        *error = op && op->is_cancelled() ? "pull cancelled"
                                          : "read failure from adb sync service";
        return false;
    }
    return true;
}

bool sync_read_fail(borrowed_fd fd, const sync_status& status,
                    andro_adb_op* op, std::string* error) {
    if (status.msglen > 64 * 1024) {
        *error = "adb sync failure message too long";
        return false;
    }
    std::string message(status.msglen, '\0');
    if (status.msglen > 0 &&
        !sync_read_exact(fd, message.data(), message.size(), op, error)) {
        return false;
    }
    *error = message.empty() ? "adb sync request failed" : message;
    return false;
}

bool ensure_local_dir(const std::string& path, std::string* error) {
    if (path.empty()) {
        return true;
    }
    struct stat st;
    if (stat(path.c_str(), &st) == 0) {
        if (S_ISDIR(st.st_mode)) {
            return true;
        }
        *error = "local path is not a directory: " + path;
        return false;
    }
    size_t slash = path.find_last_of('/');
    if (slash != std::string::npos && slash > 0) {
        if (!ensure_local_dir(path.substr(0, slash), error)) {
            return false;
        }
    }
    if (adb_mkdir(path, 0777) != 0 && errno != EEXIST) {
        *error = "cannot create local directory " + path + ": " + strerror(errno);
        return false;
    }
    return true;
}

bool remote_is_dir(borrowed_fd fd, const std::string& remote,
                   bool* is_dir, bool* exists, andro_adb_op* op,
                   std::string* error) {
    if (!sync_send(fd, ID_LSTAT_V1, remote, op, error)) {
        return false;
    }
    sync_stat_v1 status{};
    if (!sync_read_exact(fd, &status, sizeof(status), op, error)) {
        return false;
    }
    *exists = status.mode != 0;
    *is_dir = S_ISDIR(status.mode);
    return true;
}

bool pull_file(borrowed_fd fd, const std::string& remote,
               const std::string& local, andro_adb_op* op,
               std::string* error) {
    if (!ensure_local_dir(local.substr(0, local.find_last_of('/') + 1), error)) {
        return false;
    }
    if (!sync_send(fd, ID_RECV_V1, remote, op, error)) {
        return false;
    }

    FILE* output = std::fopen(local.c_str(), "wb");
    if (!output) {
        *error = "cannot create local file " + local + ": " + strerror(errno);
        return false;
    }

    bool ok = true;
    for (;;) {
        if (op && op->is_cancelled()) {
            *error = "pull cancelled";
            ok = false;
            break;
        }
        sync_data header{};
        if (!sync_read_exact(fd, &header, sizeof(header), op, error)) {
            ok = false;
            break;
        }
        if (header.id == ID_DATA) {
            if (header.size > SYNC_DATA_MAX) {
                *error = "adb sync data chunk too large";
                ok = false;
                break;
            }
            std::vector<char> buffer(header.size);
            if (header.size > 0 &&
                !sync_read_exact(fd, buffer.data(), buffer.size(), op, error)) {
                ok = false;
                break;
            }
            if (header.size > 0 &&
                std::fwrite(buffer.data(), 1, buffer.size(), output) !=
                    buffer.size()) {
                *error = "write failure to local file " + local;
                ok = false;
                break;
            }
        } else if (header.id == ID_DONE) {
            break;
        } else if (header.id == ID_FAIL) {
            sync_status status{};
            status.id = header.id;
            status.msglen = header.size;
            ok = sync_read_fail(fd, status, op, error);
            break;
        } else {
            *error = "unexpected adb sync response";
            ok = false;
            break;
        }
    }
    std::fclose(output);
    if (!ok && op && op->is_cancelled()) {
        *error = "pull cancelled";
    }
    return ok;
}

bool pull_directory(borrowed_fd fd, const std::string& remote,
                    const std::string& local, int depth, andro_adb_op* op,
                    std::string* error) {
    if (depth > 64) {
        *error = "remote directory nesting too deep";
        return false;
    }
    if (!ensure_local_dir(local, error)) {
        return false;
    }
    if (!sync_send(fd, ID_LIST_V1, remote, op, error)) {
        return false;
    }

    for (;;) {
        if (op && op->is_cancelled()) {
            *error = "pull cancelled";
            return false;
        }
        sync_dent_v1 entry{};
        if (!sync_read_exact(fd, &entry, sizeof(entry), op, error)) {
            return false;
        }
        if (entry.id == ID_DONE) {
            return true;
        }
        if (entry.id == ID_FAIL) {
            sync_status status{};
            status.id = entry.id;
            status.msglen = entry.namelen;
            return sync_read_fail(fd, status, op, error);
        }
        if (entry.id != ID_DENT_V1) {
            *error = "unexpected adb sync list response";
            return false;
        }
        if (entry.namelen > 4096) {
            *error = "adb sync directory entry name too long";
            return false;
        }
        std::string name(entry.namelen, '\0');
        if (entry.namelen > 0 &&
            !sync_read_exact(fd, name.data(), name.size(), op, error)) {
            return false;
        }
        if (name == "." || name == ".." || name.find('/') != std::string::npos) {
            continue;
        }
        std::string child_remote = remote;
        if (!child_remote.empty() && child_remote.back() != '/') {
            child_remote.push_back('/');
        }
        child_remote += name;
        std::string child_local = local;
        if (!child_local.empty() && child_local.back() != '/') {
            child_local.push_back('/');
        }
        child_local += name;

        if (S_ISDIR(entry.mode)) {
            if (!pull_directory(fd, child_remote, child_local, depth + 1, op,
                                error)) {
                return false;
            }
        } else if (!pull_file(fd, child_remote, child_local, op, error)) {
            return false;
        }
    }
}

std::string path_basename(const std::string& path) {
    size_t end = path.find_last_not_of('/');
    if (end == std::string::npos) {
        return {};
    }
    size_t slash = path.find_last_of('/', end);
    return path.substr(slash == std::string::npos ? 0 : slash + 1,
                       end - (slash == std::string::npos ? 0 : slash + 1) + 1);
}

bool local_is_directory(const std::string& path) {
    struct stat st;
    return stat(path.c_str(), &st) == 0 && S_ISDIR(st.st_mode);
}

// ----- Emulator console -----

std::string trim_ascii(std::string value) {
    const char* whitespace = " \t\r\n";
    size_t first = value.find_first_not_of(whitespace);
    if (first == std::string::npos) {
        return {};
    }
    size_t last = value.find_last_not_of(whitespace);
    return value.substr(first, last - first + 1);
}

int emulator_console_port(andro_adb_server* server, const char* serial,
                          std::string* error) {
    if (serial && *serial) {
        int port = 0;
        if (std::sscanf(serial, "emulator-%d", &port) == 1 && port > 0) {
            return port;
        }
        *error = std::string("not an emulator serial: ") + serial;
        return -1;
    }

    std::string devices;
    std::string query_error;
    if (!host_query_locked(server, "devices", &devices, &query_error)) {
        *error = query_error.empty() ? "cannot list devices" : query_error;
        return -1;
    }
    int found = -1;
    size_t count = 0;
    size_t start = 0;
    while (start <= devices.size()) {
        size_t end = devices.find('\n', start);
        std::string line = devices.substr(
            start, end == std::string::npos ? std::string::npos : end - start);
        int port = 0;
        if (std::sscanf(line.c_str(), "emulator-%d", &port) == 1) {
            found = port;
            ++count;
        }
        if (end == std::string::npos) {
            break;
        }
        start = end + 1;
    }
    if (count == 0) {
        *error = "no emulator connected";
        return -1;
    }
    if (count > 1) {
        *error = "more than one emulator connected; specify a serial";
        return -1;
    }
    return found;
}

std::string emulator_auth_token() {
    std::ifstream file(adb_get_homedir_path() + "/.emulator_console_auth_token");
    if (!file) {
        return {};
    }
    std::string token;
    std::getline(file, token);
    return trim_ascii(token);
}

int run_emulator_console(andro_adb_server* server, const char* serial,
                         const std::string& command, andro_adb_op* op,
                         std::string* output, std::string* error) {
    int port = emulator_console_port(server, serial, error);
    if (port < 0) {
        return ANDRO_ADB_ERROR;
    }
    std::string reason;
    unique_fd fd(network_loopback_client(port, SOCK_STREAM, &reason));
    if (fd < 0) {
        *error = "cannot connect to emulator console on port " +
                 std::to_string(port) + ": " + reason;
        return ANDRO_ADB_ERROR;
    }

    std::string token = emulator_auth_token();
    std::string request;
    if (!token.empty()) {
        request += "auth " + token + "\n";
    }
    request += command + "\nquit\n";
    {
        OpFdScope scope(op, fd.get());
        if (!WriteFdExactly(fd, request)) {
            *error = op && op->is_cancelled()
                         ? "emulator command cancelled"
                         : "write failure to emulator console";
            return (op && op->is_cancelled()) ? ANDRO_ADB_CANCELLED
                                              : ANDRO_ADB_ERROR;
        }
    }

    output->clear();
    for (;;) {
        if (op && op->is_cancelled()) {
            *error = "emulator command cancelled";
            return ANDRO_ADB_CANCELLED;
        }
        char buffer[4096];
        int count;
        {
            OpFdScope scope(op, fd.get());
            count = unix_read(fd.get(), buffer, sizeof(buffer));
        }
        if (count > 0) {
            output->append(buffer, static_cast<size_t>(count));
            continue;
        }
        if (count < 0 && op && op->is_cancelled()) {
            *error = "emulator command cancelled";
            return ANDRO_ADB_CANCELLED;
        }
        // A killed emulator resets the connection; any output read above is
        // still valid and the command took effect.
        break;
    }
    return ANDRO_ADB_OK;
}

}  // namespace

extern "C" int andro_adb_server_start(int port, andro_adb_server** out_server) {
    if (!out_server) {
        return ANDRO_ADB_INVALID_ARGUMENT;
    }
    *out_server = nullptr;
    if (port < 1 || port > 65535) {
        set_last_error("invalid adb server port");
        return ANDRO_ADB_INVALID_ARGUMENT;
    }

    std::lock_guard<std::mutex> lifecycle(g_lifecycle_mutex);
    if (g_server) {
        set_last_error("adb server is already running in this process");
        return ANDRO_ADB_ALREADY_RUNNING;
    }

    auto* server = new andro_adb_server();
    server->port = port;
    server->socket_spec = "tcp:" + std::to_string(port);

    adb_set_embedded_mode(1);
    // adb_set_socket_spec requires a process-lifetime string.
    adb_set_socket_spec(server->socket_spec.c_str());

    server->server_thread = std::thread([server] {
        adb_server_main(0, server->socket_spec, nullptr, -1);
    });
    server->server_thread_id = server->server_thread.get_id();

    if (!wait_for_listener(port, 15000)) {
        adb_set_embedded_mode(0);
        // The server thread is blocked in its event loop but the listener never
        // came up; detach so we do not hang the caller.
        server->server_thread.detach();
        delete server;
        set_last_error("in-process adb server did not start");
        return ANDRO_ADB_ERROR;
    }

    server->running = true;
    g_server = server;
    *out_server = server;
    return ANDRO_ADB_OK;
}

extern "C" void andro_adb_server_stop(andro_adb_server* server) {
    if (!server) {
        return;
    }
    std::lock_guard<std::mutex> lifecycle(g_lifecycle_mutex);
    if (g_server != server) {
        return;
    }

    // Unblock every operation that is waiting on this server before asking it
    // to exit: cancellation tokens first, then streaming shell handles.
    std::vector<andro_adb_op*> ops;
    {
        std::lock_guard<std::mutex> lock(server->op_registry->mutex);
        server->op_registry->stopping = true;
        ops.assign(server->op_registry->active.begin(),
                   server->op_registry->active.end());
    }
    for (andro_adb_op* op : ops) {
        op->cancel();
    }

    std::vector<std::shared_ptr<ShellState>> handles;
    {
        std::lock_guard<std::mutex> lock(server->handles_mutex);
        for (const auto& weak : server->shell_handles) {
            if (auto state = weak.lock()) {
                handles.push_back(std::move(state));
            }
        }
        server->shell_handles.clear();
    }
    for (const auto& state : handles) {
        cancel_shell_state(state);
    }

    // host:kill is handled by the embedded server patch as a graceful loop
    // termination, not a process exit.
    std::string error;
    {
        std::lock_guard<std::mutex> lock(server->client_mutex);
        adb_kill_server();
    }
    if (server->server_thread.joinable()) {
        server->server_thread.join();
    }
    adb_set_embedded_mode(0);
    g_server = nullptr;
    delete server;
}

extern "C" int andro_adb_server_port(const andro_adb_server* server) {
    return server ? server->port : -1;
}

extern "C" andro_adb_op* andro_adb_op_create(void) {
    return new (std::nothrow) andro_adb_op();
}

extern "C" void andro_adb_op_cancel(andro_adb_op* op) {
    if (op) {
        op->cancel();
    }
}

extern "C" int andro_adb_op_cancelled(const andro_adb_op* op) {
    return op && op->is_cancelled() ? 1 : 0;
}

extern "C" void andro_adb_op_free(andro_adb_op* op) {
    delete op;
}

extern "C" int andro_adb_query(andro_adb_server* server, const char* service,
                               char** out, char** out_error) {
    if (out) *out = nullptr;
    if (out_error) *out_error = nullptr;
    if (!server || !service || !*service) {
        return fail("invalid server or service", out_error);
    }
    std::string error;
    std::string result;
    unique_fd fd;
    {
        // Only transport selection and connection use process-global state;
        // reading the response happens outside the lock.
        std::lock_guard<std::mutex> lock(server->client_mutex);
        fd = unique_fd(adb_connect(service, &error));
    }
    if (fd < 0) {
        return fail(error.empty() ? "adb service failed" : error, out_error);
    }
    if (!ReadProtocolString(fd.get(), &result, &error)) {
        return fail(error.empty() ? "adb service read failed" : error,
                    out_error);
    }
    ReadOrderlyShutdown(fd.get());
    if (out) {
        *out = dup_c_string(result);
        if (!*out) {
            return fail("out of memory", out_error);
        }
    }
    return ANDRO_ADB_OK;
}

extern "C" int andro_adb_devices(andro_adb_server* server, char** out,
                                 char** out_error) {
    return andro_adb_query(server, "host:devices-l", out, out_error);
}

extern "C" int andro_adb_shell(andro_adb_server* server, const char* serial,
                               const char* command, char** out,
                               char** out_error) {
    if (out) *out = nullptr;
    if (out_error) *out_error = nullptr;
    if (!server || !serial || !command) {
        return fail("invalid server, serial or command", out_error);
    }

    std::shared_ptr<ShellState> state;
    std::string error;
    int rc = shell_open_impl(server, serial, command, nullptr, &state, &error);
    if (rc != ANDRO_ADB_OK) {
        return fail_with(rc, error, out_error);
    }

    std::string result;
    char buffer[4096];
    for (;;) {
        size_t count = 0;
        int stream = ANDRO_ADB_STREAM_NONE;
        rc = shell_read_some(state, buffer, sizeof(buffer), &count, &stream,
                             nullptr, &error);
        if (rc != ANDRO_ADB_OK) {
            cancel_shell_state(state);
            return fail_with(rc, error, out_error);
        }
        if (count == 0) {
            break;
        }
        result.append(buffer, count);
    }

    int exit_code = -1;
    shell_wait_state(state, &exit_code, nullptr, &error);
    if (out) {
        *out = dup_c_string(result);
        if (!*out) {
            return fail("out of memory", out_error);
        }
    }
    return ANDRO_ADB_OK;
}

extern "C" int andro_adb_shell_open_op(andro_adb_server* server,
                                       const char* serial, const char* command,
                                       andro_adb_op* op,
                                       andro_adb_shell_handle** out_handle,
                                       char** out_error) {
    if (out_handle) *out_handle = nullptr;
    if (out_error) *out_error = nullptr;
    if (!server || !serial || !command || !out_handle) {
        return fail("invalid server, serial, command or output", out_error);
    }

    OpUse use(server, op);
    if (!use.accepted) {
        return fail_with(ANDRO_ADB_NOT_RUNNING,
                         "adb server is stopping", out_error);
    }

    std::shared_ptr<ShellState> state;
    std::string error;
    int rc = shell_open_impl(server, serial, command, op, &state, &error);
    if (rc != ANDRO_ADB_OK) {
        return fail_with(rc, error, out_error);
    }

    auto* handle = new (std::nothrow) andro_adb_shell_handle();
    if (!handle) {
        cancel_shell_state(state);
        return fail_with(ANDRO_ADB_ERROR, "out of memory", out_error);
    }
    handle->state = std::move(state);
    *out_handle = handle;
    return ANDRO_ADB_OK;
}

extern "C" int andro_adb_shell_open(andro_adb_server* server,
                                    const char* serial, const char* command,
                                    andro_adb_shell_handle** out_handle,
                                    char** out_error) {
    return andro_adb_shell_open_op(server, serial, command, nullptr, out_handle,
                                   out_error);
}

extern "C" int andro_adb_shell_read(andro_adb_shell_handle* handle, char* buffer,
                                    size_t capacity, size_t* out_size,
                                    int* out_stream, char** out_error) {
    if (out_size) *out_size = 0;
    if (out_stream) *out_stream = ANDRO_ADB_STREAM_NONE;
    if (out_error) *out_error = nullptr;
    if (!handle || !buffer || capacity == 0) {
        return fail("invalid shell handle, buffer or capacity", out_error);
    }

    std::string error;
    int rc = shell_read_some(handle->state, buffer, capacity, out_size,
                             out_stream, nullptr, &error);
    return rc == ANDRO_ADB_OK ? rc : fail_with(rc, error, out_error);
}

extern "C" int andro_adb_shell_wait(andro_adb_shell_handle* handle,
                                    int* out_exit_code, char** out_error) {
    if (out_exit_code) *out_exit_code = -1;
    if (out_error) *out_error = nullptr;
    if (!handle) {
        return fail("invalid shell handle", out_error);
    }

    std::string error;
    int exit_code = -1;
    int rc = shell_wait_state(handle->state, &exit_code, nullptr, &error);
    if (rc != ANDRO_ADB_OK) {
        return fail_with(rc, error, out_error);
    }
    if (out_exit_code) {
        *out_exit_code = exit_code;
    }
    return ANDRO_ADB_OK;
}

extern "C" void andro_adb_shell_cancel(andro_adb_shell_handle* handle) {
    if (handle) {
        cancel_shell_state(handle->state);
    }
}

extern "C" void andro_adb_shell_close(andro_adb_shell_handle* handle) {
    if (!handle) {
        return;
    }
    cancel_shell_state(handle->state);
    delete handle;
}

extern "C" int andro_adb_shell_bytes(andro_adb_server* server,
                                     const char* serial, const char* command,
                                     andro_adb_op* op, char** out_stdout,
                                     size_t* out_stdout_len, char** out_stderr,
                                     size_t* out_stderr_len,
                                     int* out_exit_code, char** out_error) {
    if (out_stdout) *out_stdout = nullptr;
    if (out_stdout_len) *out_stdout_len = 0;
    if (out_stderr) *out_stderr = nullptr;
    if (out_stderr_len) *out_stderr_len = 0;
    if (out_exit_code) *out_exit_code = -1;
    if (out_error) *out_error = nullptr;
    if (!server || !serial || !command) {
        return fail("invalid server, serial or command", out_error);
    }

    OpUse use(server, op);
    if (!use.accepted) {
        return fail_with(ANDRO_ADB_NOT_RUNNING, "adb server is stopping",
                         out_error);
    }

    std::shared_ptr<ShellState> state;
    std::string error;
    int rc = shell_open_impl(server, serial, command, op, &state, &error);
    if (rc != ANDRO_ADB_OK) {
        return fail_with(rc, error, out_error);
    }

    std::string stdout_data;
    std::string stderr_data;
    char buffer[16384];
    for (;;) {
        if (op && op->is_cancelled()) {
            cancel_shell_state(state);
            return fail_with(ANDRO_ADB_CANCELLED, "shell cancelled", out_error);
        }
        size_t count = 0;
        int stream = ANDRO_ADB_STREAM_NONE;
        rc = shell_read_some(state, buffer, sizeof(buffer), &count, &stream, op,
                             &error);
        if (rc != ANDRO_ADB_OK) {
            cancel_shell_state(state);
            return fail_with(rc, error, out_error);
        }
        if (count == 0) {
            break;
        }
        (stream == ANDRO_ADB_STREAM_STDERR ? stderr_data : stdout_data)
            .append(buffer, count);
    }

    int exit_code = -1;
    rc = shell_wait_state(state, &exit_code, op, &error);
    if (rc != ANDRO_ADB_OK) {
        return fail_with(rc, error, out_error);
    }

    char* stdout_copy =
        out_stdout ? dup_bytes(stdout_data, out_stdout_len) : nullptr;
    if (out_stdout && !stdout_copy) {
        return fail("out of memory", out_error);
    }
    char* stderr_copy =
        out_stderr ? dup_bytes(stderr_data, out_stderr_len) : nullptr;
    if (out_stderr && !stderr_copy) {
        std::free(stdout_copy);
        return fail("out of memory", out_error);
    }
    if (out_stdout) {
        *out_stdout = stdout_copy;
    }
    if (out_stderr) {
        *out_stderr = stderr_copy;
    }
    if (out_exit_code) {
        *out_exit_code = exit_code;
    }
    return ANDRO_ADB_OK;
}

extern "C" int andro_adb_device_service(andro_adb_server* server,
                                        const char* serial,
                                        const char* service, andro_adb_op* op,
                                        char** out, size_t* out_len,
                                        char** out_error) {
    if (out) *out = nullptr;
    if (out_len) *out_len = 0;
    if (out_error) *out_error = nullptr;
    if (!server || !serial || !service || !*service) {
        return fail("invalid server, serial or service", out_error);
    }

    if (std::strncmp(service, "emu:", 4) == 0) {
        std::string command(service + 4);
        std::replace(command.begin(), command.end(), ':', ' ');
        return andro_adb_emu_command(server, serial, command.c_str(), op, out,
                                     out_len, out_error);
    }

    OpUse use(server, op);
    if (!use.accepted) {
        return fail_with(ANDRO_ADB_NOT_RUNNING, "adb server is stopping",
                         out_error);
    }

    std::string error;
    unique_fd fd =
        connect_serial_service(server, serial, service, op, &error);
    if (fd < 0) {
        return fail_with(op && op->is_cancelled() ? ANDRO_ADB_CANCELLED
                                                  : ANDRO_ADB_ERROR,
                         error, out_error);
    }

    std::string result;
    char buffer[65536];
    for (;;) {
        if (op && op->is_cancelled()) {
            return fail_with(ANDRO_ADB_CANCELLED,
                             "device service cancelled", out_error);
        }
        int count;
        {
            OpFdScope scope(op, fd.get());
            count = adb_read(fd.get(), buffer, sizeof(buffer));
        }
        if (count > 0) {
            result.append(buffer, static_cast<size_t>(count));
            continue;
        }
        if (count == 0) {
            break;
        }
        if (op && op->is_cancelled()) {
            return fail_with(ANDRO_ADB_CANCELLED,
                             "device service cancelled", out_error);
        }
        set_last_error("device service read failed");
        if (out_error) {
            *out_error = dup_c_string("device service read failed");
        }
        return ANDRO_ADB_ERROR;
    }

    if (out) {
        *out = dup_bytes(result, out_len);
        if (!*out) {
            return fail("out of memory", out_error);
        }
    }
    return ANDRO_ADB_OK;
}

extern "C" int andro_adb_exec_out(andro_adb_server* server, const char* serial,
                                  const char* command, andro_adb_op* op,
                                  char** out, size_t* out_len,
                                  char** out_error) {
    if (!command) {
        if (out) *out = nullptr;
        if (out_len) *out_len = 0;
        if (out_error) *out_error = nullptr;
        return fail("invalid command", out_error);
    }
    return andro_adb_device_service(server, serial,
                                    (std::string("exec:") + command).c_str(),
                                    op, out, out_len, out_error);
}

extern "C" int andro_adb_emu_command(andro_adb_server* server,
                                     const char* serial, const char* command,
                                     andro_adb_op* op, char** out,
                                     size_t* out_len, char** out_error) {
    if (out) *out = nullptr;
    if (out_len) *out_len = 0;
    if (out_error) *out_error = nullptr;
    if (!server || !command) {
        return fail("invalid server or emulator command", out_error);
    }

    OpUse use(server, op);
    if (!use.accepted) {
        return fail_with(ANDRO_ADB_NOT_RUNNING, "adb server is stopping",
                         out_error);
    }

    std::string output;
    std::string error;
    int rc = run_emulator_console(server, serial, command, op, &output, &error);
    if (rc != ANDRO_ADB_OK) {
        return fail_with(rc, error, out_error);
    }
    if (out) {
        *out = dup_bytes(output, out_len);
        if (!*out) {
            return fail("out of memory", out_error);
        }
    }
    return ANDRO_ADB_OK;
}

extern "C" int andro_adb_emu_kill(andro_adb_server* server, const char* serial,
                                  char** out_error) {
    return andro_adb_emu_command(server, serial, "kill", nullptr, nullptr,
                                 nullptr, out_error);
}

extern "C" int andro_adb_tcpip(andro_adb_server* server, const char* serial,
                               int port_value, char** out, char** out_error) {
    if (out) *out = nullptr;
    if (out_error) *out_error = nullptr;
    if (!server || !serial || port_value < 1 || port_value > 65535) {
        return fail("invalid server, serial or tcpip port", out_error);
    }

    std::string service = "tcpip:" + std::to_string(port_value);
    char* response = nullptr;
    int rc = andro_adb_device_service(server, serial, service.c_str(), nullptr,
                                      &response, nullptr, out_error);
    if (rc != ANDRO_ADB_OK) {
        return rc;
    }
    if (out) {
        *out = response;
    } else {
        andro_adb_string_free(response);
    }
    return ANDRO_ADB_OK;
}

extern "C" int andro_adb_pull_op(andro_adb_server* server, const char* serial,
                                 const char* remote_path,
                                 const char* local_path, andro_adb_op* op,
                                 char** out_error) {
    if (out_error) *out_error = nullptr;
    if (!server || !serial || !remote_path || !*remote_path || !local_path ||
        !*local_path) {
        return fail("invalid server, serial, remote or local path", out_error);
    }

    OpUse use(server, op);
    if (!use.accepted) {
        return fail_with(ANDRO_ADB_NOT_RUNNING, "adb server is stopping",
                         out_error);
    }

    std::string error;
    unique_fd fd =
        connect_serial_service(server, serial, "sync:", op, &error);
    if (fd < 0) {
        return fail_with(op && op->is_cancelled() ? ANDRO_ADB_CANCELLED
                                                  : ANDRO_ADB_ERROR,
                         error, out_error);
    }

    bool is_dir = false;
    bool exists = false;
    if (!remote_is_dir(fd.get(), remote_path, &is_dir, &exists, op, &error)) {
        return fail_with(op && op->is_cancelled() ? ANDRO_ADB_CANCELLED
                                                  : ANDRO_ADB_ERROR,
                         error, out_error);
    }
    if (!exists) {
        return fail("remote path does not exist: " +
                        std::string(remote_path),
                    out_error);
    }

    std::string destination = local_path;
    if (local_is_directory(local_path)) {
        if (!destination.empty() && destination.back() != '/') {
            destination.push_back('/');
        }
        destination += path_basename(remote_path);
    }

    bool ok = is_dir
                  ? pull_directory(fd.get(), remote_path, destination, 0, op,
                                   &error)
                  : pull_file(fd.get(), remote_path, destination, op, &error);
    if (!ok) {
        return fail_with(op && op->is_cancelled() ? ANDRO_ADB_CANCELLED
                                                  : ANDRO_ADB_ERROR,
                         error, out_error);
    }
    return ANDRO_ADB_OK;
}

extern "C" int andro_adb_install_multiple(andro_adb_server* server,
                                          const char* serial,
                                          const char* const* apk_paths,
                                          size_t count, andro_adb_op* op,
                                          char** out_error) {
    if (out_error) *out_error = nullptr;
    if (!server || !serial || !apk_paths || count == 0) {
        return fail("invalid server, serial or APK list", out_error);
    }

    OpUse use(server, op);
    if (!use.accepted) {
        return fail_with(ANDRO_ADB_NOT_RUNNING, "adb server is stopping",
                         out_error);
    }

    std::vector<std::string> remotes;
    remotes.reserve(count);
    for (size_t i = 0; i < count; ++i) {
        if (op && op->is_cancelled()) {
            return fail_with(ANDRO_ADB_CANCELLED, "install cancelled",
                             out_error);
        }
        if (!apk_paths[i] || !*apk_paths[i]) {
            return fail("invalid APK path", out_error);
        }
        std::string remote =
            "/data/local/tmp/androlaunch-install-" +
            path_basename(apk_paths[i]);
        char* push_error = nullptr;
        int rc = andro_adb_push(server, serial, apk_paths[i], remote.c_str(),
                                &push_error);
        if (rc != ANDRO_ADB_OK) {
            std::string message =
                push_error ? push_error : "adb push failed";
            andro_adb_string_free(push_error);
            return fail(message, out_error);
        }
        remotes.push_back(std::move(remote));
    }

    std::string command = "pm install-multiple -r -t";
    for (const auto& remote : remotes) {
        command += " " + remote;
    }

    char* output = nullptr;
    char* shell_error = nullptr;
    int rc = andro_adb_shell_bytes(server, serial, command.c_str(), op, &output,
                                   nullptr, nullptr, nullptr, nullptr,
                                   &shell_error);
    bool success = rc == ANDRO_ADB_OK && output &&
                   std::strstr(output, "Success") != nullptr;
    std::string message;
    if (!success) {
        if (rc == ANDRO_ADB_CANCELLED) {
            message = "install cancelled";
        } else {
            message = shell_error
                          ? shell_error
                          : (output ? output : "adb install-multiple failed");
        }
    }
    andro_adb_string_free(output);
    andro_adb_string_free(shell_error);

    if (!(op && op->is_cancelled())) {
        std::string cleanup = "rm -f";
        for (const auto& remote : remotes) {
            cleanup += " " + remote;
        }
        char* ignored = nullptr;
        andro_adb_shell(server, serial, cleanup.c_str(), &ignored, nullptr);
        andro_adb_string_free(ignored);
    }

    if (!success) {
        return fail_with(rc == ANDRO_ADB_CANCELLED ? ANDRO_ADB_CANCELLED
                                                   : ANDRO_ADB_ERROR,
                         message, out_error);
    }
    return ANDRO_ADB_OK;
}

namespace {

// Mirrors the adb CLI forward/reverse implementation: connect, read the second
// OKAY status, consume the optional resolved-port protocol string, then wait for
// an orderly shutdown.
int run_forward_like(andro_adb_server* server, const char* serial,
                     const std::string& service, bool expect_resolved_port,
                     char** out_resolved, char** out_error) {
    std::lock_guard<std::mutex> lock(server->client_mutex);
    adb_set_transport(kTransportAny, serial, 0);
    std::string error;
    unique_fd fd(adb_connect(nullptr, service, &error, true));
    if (fd < 0) {
        return fail(error.empty() ? "forward connection failed" : error,
                    out_error);
    }
    std::string status_error;
    if (!adb_status(fd.get(), &status_error)) {
        return fail(status_error.empty() ? "forward status failed" : status_error,
                    out_error);
    }
    if (expect_resolved_port) {
        std::string resolved;
        std::string read_error;
        if (ReadProtocolString(fd.get(), &resolved, &read_error) &&
            !resolved.empty() && out_resolved) {
            *out_resolved = dup_c_string(resolved);
        }
    }
    ReadOrderlyShutdown(fd.get());
    return ANDRO_ADB_OK;
}

}  // namespace

extern "C" int andro_adb_forward(andro_adb_server* server, const char* serial,
                                 const char* local, const char* remote,
                                 char** out_resolved, char** out_error) {
    if (out_resolved) *out_resolved = nullptr;
    if (out_error) *out_error = nullptr;
    if (!server || !serial || !local || !remote) {
        return fail("invalid arguments", out_error);
    }
    bool port_zero = std::strncmp(local, "tcp:0", 5) == 0;
    return run_forward_like(server, serial,
                            std::string("host:forward:") + local + ";" + remote,
                            port_zero, out_resolved, out_error);
}

extern "C" int andro_adb_forward_remove(andro_adb_server* server,
                                        const char* serial, const char* local,
                                        char** out_error) {
    if (out_error) *out_error = nullptr;
    if (!server || !serial || !local) {
        return fail("invalid arguments", out_error);
    }
    return run_forward_like(server, serial,
                            std::string("host:killforward:") + local, false,
                            nullptr, out_error);
}

extern "C" int andro_adb_reverse(andro_adb_server* server, const char* serial,
                                 const char* remote, const char* local,
                                 char** out_resolved, char** out_error) {
    if (out_resolved) *out_resolved = nullptr;
    if (out_error) *out_error = nullptr;
    if (!server || !serial || !remote || !local) {
        return fail("invalid arguments", out_error);
    }
    bool port_zero = std::strncmp(local, "tcp:0", 5) == 0;
    return run_forward_like(server, serial,
                            std::string("reverse:forward:") + remote + ";" +
                                local,
                            port_zero, out_resolved, out_error);
}

extern "C" int andro_adb_reverse_remove(andro_adb_server* server,
                                        const char* serial, const char* remote,
                                        char** out_error) {
    if (out_error) *out_error = nullptr;
    if (!server || !serial || !remote) {
        return fail("invalid arguments", out_error);
    }
    return run_forward_like(server, serial,
                            std::string("reverse:killforward:") + remote, false,
                            nullptr, out_error);
}

extern "C" int andro_adb_pull(andro_adb_server* server, const char* serial,
                              const char* remote_path, const char* local_path,
                              char** out_error) {
    if (out_error) *out_error = nullptr;
    if (!server || !serial || !remote_path || !local_path) {
        return fail("invalid arguments", out_error);
    }
    std::lock_guard<std::mutex> lock(server->client_mutex);
    adb_set_transport(kTransportAny, serial, 0);
    bool ok = do_sync_pull({remote_path}, local_path, false,
                           CompressionType::None, nullptr, true);
    if (!ok) {
        return fail("adb pull failed", out_error);
    }
    return ANDRO_ADB_OK;
}

extern "C" int andro_adb_install(andro_adb_server* server, const char* serial,
                                 const char* apk_path, char** out_error) {
    if (out_error) *out_error = nullptr;
    if (!server || !serial || !apk_path) {
        return fail("invalid arguments", out_error);
    }

    const char* base = std::strrchr(apk_path, '/');
    base = base ? base + 1 : apk_path;
    std::string remote = std::string("/data/local/tmp/androlaunch-install-") + base;

    if (andro_adb_push(server, serial, apk_path, remote.c_str(), out_error) !=
        ANDRO_ADB_OK) {
        return fail(*out_error ? *out_error : "adb push failed", out_error);
    }

    std::string command = "pm install -r -t " + remote;
    char* output = nullptr;
    char* shell_error = nullptr;
    int rc = andro_adb_shell(server, serial, command.c_str(), &output,
                             &shell_error);
    bool success = rc == ANDRO_ADB_OK && output &&
                   std::strstr(output, "Success") != nullptr;
    std::string message;
    if (!success) {
        message = shell_error ? shell_error
                              : (output ? output : "adb install failed");
    }
    andro_adb_string_free(output);
    andro_adb_string_free(shell_error);

    char* ignored = nullptr;
    std::string cleanup = "rm -f " + remote;
    andro_adb_shell(server, serial, cleanup.c_str(), &ignored, nullptr);
    andro_adb_string_free(ignored);

    if (!success) {
        return fail(message, out_error);
    }
    return ANDRO_ADB_OK;
}

extern "C" int andro_adb_host_command(andro_adb_server* server,
                                      const char* service, char** out,
                                      char** out_error) {
    if (out) *out = nullptr;
    if (out_error) *out_error = nullptr;
    if (!server || !service) {
        return fail("invalid arguments", out_error);
    }
    std::lock_guard<std::mutex> lock(server->client_mutex);
    std::string host_service = std::string("host:") + service;
    std::string result;
    std::string error;
    if (!adb_query(host_service, &result, &error)) {
        return fail(error.empty() ? "adb host command failed" : error,
                    out_error);
    }
    if (out) {
        *out = dup_c_string(result);
    }
    return ANDRO_ADB_OK;
}

extern "C" int andro_adb_push(andro_adb_server* server, const char* serial,
                              const char* local_path, const char* remote_path,
                              char** out_error) {
    if (out_error) *out_error = nullptr;
    if (!server || !serial || !local_path || !remote_path) {
        return fail("invalid arguments", out_error);
    }
    std::lock_guard<std::mutex> lock(server->client_mutex);
    adb_set_transport(kTransportAny, serial, 0);
    std::vector<const char*> sources = {local_path};
    bool ok = do_sync_push(sources, remote_path, false, CompressionType::None,
                           false, true);
    if (!ok) {
        return fail("adb push failed", out_error);
    }
    return ANDRO_ADB_OK;
}

extern "C" void andro_adb_string_free(char* string) {
    std::free(string);
}

extern "C" const char* andro_adb_version(void) {
    static std::string version;
    static std::once_flag once;
    std::call_once(once, [] {
        version = "andro-adb/1 " + adb_version();
    });
    return version.c_str();
}

extern "C" const char* andro_adb_last_error(void) {
    return t_last_error.c_str();
}
