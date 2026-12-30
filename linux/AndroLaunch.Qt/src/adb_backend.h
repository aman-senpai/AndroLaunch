#pragma once

// AdbBackend — wires the engine's adb vtable (andro_mirror_adb_backend) to
// the in-process native/adb library (native/adb/include/andro_adb.h).
// The engine never spawns `adb`; every callback here runs against the
// embedded server started on a worker thread inside this process.
//
// Contract notes:
//   * callbacks may run on engine threads; the backend object is touched
//     only through Install/Uninstall from the Qt main thread and is never
//     freed while a session is alive;
//   * `execute()` argv is the adb argument vector WITHOUT the executable,
//     NULL-terminated (e.g. {"devices", "-l"}), matching the header docs;
//   * output strings from execute() must be released with free_string
//     (andro_adb_string_free here — never raw free(3)).

#include <QtCore/QString>

extern "C" {
#include "andro_mirror.h"
}

namespace andro_launch_qt {

class AdbBackend {
public:
    // Starts the embedded adb server on the first free port >= 5041 and
    // fills `backend`. Returns false with `error` when the server cannot
    // start. Safe to call once per process.
    static bool Install(andro_mirror_adb_backend *backend,
                        const QString &serial, QString &error);

    // Stops the server. Called when the session ends.
    static void Uninstall(andro_mirror_adb_backend *backend);
};

} // namespace andro_launch_qt
