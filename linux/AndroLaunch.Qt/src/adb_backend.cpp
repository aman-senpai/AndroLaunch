#include "adb_backend.h"

#include <stdlib.h>

#include <QtCore/QByteArray>

extern "C" {
#include "andro_adb.h"
}

namespace andro_launch_qt {
namespace {

struct BackendState {
    andro_adb_server *server = nullptr;
};

int StartServer(void *userdata) {
    auto *state = static_cast<BackendState *>(userdata);
    if (state->server != nullptr) {
        return ANDRO_ADB_OK;
    }
    for (int port = 5041; port < 5041 + 32; ++port) {
        if (andro_adb_server_start(port, &state->server) == ANDRO_ADB_OK
            && state->server != nullptr) {
            return ANDRO_ADB_OK;
        }
        state->server = nullptr;
    }
    return ANDRO_ADB_ERROR;
}

int KillServer(void *userdata) {
    auto *state = static_cast<BackendState *>(userdata);
    andro_adb_server_stop(state->server);
    state->server = nullptr;
    return ANDRO_ADB_OK;
}

int Forward(void *userdata, const char *serial, uint16_t local_port,
            const char *device_socket_name) {
    if (serial == nullptr || device_socket_name == nullptr) {
        return ANDRO_ADB_INVALID_ARGUMENT;
    }
    auto *state = static_cast<BackendState *>(userdata);
    char local[32];
    char remote[128];
    snprintf(local, sizeof(local), "tcp:%u", static_cast<unsigned>(local_port));
    snprintf(remote, sizeof(remote), "localabstract:%s", device_socket_name);
    char *resolved = nullptr;
    char *error = nullptr;
    const int rc = andro_adb_forward(state->server, serial, local, remote,
                                     &resolved, &error);
    andro_adb_string_free(resolved);
    andro_adb_string_free(error);
    return rc;
}

int ForwardRemove(void *userdata, const char *serial, uint16_t local_port) {
    if (serial == nullptr) {
        return ANDRO_ADB_INVALID_ARGUMENT;
    }
    auto *state = static_cast<BackendState *>(userdata);
    char local[32];
    snprintf(local, sizeof(local), "tcp:%u", static_cast<unsigned>(local_port));
    char *error = nullptr;
    const int rc = andro_adb_forward_remove(state->server, serial, local, &error);
    andro_adb_string_free(error);
    return rc;
}

int Reverse(void *userdata, const char *serial, uint16_t local_port,
            const char *device_socket_name) {
    if (serial == nullptr || device_socket_name == nullptr) {
        return ANDRO_ADB_INVALID_ARGUMENT;
    }
    auto *state = static_cast<BackendState *>(userdata);
    char local[32];
    char remote[128];
    snprintf(local, sizeof(local), "tcp:%u", static_cast<unsigned>(local_port));
    snprintf(remote, sizeof(remote), "localabstract:%s", device_socket_name);
    char *resolved = nullptr;
    char *error = nullptr;
    const int rc = andro_adb_reverse(state->server, serial, remote, local,
                                     &resolved, &error);
    andro_adb_string_free(resolved);
    andro_adb_string_free(error);
    return rc;
}

int ReverseRemove(void *userdata, const char *serial, uint16_t local_port,
                  const char *device_socket_name) {
    if (serial == nullptr || device_socket_name == nullptr) {
        return ANDRO_ADB_INVALID_ARGUMENT;
    }
    auto *state = static_cast<BackendState *>(userdata);
    char local[32];
    char remote[128];
    snprintf(local, sizeof(local), "tcp:%u", static_cast<unsigned>(local_port));
    snprintf(remote, sizeof(remote), "localabstract:%s", device_socket_name);
    char *error = nullptr;
    const int rc = andro_adb_reverse_remove(state->server, serial, remote,
                                            local, &error);
    andro_adb_string_free(error);
    return rc;
}

int Push(void *userdata, const char *serial, const char *local_path,
         const char *remote_path) {
    if (serial == nullptr || local_path == nullptr || remote_path == nullptr) {
        return ANDRO_ADB_INVALID_ARGUMENT;
    }
    auto *state = static_cast<BackendState *>(userdata);
    char *error = nullptr;
    const int rc = andro_adb_push(state->server, serial, local_path, remote_path,
                                  &error);
    andro_adb_string_free(error);
    return rc;
}

int InstallApk(void *userdata, const char *serial, const char *local_path) {
    if (serial == nullptr || local_path == nullptr) {
        return ANDRO_ADB_INVALID_ARGUMENT;
    }
    auto *state = static_cast<BackendState *>(userdata);
    char *error = nullptr;
    const int rc = andro_adb_install(state->server, serial, local_path, &error);
    andro_adb_string_free(error);
    return rc;
}

// Generic adb command with captured output. argv is the vector WITHOUT the
// adb executable (e.g. {"devices", "-l"}), NULL-terminated. The engine parses
// CLI output, so stdout/stderr must be exact CLI text. Output strings are
// heap-allocated and released by the engine through free_string.
int Execute(void *userdata, const char *const argv[], char **out_stdout,
            char **out_stderr, int *out_exit_code) {
    if (argv == nullptr || argv[0] == nullptr) {
        return ANDRO_ADB_INVALID_ARGUMENT;
    }
    auto *state = static_cast<BackendState *>(userdata);
    if (state->server == nullptr) {
        return ANDRO_ADB_NOT_RUNNING;
    }

    // Join argv into one adb shell-shaped command for the typed wrappers
    // where possible; `devices -l` goes through andro_adb_devices().
    QString joined;
    for (int i = 0; argv[i] != nullptr; ++i) {
        if (i > 0) joined += ' ';
        joined += QString::fromUtf8(argv[i]);
    }
    const QString first = argv[0];
    const QByteArray command = joined.toUtf8();

    char *output = nullptr;
    char *error = nullptr;
    int rc;
    if (first == QStringLiteral("devices")) {
        rc = andro_adb_devices(state->server, &output, &error);
    } else if (first == QStringLiteral("version")) {
        // `adb version` has no dedicated wrapper; use the raw host service.
        rc = andro_adb_query(state->server, "host:version", &output, &error);
    } else if (first == QStringLiteral("kill-server")) {
        rc = andro_adb_query(state->server, "host:kill", &output, &error);
    } else {
        // Everything else (shell, push helpers, forward/reverse spellings)
        // is unreachable when the typed callbacks above are filled; the
        // engine also passes {"-s", serial, "shell", ...} shapes through
        // here, which the generic shell wrapper covers.
        const char *serial = nullptr;
        QString shellCommand;
        for (int i = 0; argv[i] != nullptr; ++i) {
            const QString arg = argv[i];
            if (arg == QStringLiteral("-s") && argv[i + 1] != nullptr) {
                serial = argv[i + 1];
                ++i;
                continue;
            }
            if (arg == QStringLiteral("shell")) {
                for (int j = i + 1; argv[j] != nullptr; ++j) {
                    if (!shellCommand.isEmpty()) shellCommand += ' ';
                    shellCommand += QString::fromUtf8(argv[j]);
                }
                break;
            }
        }
        if (serial != nullptr && !shellCommand.isEmpty()) {
            rc = andro_adb_shell(state->server, serial,
                                 shellCommand.toUtf8().constData(),
                                 &output, &error);
        } else {
            rc = ANDRO_ADB_INVALID_ARGUMENT;
        }
    }

    if (out_stdout != nullptr) *out_stdout = output;
    else andro_adb_string_free(output);
    if (out_stderr != nullptr) *out_stderr = error;
    else andro_adb_string_free(error);
    if (out_exit_code != nullptr) *out_exit_code = rc == ANDRO_ADB_OK ? 0 : 1;
    return rc;
}

void FreeString(void * /*userdata*/, char *string) {
    andro_adb_string_free(string);
}

} // namespace

bool AdbBackend::Install(andro_mirror_adb_backend *backend,
                         const QString &serial, QString &error) {
    (void)serial; // serial is per-session; the server is per-process.
    if (backend == nullptr) {
        error = QStringLiteral("AdbBackend: backend out-pointer is null.");
        return false;
    }
    auto *state = new BackendState();
    backend->userdata = state;
    backend->start_server = &StartServer;
    backend->kill_server = &KillServer;
    backend->forward = &Forward;
    backend->forward_remove = &ForwardRemove;
    backend->reverse = &Reverse;
    backend->reverse_remove = &ReverseRemove;
    backend->push = &Push;
    backend->install = &InstallApk;
    backend->execute = &Execute;
    backend->free_string = &FreeString;

    if (StartServer(state) != ANDRO_ADB_OK) {
        error = QStringLiteral(
            "Could not start the in-process adb server (no adb executable is used).");
        delete state;
        backend->userdata = nullptr;
        return false;
    }
    return true;
}

void AdbBackend::Uninstall(andro_mirror_adb_backend *backend) {
    if (backend == nullptr) {
        return;
    }
    auto *state = static_cast<BackendState *>(backend->userdata);
    if (state != nullptr) {
        KillServer(state);
        delete state;
    }
    backend->userdata = nullptr;
}

} // namespace andro_launch_qt
