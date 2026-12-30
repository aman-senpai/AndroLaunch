// Development smoke harness for the in-process adb library.
//
//   andro_adb_smoke [port] [serial]
//
// Starts the embedded server, lists devices, optionally runs a shell command,
// then stops the server. Build with the `andro_adb` target; not shipped.
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <thread>

#include "andro_adb.h"

int main(int argc, char** argv) {
    int port = argc > 1 ? std::atoi(argv[1]) : 5041;
    const char* serial = argc > 2 ? argv[2] : nullptr;

    andro_adb_server* server = nullptr;
    int rc = andro_adb_server_start(port, &server);
    if (rc != ANDRO_ADB_OK) {
        std::fprintf(stderr, "start failed: %s\n", andro_adb_last_error());
        return 1;
    }
    std::printf("version: %s\nport: %d\n", andro_adb_version(),
                andro_adb_server_port(server));

    char* devices = nullptr;
    char* error = nullptr;
    // Device discovery (especially mDNS) completes asynchronously, so poll a
    // little when the caller needs a device for the shell step.
    for (int attempt = 0; attempt < 40; ++attempt) {
        andro_adb_string_free(devices);
        devices = nullptr;
        andro_adb_string_free(error);
        error = nullptr;
        rc = andro_adb_devices(server, &devices, &error);
        if (rc != ANDRO_ADB_OK) {
            std::fprintf(stderr, "devices failed: %s\n", error ? error : "");
            andro_adb_string_free(error);
            andro_adb_server_stop(server);
            return 1;
        }
        if (devices && devices[0] && !serial) {
            break;
        }
        if (devices && devices[0] &&
            (!serial || std::strstr(devices, serial))) {
            break;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(250));
    }
    std::printf("devices:\n%s", devices ? devices : "");
    andro_adb_string_free(devices);

    if (serial) {
        char* output = nullptr;
        rc = andro_adb_shell(server, serial, "echo andro-adb-embedded-ok",
                             &output, &error);
        if (rc != ANDRO_ADB_OK) {
            std::fprintf(stderr, "shell failed: %s\n", error ? error : "");
            andro_adb_string_free(error);
            andro_adb_server_stop(server);
            return 1;
        }
        std::printf("shell:\n%s", output);
        andro_adb_string_free(output);

        {
            const char* local = "/tmp/andro_adb_push_probe.txt";
            FILE* f = std::fopen(local, "w");
            if (f) { std::fputs("andro-push-ok\n", f); std::fclose(f); }
            error = nullptr;
            rc = andro_adb_push(server, serial, local,
                                "/data/local/tmp/andro_adb_push_probe.txt",
                                &error);
            if (rc != ANDRO_ADB_OK) {
                std::fprintf(stderr, "push failed: %s\n", error ? error : "");
                andro_adb_string_free(error);
                andro_adb_server_stop(server);
                return 1;
            }
            char* cat = nullptr;
            error = nullptr;
            rc = andro_adb_shell(server, serial,
                                 "cat /data/local/tmp/andro_adb_push_probe.txt",
                                 &cat, &error);
            if (rc != ANDRO_ADB_OK) {
                std::fprintf(stderr, "push verify failed: %s\n", error ? error : "");
                andro_adb_string_free(error);
                andro_adb_server_stop(server);
                return 1;
            }
            std::printf("push verify: %s", cat ? cat : "");
            andro_adb_string_free(cat);
        }

        char* resolved = nullptr;
        error = nullptr;
        rc = andro_adb_forward(server, serial, "tcp:0", "localabstract:andro_probe",
                               &resolved, &error);
        if (rc != ANDRO_ADB_OK) {
            std::fprintf(stderr, "forward failed: %s\n", error ? error : "");
            andro_adb_string_free(error);
            andro_adb_server_stop(server);
            return 1;
        }
        std::printf("forward resolved: %s\n", resolved ? resolved : "(none)");
        std::string forward_local = resolved ? std::string("tcp:") + resolved : "tcp:0";
        andro_adb_string_free(resolved);
        error = nullptr;
        rc = andro_adb_forward_remove(server, serial, forward_local.c_str(), &error);
        if (rc != ANDRO_ADB_OK) {
            std::fprintf(stderr, "forward remove failed: %s\n", error ? error : "");
            andro_adb_string_free(error);
            andro_adb_server_stop(server);
            return 1;
        }

        char* reverse_resolved = nullptr;
        error = nullptr;
        rc = andro_adb_reverse(server, serial, "localabstract:andro_reverse_probe",
                               "tcp:0", &reverse_resolved, &error);
        if (rc != ANDRO_ADB_OK) {
            std::fprintf(stderr, "reverse failed: %s\n", error ? error : "");
            andro_adb_string_free(error);
            andro_adb_server_stop(server);
            return 1;
        }
        std::printf("reverse resolved: %s\n",
                    reverse_resolved ? reverse_resolved : "(none)");
        andro_adb_string_free(reverse_resolved);
        error = nullptr;
        rc = andro_adb_reverse_remove(server, serial,
                                      "localabstract:andro_reverse_probe", &error);
        if (rc != ANDRO_ADB_OK) {
            std::fprintf(stderr, "reverse remove failed: %s\n", error ? error : "");
            andro_adb_string_free(error);
            andro_adb_server_stop(server);
            return 1;
        }
    }

    andro_adb_server_stop(server);
    std::printf("smoke: OK\n");
    return 0;
}
