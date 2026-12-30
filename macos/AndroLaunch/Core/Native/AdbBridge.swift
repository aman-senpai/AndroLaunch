//
//  AdbBridge.swift
//  AndroLaunch
//
//  Async-safe Swift ownership of the in-process AOSP adb library
//  (`native/adb`, `libandro_adb.dylib`).
//
//  The C library starts adb's host server on a worker thread inside this
//  process and exposes client operations over a loopback port (the standard
//  5037 when free, otherwise a private port). It never launches an `adb`
//  executable. All calls are serialized onto one queue because
//  adb's client library keeps process-global transport state; that also makes
//  the wrapper safe to call from any thread.
//
//  Callbacks are delivered on `AdbBridge`s serial queue, never synchronously on
//  the caller's thread. UI callers hop to the main queue themselves.
//
//  Dependency note: the current development build of `libandro_adb.dylib`
//  links Homebrew's protobuf/abseil/brotli/lz4/zstd dylibs. Those absolute paths
//  exist on this development Mac. Static-prefix builds (and the universal
//  binary) are tracked in native/adb/README.md "Remaining work"; this wrapper
//  does not depend on where the native library gets its dependencies from.
//

import Darwin
import Foundation
import os

final class AdbBridge {
    // MARK: - Identity

    /// Process-wide bridge. adb supports exactly one embedded server per process,
    /// which matches this singleton.
    static let shared = AdbBridge()

    /// The C library is linked into the app target, so the in-process backend is
    /// always present. Runtime start failures are reported per call.
    static let isLinked = true

    /// Version reported by the linked library, e.g. "andro-adb/1 37.0.0p1".
    var version: String {
        guard let raw = andro_adb_version() else { return "andro-adb" }
        return String(cString: raw)
    }

    // MARK: - Errors

    enum BridgeError: LocalizedError, Equatable {
        case portUnavailable
        case alreadyRunning
        case startFailed(String)
        case callFailed(String)
        case unsupported(String)
        case stopped
        case cancelled
        case timedOut(TimeInterval)

        var errorDescription: String? {
            switch self {
            case .portUnavailable:
                return "Could not reserve a private loopback port for the embedded adb server."
            case .alreadyRunning:
                return "The in-process adb server is already running with a different owner."
            case .startFailed(let message):
                return "The in-process adb server failed to start: \(message)"
            case .callFailed(let message):
                return "The in-process adb call failed: \(message)"
            case .unsupported(let message):
                return message
            case .stopped:
                return "The in-process adb server has been stopped."
            case .cancelled:
                return "The in-process adb operation was cancelled."
            case .timedOut(let seconds):
                return "The in-process adb operation did not finish within \(Int(seconds.rounded())) seconds."
            }
        }
    }

    /// Outcome of one remote shell command. `status` is the command's exit code
    /// as reported by the device over adb's shell-v2 protocol.
    struct ShellOutput {
        let stdout: Data
        let stderr: String
        let status: Int32

        var stdoutText: String { String(decoding: stdout, as: UTF8.self) }

        /// Merged output, in the order adb's single-stream shell would produce it.
        var combinedText: String {
            let error = stderr
            guard !error.isEmpty else { return stdoutText }
            return stdoutText.isEmpty ? error : stdoutText + error
        }

        var trimmedError: String {
            stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var trimmedOutput: String {
            stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// Cancellation token for one blocking native call. Cancelling is safe from
    /// any thread and aborts the call promptly, even while it holds the bridge
    /// queue. The token must outlive the call it is passed to.
    final class Operation {
        private let handle: OpaquePointer?

        init() {
            handle = andro_adb_op_create()
        }

        func cancel() {
            if let handle { andro_adb_op_cancel(handle) }
        }

        var isCancelled: Bool {
            guard let handle else { return true }
            return andro_adb_op_cancelled(handle) != 0
        }

        fileprivate var raw: OpaquePointer? { handle }

        deinit {
            if let handle { andro_adb_op_free(handle) }
        }
    }

    // MARK: - Private state

    private let queue = DispatchQueue(
        label: "com.senpai.AndroLaunch.adb-bridge", qos: .userInitiated)
    private static let queueKey = DispatchSpecificKey<UInt8>()
    private let logger = Logger(subsystem: "com.senpai.AndroLaunch", category: "AdbBridge")

    private var server: OpaquePointer?
    private var boundPort: Int32 = -1

    /// UserDefaults key for the last good port, so a copied setup command keeps
    /// working across restarts whenever the port is still free.
    private static let preferredPortKey = "AdbBridge.preferredPort"

    /// `~/Library/Application Support/AndroLaunch/adb-server.socket`, holding
    /// `tcp:127.0.0.1:<port>` while the embedded server runs. External `adb`
    /// clients can read it instead of hard-coding a port that changes.
    static var socketFileURL: URL? {
        guard
            let base = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        return base
            .appendingPathComponent("AndroLaunch", isDirectory: true)
            .appendingPathComponent("adb-server.socket")
    }

    /// Shell-friendly socket value for the Settings copy command.
    static var socketFileShellPath: String {
        "\"$HOME/Library/Application Support/AndroLaunch/adb-server.socket\""
    }

    private init() {
        // adb writes to sockets whose peer may vanish (wireless debugging
        // reconnect, USB unplug). Without this, that write raises SIGPIPE and
        // macOS terminates the whole app.
        _ = signal(SIGPIPE, SIG_IGN)
        queue.setSpecific(key: Self.queueKey, value: 1)
    }

    // MARK: - Lifecycle

    /// Starts the embedded server lazily on the standard adb port (5037) when
    /// it is free, otherwise on a private loopback port. Subsequent calls
    /// return the already-running port. The completion runs on the bridge
    /// queue.
    func start(completion: @escaping (Result<Int32, BridgeError>) -> Void) {
        queue.async {
            do {
                let handle = try self.startServerLocked()
                completion(.success(andro_adb_server_port(handle)))
            } catch let error as BridgeError {
                completion(.failure(error))
            } catch {
                completion(.failure(.startFailed(error.localizedDescription)))
            }
        }
    }

    /// Synchronously ensures the embedded server is running and returns its
    /// native handle for the mirror engine host. Must not be called from the
    /// bridge queue.
    func ensureServerHandle() -> OpaquePointer? {
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            return try? startServerLocked()
        }
        return queue.sync { try? startServerLocked() }
    }

    /// Stops the embedded server and joins its worker thread. Safe to call from
    /// any thread; bounded so app termination cannot hang behind a stuck shell
    /// command. Must not be used to restart after stopping in this process.
    func stop(timeout: DispatchTimeInterval = .seconds(2)) {
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            stopLocked()
            return
        }
        let group = DispatchGroup()
        group.enter()
        queue.async {
            self.stopLocked()
            group.leave()
        }
        if group.wait(timeout: .now() + timeout) == .timedOut {
            logger.error("Timed out waiting for the embedded adb server to stop")
        }
    }

    // MARK: - Client operations

    /// `host:devices-l` output, identical to `adb devices -l`.
    func devices(completion: @escaping (Result<String, BridgeError>) -> Void) {
        run { server in
            var output: UnsafeMutablePointer<CChar>?
            var error: UnsafeMutablePointer<CChar>?
            let status = andro_adb_devices(server, &output, &error)
            return try Self.consume(status: status, output: output, error: error)
        } completion: { result in
            completion(result)
        }
    }

    /// Runs a remote shell command and returns its combined output.
    func shell(
        serial: String, command: String,
        completion: @escaping (Result<String, BridgeError>) -> Void
    ) {
        run { server in
            var output: UnsafeMutablePointer<CChar>?
            var error: UnsafeMutablePointer<CChar>?
            let status = serial.withCString { serialCString in
                command.withCString { commandCString in
                    andro_adb_shell(server, serialCString, commandCString, &output, &error)
                }
            }
            return try Self.consume(status: status, output: output, error: error)
        } completion: { result in
            completion(result)
        }
    }

    /// Pushes one local file to the device through adb's file-sync protocol.
    func push(
        serial: String, local: String, remote: String,
        completion: @escaping (Result<Void, BridgeError>) -> Void
    ) {
        run { server in
            var error: UnsafeMutablePointer<CChar>?
            let status = serial.withCString { serialCString in
                local.withCString { localCString in
                    remote.withCString { remoteCString in
                        andro_adb_push(
                            server, serialCString, localCString, remoteCString, &error)
                    }
                }
            }
            let message = Self.consumeError(error)
            guard status == ANDRO_ADB_OK else {
                throw BridgeError.callFailed(
                    message.isEmpty ? Self.lastError() : message)
            }
            return ()
        } completion: { completion($0) }
    }

    /// Pulls one device file to the host through adb's file-sync protocol.
    func pull(
        serial: String, remote: String, local: String,
        completion: @escaping (Result<Void, BridgeError>) -> Void
    ) {
        run { server in
            var error: UnsafeMutablePointer<CChar>?
            let status = serial.withCString { serialCString in
                remote.withCString { remoteCString in
                    local.withCString { localCString in
                        andro_adb_pull(
                            server, serialCString, remoteCString, localCString, &error)
                    }
                }
            }
            let message = Self.consumeError(error)
            guard status == ANDRO_ADB_OK else {
                throw BridgeError.callFailed(
                    message.isEmpty ? Self.lastError() : message)
            }
            return ()
        } completion: { completion($0) }
    }

    /// Installs an APK through the in-process adb (sync push + `pm install`).
    func install(
        serial: String, apkPath: String,
        completion: @escaping (Result<Void, BridgeError>) -> Void
    ) {
        run { server in
            var error: UnsafeMutablePointer<CChar>?
            let status = serial.withCString { serialCString in
                apkPath.withCString { apkCString in
                    andro_adb_install(server, serialCString, apkCString, &error)
                }
            }
            let message = Self.consumeError(error)
            guard status == ANDRO_ADB_OK else {
                throw BridgeError.callFailed(
                    message.isEmpty ? Self.lastError() : message)
            }
            return ()
        } completion: { completion($0) }
    }

    /// Runs one host service (connect/disconnect/pair/mdns/…) and returns the
    /// server response. No adb executable is involved.
    func hostCommand(
        _ service: String,
        completion: @escaping (Result<String, BridgeError>) -> Void
    ) {
        run { server in
            var output: UnsafeMutablePointer<CChar>?
            var error: UnsafeMutablePointer<CChar>?
            let status = service.withCString { serviceCString in
                andro_adb_host_command(server, serviceCString, &output, &error)
            }
            return try Self.consume(status: status, output: output, error: error)
        } completion: { completion($0) }
    }

    /// Blocking shell used by the device-list parser, which already runs on a
    /// background queue. Never call this from the main thread or from a bridge
    /// callback.
    func shellSynchronously(serial: String, command: String) throws -> String {
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            throw BridgeError.unsupported(
                "shellSynchronously must not be called from the bridge queue")
        }
        return try queue.sync {
            let server = try startServerLocked()
            var output: UnsafeMutablePointer<CChar>?
            var error: UnsafeMutablePointer<CChar>?
            let status = serial.withCString { serialCString in
                command.withCString { commandCString in
                    andro_adb_shell(server, serialCString, commandCString, &output, &error)
                }
            }
            return try Self.consume(status: status, output: output, error: error)
        }
    }

    /// Creates `local -> remote` forwarding for `serial`, for example
    /// `tcp:27183` to `localabstract:scrcpy_1234`.
    ///
    /// The native implementation sends a `host:forward` request and consumes
    /// the second OKAY plus the optional resolved-port string. If `local` is
    /// `tcp:0`, the completion returns the port chosen by adb.
    func forward(
        serial: String, local: String, remote: String,
        completion: @escaping (Result<String, BridgeError>) -> Void
    ) {
        run { server in
            var output: UnsafeMutablePointer<CChar>?
            var error: UnsafeMutablePointer<CChar>?
            let status = serial.withCString { serialCString in
                local.withCString { localCString in
                    remote.withCString { remoteCString in
                        andro_adb_forward(
                            server, serialCString, localCString, remoteCString, &output,
                            &error)
                    }
                }
            }
            return try Self.consume(status: status, output: output, error: error)
        } completion: { result in
            completion(result)
        }
    }

    /// Removes a forward previously created for `serial`.
    func forwardRemove(
        serial: String, local: String,
        completion: @escaping (Result<Void, BridgeError>) -> Void
    ) {
        run { server in
            var error: UnsafeMutablePointer<CChar>?
            let status = serial.withCString { serialCString in
                local.withCString { localCString in
                    andro_adb_forward_remove(server, serialCString, localCString, &error)
                }
            }
            let message = Self.consumeError(error)
            guard status == ANDRO_ADB_OK else {
                throw BridgeError.callFailed(
                    message.isEmpty ? Self.lastError() : message)
            }
            return ()
        } completion: { result in
            completion(result)
        }
    }

    /// Creates `remote device socket -> local tcp` reverse forwarding.
    func reverse(
        serial: String, remote: String, local: String,
        completion: @escaping (Result<String, BridgeError>) -> Void
    ) {
        run { server in
            var output: UnsafeMutablePointer<CChar>?
            var error: UnsafeMutablePointer<CChar>?
            let status = serial.withCString { serialCString in
                remote.withCString { remoteCString in
                    local.withCString { localCString in
                        andro_adb_reverse(
                            server, serialCString, remoteCString, localCString, &output,
                            &error)
                    }
                }
            }
            return try Self.consume(status: status, output: output, error: error)
        } completion: { completion($0) }
    }

    /// Removes a reverse forwarding previously created for `serial`.
    func reverseRemove(
        serial: String, remote: String,
        completion: @escaping (Result<Void, BridgeError>) -> Void
    ) {
        run { server in
            var error: UnsafeMutablePointer<CChar>?
            let status = serial.withCString { serialCString in
                remote.withCString { remoteCString in
                    andro_adb_reverse_remove(server, serialCString, remoteCString, &error)
                }
            }
            let message = Self.consumeError(error)
            guard status == ANDRO_ADB_OK else {
                throw BridgeError.callFailed(
                    message.isEmpty ? Self.lastError() : message)
            }
            return ()
        } completion: { completion($0) }
    }

    /// Raw adb host service request, e.g. `host:version` or `host:connect:...`.
    func query(
        service: String,
        completion: @escaping (Result<String, BridgeError>) -> Void
    ) {
        run { server in
            var output: UnsafeMutablePointer<CChar>?
            var error: UnsafeMutablePointer<CChar>?
            let status = service.withCString { serviceCString in
                andro_adb_query(server, serviceCString, &output, &error)
            }
            return try Self.consume(status: status, output: output, error: error)
        } completion: { result in
            completion(result)
        }
    }

    // MARK: - Cancellable client operations

    /// Runs a shell command and returns the device's separate stdout/stderr and
    /// remote exit code. `operation` aborts the call from any thread.
    func shellOutput(
        serial: String, command: String, operation: Operation,
        completion: @escaping (Result<ShellOutput, BridgeError>) -> Void
    ) {
        run { server in
            try Self.shellOutput(
                server: server, serial: serial, command: command, operation: operation)
        } completion: { completion($0) }
    }

    /// Blocking shell with separate streams and a remote exit code. `timeout`
    /// aborts the native call; `shouldCancel` is polled so callers can honour a
    /// stop sentinel while the command runs.
    func shellOutputSynchronously(
        serial: String, command: String,
        timeout: TimeInterval? = nil,
        operation: Operation = Operation(),
        shouldCancel: (() -> Bool)? = nil
    ) throws -> ShellOutput {
        try runSynchronously(
            timeout: timeout, operation: operation, shouldCancel: shouldCancel
        ) { server in
            try Self.shellOutput(
                server: server, serial: serial, command: command, operation: operation)
        }
    }

    /// Runs one binary-safe exec-out command (e.g. `screencap -p`) and returns
    /// its raw stdout bytes.
    func execOutSynchronously(
        serial: String, command: String,
        timeout: TimeInterval? = nil,
        operation: Operation = Operation(),
        shouldCancel: (() -> Bool)? = nil
    ) throws -> Data {
        try runSynchronously(
            timeout: timeout, operation: operation, shouldCancel: shouldCancel
        ) { server in
            var output: UnsafeMutablePointer<CChar>?
            var outputLength = 0
            var error: UnsafeMutablePointer<CChar>?
            let status = serial.withCString { serialCString in
                command.withCString { commandCString in
                    andro_adb_exec_out(
                        server, serialCString, commandCString, operation.raw,
                        &output, &outputLength, &error)
                }
            }
            let message = Self.consumeError(error)
            let data = output.map { Data(bytes: $0, count: outputLength) } ?? Data()
            andro_adb_string_free(output)
            guard status == ANDRO_ADB_OK else {
                throw Self.bridgeError(status: status, message: message)
            }
            return data
        }
    }

    /// Opens a raw device transport service (for example `emu:kill`) and returns
    /// the bytes it sends before closing.
    func deviceService(
        serial: String, service: String, operation: Operation,
        completion: @escaping (Result<Data, BridgeError>) -> Void
    ) {
        run { server in
            try Self.deviceService(
                server: server, serial: serial, service: service, operation: operation)
        } completion: { completion($0) }
    }

    /// Blocking device-service call with an optional deadline.
    func deviceServiceSynchronously(
        serial: String, service: String,
        timeout: TimeInterval? = nil,
        operation: Operation = Operation(),
        shouldCancel: (() -> Bool)? = nil
    ) throws -> Data {
        try runSynchronously(
            timeout: timeout, operation: operation, shouldCancel: shouldCancel
        ) { server in
            try Self.deviceService(
                server: server, serial: serial, service: service, operation: operation)
        }
    }

    /// Blocking `host:devices-l` for callers that cannot use the completion API.
    func devicesSynchronously(
        timeout: TimeInterval? = nil,
        operation: Operation = Operation(),
        shouldCancel: (() -> Bool)? = nil
    ) throws -> String {
        try runSynchronously(
            timeout: timeout, operation: operation, shouldCancel: shouldCancel
        ) { server in
            try Self.querySynchronously(server: server, service: "host:devices-l")
        }
    }

    /// Blocking forward creation that returns the port chosen by adb when
    /// `local` is `tcp:0`.
    func forwardSynchronously(
        serial: String, local: String, remote: String,
        timeout: TimeInterval? = nil,
        operation: Operation = Operation(),
        shouldCancel: (() -> Bool)? = nil
    ) throws -> String {
        try runSynchronously(
            timeout: timeout, operation: operation, shouldCancel: shouldCancel
        ) { server in
            var resolved: UnsafeMutablePointer<CChar>?
            var error: UnsafeMutablePointer<CChar>?
            let status = serial.withCString { serialCString in
                local.withCString { localCString in
                    remote.withCString { remoteCString in
                        andro_adb_forward(
                            server, serialCString, localCString, remoteCString, &resolved,
                            &error)
                    }
                }
            }
            let message = Self.consumeError(error)
            guard status == ANDRO_ADB_OK else {
                throw Self.bridgeError(status: status, message: message)
            }
            defer { andro_adb_string_free(resolved) }
            return resolved.map { String(cString: $0) } ?? ""
        }
    }

    /// Pulls one file or a directory tree with cancellation. The linked
    /// header exposes `andro_adb_pull_op` (no per-byte progress callback), so
    /// `progress` is kept for caller compatibility and is not invoked; the
    /// operation still aborts promptly on timeout/cancel.
    func pullSynchronously(
        serial: String, remote: String, local: String,
        timeout: TimeInterval? = nil,
        operation: Operation = Operation(),
        progress: ((Int64, Int64) -> Void)? = nil,
        shouldCancel: (() -> Bool)? = nil
    ) throws {
        _ = progress
        try runSynchronously(
            timeout: timeout, operation: operation, shouldCancel: shouldCancel
        ) { server in
            var error: UnsafeMutablePointer<CChar>?
            let status = serial.withCString { serialCString in
                remote.withCString { remoteCString in
                    local.withCString { localCString in
                        andro_adb_pull_op(
                            server, serialCString, remoteCString, localCString,
                            operation.raw, &error)
                    }
                }
            }
            let message = Self.consumeError(error)
            guard status == ANDRO_ADB_OK else {
                throw Self.bridgeError(status: status, message: message)
            }
        }
    }

    /// Installs one or more APKs with the same session semantics as
    /// `adb install-multiple`/`adb install`.
    func installSynchronously(
        serial: String, apkPaths: [String],
        timeout: TimeInterval? = nil,
        operation: Operation = Operation(),
        shouldCancel: (() -> Bool)? = nil
    ) throws {
        guard !apkPaths.isEmpty else {
            throw BridgeError.callFailed("No APK path was provided.")
        }
        try runSynchronously(
            timeout: timeout, operation: operation, shouldCancel: shouldCancel
        ) { server in
            if apkPaths.count == 1 {
                var error: UnsafeMutablePointer<CChar>?
                let status = serial.withCString { serialCString in
                    apkPaths[0].withCString { apkCString in
                        andro_adb_install(server, serialCString, apkCString, &error)
                    }
                }
                let message = Self.consumeError(error)
                guard status == ANDRO_ADB_OK else {
                    throw Self.bridgeError(status: status, message: message)
                }
                return
            }

            let strings = apkPaths.map { strdup($0) }
            defer { strings.forEach { free($0) } }
            let pointers: [UnsafePointer<CChar>?] = strings.map {
                $0.map { UnsafePointer($0) }
            }
            var error: UnsafeMutablePointer<CChar>?
            let status = serial.withCString { serialCString in
                pointers.withUnsafeBufferPointer { buffer in
                    andro_adb_install_multiple(
                        server, serialCString, buffer.baseAddress, buffer.count,
                        operation.raw, &error)
                }
            }
            let message = Self.consumeError(error)
            guard status == ANDRO_ADB_OK else {
                throw Self.bridgeError(status: status, message: message)
            }
        }
    }

    // MARK: - Serialized execution

    /// Runs one C-API operation on the bridge queue after lazily starting the
    /// server. The operation closure executes on the bridge queue.
    private func run<T>(
        _ operation: @escaping (OpaquePointer) throws -> T,
        completion: @escaping (Result<T, BridgeError>) -> Void
    ) {
        queue.async {
            do {
                let server = try self.startServerLocked()
                let value = try operation(server)
                completion(.success(value))
            } catch let error as BridgeError {
                completion(.failure(error))
            } catch {
                completion(.failure(.callFailed(error.localizedDescription)))
            }
        }
    }

    /// Runs one C-API operation on the bridge queue and blocks the caller until
    /// it finishes, a deadline expires, or `shouldCancel` becomes true. The
    /// caller may cancel `operation` from another thread at any point.
    private func runSynchronously<T>(
        timeout: TimeInterval?,
        operation: Operation,
        shouldCancel: (() -> Bool)?,
        _ body: @escaping (OpaquePointer) throws -> T
    ) throws -> T {
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            throw BridgeError.unsupported(
                "Blocking adb calls must not be made from the bridge queue")
        }

        var boxedResult: Result<Any, BridgeError>?
        let semaphore = DispatchSemaphore(value: 0)
        queue.async {
            do {
                let server = try self.startServerLocked()
                boxedResult = .success(try body(server) as Any)
            } catch let error as BridgeError {
                boxedResult = .failure(error)
            } catch {
                boxedResult = .failure(.callFailed(error.localizedDescription))
            }
            semaphore.signal()
        }

        let deadline = timeout.map { Date().addingTimeInterval($0) }
        var timedOut: TimeInterval?
        while semaphore.wait(timeout: .now() + 0.05) == .timedOut {
            if operation.isCancelled || (shouldCancel?() ?? false) {
                operation.cancel()
            }
            if let deadline, Date() >= deadline {
                timedOut = timeout
                operation.cancel()
            }
        }
        if let timedOut {
            throw BridgeError.timedOut(timedOut)
        }
        guard let value = boxedResult else {
            throw BridgeError.callFailed("The in-process adb call produced no result.")
        }
        return try (value.get() as? T) ?? { throw BridgeError.callFailed("Unexpected adb result type.") }()
    }

    /// Must be called on `queue`.
    private func startServerLocked() throws -> OpaquePointer {
        if let server {
            return server
        }

        var lastMessage = ""
        // Prefer the standard adb port: when it is free, plain `adb devices`
        // and other local tools reach this server with no setup. If another
        // server owns 5037, fall back to the last good private port and then
        // to an ephemeral one.
        var candidates: [UInt16] = [5037]
        let stored = UserDefaults.standard.integer(forKey: Self.preferredPortKey)
        if stored > 1024, stored <= Int(UInt16.max),
            !candidates.contains(UInt16(stored))
        {
            candidates.append(UInt16(stored))
        }
        for _ in 0..<3 {
            guard let candidate = Self.freeLoopbackPort() else { break }
            if !candidates.contains(candidate) { candidates.append(candidate) }
        }
        guard !candidates.isEmpty else {
            throw BridgeError.portUnavailable
        }

        for candidate in candidates {
            var handle: OpaquePointer?
            let status = andro_adb_server_start(Int32(candidate), &handle)
            if status == ANDRO_ADB_OK, let handle {
                server = handle
                boundPort = andro_adb_server_port(handle)
                publishSocketFile(port: boundPort)
                logger.info(
                    "Embedded adb listening on 127.0.0.1:\(self.boundPort, privacy: .public)")
                return handle
            }
            if status == ANDRO_ADB_ALREADY_RUNNING {
                throw BridgeError.alreadyRunning
            }
            lastMessage = Self.lastError()
            logger.error(
                "Embedded adb start attempt failed on port \(candidate, privacy: .public): \(lastMessage, privacy: .public)"
            )
        }
        throw BridgeError.startFailed(
            lastMessage.isEmpty ? "unknown native error" : lastMessage)
    }

    /// Publishes the running port for external `adb` clients and remembers it
    /// so the next launch can reuse the same socket value.
    private func publishSocketFile(port: Int32) {
        UserDefaults.standard.set(Int(port), forKey: Self.preferredPortKey)
        guard let url = Self.socketFileURL else { return }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "tcp:127.0.0.1:\(port)\n".write(
                to: url, atomically: true, encoding: .utf8)
        } catch {
            logger.error(
                "Could not write the adb socket file: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    /// Removes the discovery file so a shell never reads a dead port.
    private func removeSocketFile() {
        guard let url = Self.socketFileURL else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Must be called on `queue`.
    private func stopLocked() {
        guard let server else { return }
        andro_adb_server_stop(server)
        self.server = nil
        boundPort = -1
        removeSocketFile()
        logger.info("Embedded adb stopped")
    }

    // MARK: - C-string and error helpers

    /// Runs shell-v2 and copies its two byte buffers and exit code before
    /// freeing the native allocations.
    private static func shellOutput(
        server: OpaquePointer, serial: String, command: String, operation: Operation
    ) throws -> ShellOutput {
        var stdout: UnsafeMutablePointer<CChar>?
        var stdoutLength = 0
        var stderr: UnsafeMutablePointer<CChar>?
        var stderrLength = 0
        var exitCode: Int32 = 0
        var error: UnsafeMutablePointer<CChar>?
        let status = serial.withCString { serialCString in
            command.withCString { commandCString in
                andro_adb_shell_bytes(
                    server, serialCString, commandCString, operation.raw,
                    &stdout, &stdoutLength, &stderr, &stderrLength, &exitCode, &error)
            }
        }
        let message = consumeError(error)
        let outputData = stdout.map { Data(bytes: $0, count: stdoutLength) } ?? Data()
        let errorData = stderr.map { Data(bytes: $0, count: stderrLength) } ?? Data()
        andro_adb_string_free(stdout)
        andro_adb_string_free(stderr)
        guard status == ANDRO_ADB_OK else {
            throw bridgeError(status: status, message: message)
        }
        return ShellOutput(
            stdout: outputData,
            stderr: String(decoding: errorData, as: UTF8.self),
            status: exitCode)
    }

    /// Opens one raw device service and copies everything it returns.
    private static func deviceService(
        server: OpaquePointer, serial: String, service: String, operation: Operation
    ) throws -> Data {
        var output: UnsafeMutablePointer<CChar>?
        var outputLength = 0
        var error: UnsafeMutablePointer<CChar>?
        let status = serial.withCString { serialCString in
            service.withCString { serviceCString in
                andro_adb_device_service(
                    server, serialCString, serviceCString, operation.raw,
                    &output, &outputLength, &error)
            }
        }
        let message = consumeError(error)
        let data = output.map { Data(bytes: $0, count: outputLength) } ?? Data()
        andro_adb_string_free(output)
        guard status == ANDRO_ADB_OK else {
            throw bridgeError(status: status, message: message)
        }
        return data
    }

    /// Runs one host query with no cancellation token.
    private static func querySynchronously(
        server: OpaquePointer, service: String
    ) throws -> String {
        var output: UnsafeMutablePointer<CChar>?
        var error: UnsafeMutablePointer<CChar>?
        let status = service.withCString { serviceCString in
            andro_adb_query(server, serviceCString, &output, &error)
        }
        return try consume(status: status, output: output, error: error)
    }

    private static func bridgeError(status: Int32, message: String) -> BridgeError {
        if status == ANDRO_ADB_CANCELLED {
            return .cancelled
        }
        return .callFailed(message.isEmpty ? lastError() : message)
    }

    /// Copies and frees the two C strings returned by one API call, translating
    /// a non-OK status into a Swift error.
    private static func consume(
        status: Int32,
        output: UnsafeMutablePointer<CChar>?,
        error: UnsafeMutablePointer<CChar>?
    ) throws -> String {
        let outputString = output.map { String(cString: $0) } ?? ""
        let errorString = error.map { String(cString: $0) } ?? ""
        andro_adb_string_free(output)
        andro_adb_string_free(error)
        guard status == ANDRO_ADB_OK else {
            throw BridgeError.callFailed(
                errorString.isEmpty ? lastError() : errorString)
        }
        return outputString
    }

    private static func consumeError(_ error: UnsafeMutablePointer<CChar>?) -> String {
        let message = error.map { String(cString: $0) } ?? ""
        andro_adb_string_free(error)
        return message
    }

    private static func lastError() -> String {
        guard let raw = andro_adb_last_error() else { return "" }
        return String(cString: raw)
    }

    // MARK: - Port selection

    /// Reserves an ephemeral loopback port by binding port 0, reading the
    /// assignment, and closing the probe socket. 5037 is excluded here because
    /// `startServerLocked()` tries the standard port explicitly before falling
    /// back to these private candidates.
    private static func freeLoopbackPort() -> UInt16? {
        for _ in 0..<8 {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            defer { Darwin.close(fd) }

            var reuse: Int32 = 1
            setsockopt(
                fd, SOL_SOCKET, SO_REUSEADDR, &reuse,
                socklen_t(MemoryLayout<Int32>.size))

            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = 0
            address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

            let bindResult = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                    Darwin.bind(fd, socketAddress, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindResult == 0 else { continue }

            var assigned = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let nameResult = withUnsafeMutablePointer(to: &assigned) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                    getsockname(fd, socketAddress, &length)
                }
            }
            guard nameResult == 0 else { continue }

            let port = UInt16(bigEndian: assigned.sin_port)
            if port > 1024 && port != 5037 {
                return port
            }
        }
        return nil
    }
}
