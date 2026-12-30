//
//  ADBService.swift
//  AndroLaunch
//
//  Created by Aman Raj on 21/4/25.
//

import Combine
import Foundation

#if canImport(AppKit)
    import AppKit
#endif

// MARK: - ADB Service Implementation

final class ADBService: ADBServiceProtocol {
    // MARK: - Protocol Requirements (Publishers)
    let devices = PassthroughSubject<[AndroidDevice], Never>()
    // Updated apps publisher to emit deviceID along with apps
    let apps = PassthroughSubject<(String, [AndroidApp]), Never>()
    let error = PassthroughSubject<String?, Never>()

    // MARK: - Internal State
    //
    // Device detection, server startup, listing, mirror sessions and shells all
    // run through the in-process adb library (`AdbBridge`) and mirror engine. No
    // external `adb` or `scrcpy` executable exists anywhere in this service.
    private let adbBridge = AdbBridge.shared
    private var embeddedADBPort: Int32?
    private var terminationObserver: NSObjectProtocol?
    private var cancellables = Set<AnyCancellable>()

    /// Device communication runs inside this process; no adb executable is
    /// required for detection, startup or device listing.
    var adbPath: String? { AppConstants.embeddedADBLabel }
    var isEmbeddedADB: Bool { AdbBridge.isLinked }

    // MARK: - Clipboard Sync State
    private var clipboardSyncDevices: Set<String> = []  // Mac -> Android enabled devices
    private var clipboardTimer: Timer?
    private var lastClipboardChangeCount: Int = -1
    private var lastClipboardText: String?
    private var clipboardCompanionInstalled: [String: Bool] = [:]
    private var clipboardCompanionCheckedAt: [String: Date] = [:]
    private var clipboardCompanionChecksInFlight: Set<String> = []
    /// Emits health events so `ClipboardBridge` can surface bridge state in the UI.
    let clipboardEvents = PassthroughSubject<ClipboardSyncEvent, Never>()

    // Store last published device list so disconnect can find all connection paths
    private var lastPublishedDevices: [AndroidDevice] = []

    // MARK: - Initialization
    init() {
        // The embedded adb server owns a worker thread inside this process; join
        // it on the way out so a terminated app leaves no server behind.
        #if canImport(AppKit)
            terminationObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification,
                object: nil,
                queue: nil
            ) { _ in
                AdbBridge.shared.stop()
            }
        #endif
    }

    deinit {
        if let terminationObserver {
            NotificationCenter.default.removeObserver(terminationObserver)
        }
    }

    // MARK: - ADB command router
    /// Runs one adb-style argument shape through `AdbBridge`. There is no
    /// subprocess fallback: an unknown shape fails explicitly.
    /// Shared for feature extensions (clipboard, notifications, transfers).
    func executeADBCommand(
        arguments: [String],
        completion: @escaping (Bool, String?, String?) -> Void
    ) {
        if executeWithInProcessADB(arguments: arguments, completion: completion) {
            return
        }
        let shape = arguments.joined(separator: " ")
        DispatchQueue.main.async {
            completion(
                false, nil,
                "Unsupported in-process adb command: \(shape). No adb executable fallback is available.")
        }
    }

    // MARK: - In-process adb command router

    /// Executes the adb argument shapes used by the app through `AdbBridge`.
    /// Returns false when the shape is unknown so the caller fails explicitly.
    private func executeWithInProcessADB(
        arguments: [String],
        completion: @escaping (Bool, String?, String?) -> Void
    ) -> Bool {
        func deliver(_ success: Bool, _ output: String?, _ error: String?) {
            DispatchQueue.main.async { completion(success, output, error) }
        }
        func deliver(_ result: Result<String, AdbBridge.BridgeError>, output: String? = nil) {
            switch result {
            case .success(let value):
                deliver(true, output ?? value, nil)
            case .failure(let error):
                deliver(false, output, error.localizedDescription)
            }
        }
        func deliverVoid(_ result: Result<Void, AdbBridge.BridgeError>) {
            switch result {
            case .success:
                deliver(true, nil, nil)
            case .failure(let error):
                deliver(false, nil, error.localizedDescription)
            }
        }

        guard let first = arguments.first else { return false }

        if arguments == ["start-server"] {
            adbBridge.start { result in
                switch result {
                case .success: deliver(true, nil, nil)
                case .failure(let error): deliver(false, nil, error.localizedDescription)
                }
            }
            return true
        }
        if arguments == ["kill-server"] {
            // The in-process server is owned by the app; a caller's kill/start
            // pairing must not tear it down. Report success without a process.
            deliver(true, nil, nil)
            return true
        }
        if first == "devices" {
            adbBridge.devices { result in
                switch result {
                case .success(let output):
                    deliver(true, "List of devices attached\n" + output, nil)
                case .failure(let error):
                    deliver(false, nil, error.localizedDescription)
                }
            }
            return true
        }
        if first == "connect", arguments.count >= 2 {
            adbBridge.hostCommand("connect:\(arguments[1])") { deliver($0) }
            return true
        }
        if first == "disconnect", arguments.count >= 2 {
            adbBridge.hostCommand("disconnect:\(arguments[1])") { deliver($0) }
            return true
        }
        if first == "disconnect" {
            adbBridge.hostCommand("disconnect:") { deliver($0) }
            return true
        }
        if first == "pair", arguments.count >= 3 {
            adbBridge.hostCommand("pair:\(arguments[2]):\(arguments[1])") { deliver($0) }
            return true
        }
        if first == "mdns", arguments.count >= 2 {
            let service = "mdns:" + arguments.dropFirst().joined(separator: ":")
            adbBridge.hostCommand(service) { deliver($0) }
            return true
        }

        guard first == "-s", arguments.count >= 3 else { return false }
        let serial = arguments[1]
        let rest = Array(arguments.dropFirst(2))
        guard let command = rest.first else { return false }

        switch command {
        case "shell":
            let shellCommand = rest.dropFirst().joined(separator: " ")
            guard !shellCommand.isEmpty else { return false }
            adbBridge.shell(serial: serial, command: shellCommand) { result in
                switch result {
                case .success(let output): deliver(true, output, nil)
                case .failure(let error): deliver(false, nil, error.localizedDescription)
                }
            }
            return true
        case "push":
            guard rest.count >= 3 else { return false }
            adbBridge.push(serial: serial, local: rest[1], remote: rest[2]) {
                deliverVoid($0)
            }
            return true
        case "pull":
            guard rest.count >= 3 else { return false }
            adbBridge.pull(serial: serial, remote: rest[1], local: rest[2]) {
                deliverVoid($0)
            }
            return true
        case "install":
            guard let apk = rest.last, apk.hasSuffix(".apk") else { return false }
            adbBridge.install(serial: serial, apkPath: apk) { result in
                switch result {
                case .success:
                    // Callers key off adb's success line; the native installer
                    // reports success by result code only.
                    deliver(true, "Success", nil)
                case .failure(let error):
                    deliver(false, nil, error.localizedDescription)
                }
            }
            return true
        case "uninstall":
            guard rest.count >= 2 else { return false }
            adbBridge.shell(serial: serial, command: "pm uninstall \(rest[1])") { result in
                switch result {
                case .success(let output):
                    let ok = output.contains("Success")
                    deliver(ok, output, ok ? nil : output)
                case .failure(let error):
                    deliver(false, nil, error.localizedDescription)
                }
            }
            return true
        case "forward":
            if rest.count >= 2, rest[1] == "--remove" {
                guard rest.count >= 3 else { return false }
                adbBridge.forwardRemove(serial: serial, local: rest[2]) { deliverVoid($0) }
                return true
            }
            guard rest.count >= 3 else { return false }
            adbBridge.forward(serial: serial, local: rest[1], remote: rest[2]) { result in
                switch result {
                case .success(let resolved): deliver(true, resolved, nil)
                case .failure(let error): deliver(false, nil, error.localizedDescription)
                }
            }
            return true
        case "reverse":
            if rest.count >= 2, rest[1] == "--remove" {
                guard rest.count >= 3 else { return false }
                adbBridge.reverseRemove(serial: serial, remote: rest[2]) { deliverVoid($0) }
                return true
            }
            guard rest.count >= 3 else { return false }
            adbBridge.reverse(serial: serial, remote: rest[1], local: rest[2]) { result in
                switch result {
                case .success(let resolved): deliver(true, resolved, nil)
                case .failure(let error): deliver(false, nil, error.localizedDescription)
                }
            }
            return true
        case "reboot":
            // `adb reboot [mode]` is a transport request; the embedded backend
            // exposes shells, and `shell reboot <mode>` reaches the same init
            // service without an executable.
            let mode = rest.dropFirst().joined(separator: " ")
            let command = mode.isEmpty ? "reboot" : "reboot \(mode)"
            adbBridge.shell(serial: serial, command: command) { result in
                switch result {
                case .success: deliver(true, nil, nil)
                case .failure(let error): deliver(false, nil, error.localizedDescription)
                }
            }
            return true
        default:
            return false
        }
    }

    // MARK: - ADB Backend Discovery

    /// Reports the backend used for device communication. Always the
    /// human-readable token for the in-process library; there is no executable.
    func detectADBPath() -> String? {
        AppConstants.embeddedADBLabel
    }

    func findADB() {
        error.send(nil)
        startADBDaemon()
    }

    func startADBDaemon() {
        adbBridge.start { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let port):
                let firstStart = self.embeddedADBPort == nil
                self.embeddedADBPort = port
                if firstStart {
                    #if DEBUG
                        NSLog("[ADBService] in-process adb ready on 127.0.0.1:%d", port)
                    #endif
                    self.scheduleStartupDeviceDiscovery()
                }
            case .failure(let bridgeError):
                DispatchQueue.main.async {
                    self.error.send(bridgeError.localizedDescription)
                    self.devices.send([])
                }
            }
        }
    }

    /// A freshly started in-process server discovers mDNS/TLS transports
    /// asynchronously. Poll a few times so the first menu build is not stuck on
    /// an empty list when a Wi-Fi device is already connected.
    private func scheduleStartupDeviceDiscovery() {
        for delay in stride(from: 0.4, through: 60.0, by: 2.5) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.lastPublishedDevices.isEmpty else { return }
                self.listDevices()
            }
        }
    }

    // MARK: - Device Listing
    func listDevices() {
        adbBridge.devices { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let output):
                // Parsing performs per-device property shells; keep it off main.
                DispatchQueue.global(qos: .userInitiated).async {
                    let devices = self.parseDevices(from: output)
                    #if DEBUG
                        NSLog(
                            "[ADBService] in-process adb discovered %d device(s)",
                            devices.count)
                    #endif

                    DispatchQueue.main.async {
                        self.lastPublishedDevices = devices
                        self.devices.send(devices)
                    }
                }
            case .failure(let bridgeError):
                DispatchQueue.main.async {
                    self.error.send(bridgeError.localizedDescription)
                    self.devices.send([])
                }
            }
        }
    }

    // MARK: - Private Helper: Parse ADB Devices Output
    private func parseDevices(from output: String) -> [AndroidDevice] {
        let states = [
            "device", "unauthorized", "offline", "no permissions", "authorizing",
            "connecting", "recovery", "sideload", "bootloader", "host", "rescue",
        ]

        struct ParsedEntry {
            let deviceID: String
            let modelName: String
            let rawModel: String?
        }

        var allEntries = [ParsedEntry]()

        // --- Pass 1: Parse all lines (no ADB calls yet) ---
        output.enumerateLines { line, _ in
            guard
                !line.lowercased().contains("list of devices attached")
                    && !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return }

            guard let (deviceID, state, details) = Self.splitDeviceLine(line, states: states)
            else {
                print("[ADBService] Line did not match device pattern: \(line)")
                return
            }

            var cleanDeviceID = deviceID
            if cleanDeviceID.contains(".:") {
                cleanDeviceID = cleanDeviceID.replacingOccurrences(of: ".:", with: ":")
            }

            var modelName = "Android Device"
            var rawModel: String?

            if let details = details {
                let modelPattern = #"model:([^\s]+)"#
                if let modelMatch = try? NSRegularExpression(pattern: modelPattern)
                    .firstMatch(in: details, range: NSRange(details.startIndex..., in: details)),
                    let modelRng = Range(modelMatch.range(at: 1), in: details)
                {
                    rawModel = String(details[modelRng])
                    modelName = rawModel!.replacingOccurrences(of: "_", with: " ")
                }
            }

            if state == "device" {
                allEntries.append(
                    ParsedEntry(deviceID: cleanDeviceID, modelName: modelName, rawModel: rawModel))
            } else {
                print("Found device in state \(state): \(cleanDeviceID)")
            }
        }

        // --- Pass 2: Deduplicate by serial number, prefer IP-based connections ---
        // Sort: IP-based IDs first (shorter, more reliable), mDNS last
        let sortedEntries = allEntries.sorted { lhs, rhs in
            let lhsIsMDNS =
                lhs.deviceID.contains("_tcp") || lhs.deviceID.contains("_udp")
            let rhsIsMDNS =
                rhs.deviceID.contains("_tcp") || rhs.deviceID.contains("_udp")
            if lhsIsMDNS != rhsIsMDNS { return !lhsIsMDNS }
            return false
        }

        var seenSerials = Set<String>()
        var devices = [AndroidDevice]()

        // Only fetch properties for the winning entry per serial
        for entry in sortedEntries {
            let props = fetchDeviceProperties(deviceID: entry.deviceID)

            let dedupKey = props.serialNumber ?? entry.modelName
            if seenSerials.contains(dedupKey) {
                continue
            }
            seenSerials.insert(dedupKey)

            let newDevice = AndroidDevice(
                id: entry.deviceID,
                name: entry.modelName,
                model: entry.rawModel,
                isConnected: true,
                serialNumber: props.serialNumber,
                androidVersion: props.androidVersion,
                apiLevel: props.apiLevel,
                batteryLevel: props.batteryLevel,
                isCharging: props.isCharging
            )
            devices.append(newDevice)
        }

        // No need to disconnect redundant entries — both point to the same physical
        // device and disconnecting one can destabilize the other. Since all ADB
        // commands use `-s <deviceID>`, duplicates don't cause ambiguity errors.

        return devices
    }

    /// Split an `adb devices -l` line into (serial, state, details?).
    /// Serial may contain spaces for mDNS/bonjour-discovered devices.
    private static func splitDeviceLine(
        _ line: String,
        states: [String]
    ) -> (String, String, String?)? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        // Find first occurrence of any state keyword as a whole word
        var bestMatch: (range: Range<String.Index>, state: String)?
        for state in states {
            let escaped = NSRegularExpression.escapedPattern(for: state)
            let pattern = "(?:^|\\s)(\(escaped))(?:$|\\s)"
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let nsRange = NSRange(trimmed.startIndex..., in: trimmed)
            if let match = regex.firstMatch(in: trimmed, range: nsRange),
                match.numberOfRanges >= 2,
                let stateRange = Range(match.range(at: 1), in: trimmed)
            {
                if bestMatch == nil || stateRange.lowerBound < bestMatch!.range.lowerBound {
                    bestMatch = (stateRange, state)
                }
            }
        }
        guard let match = bestMatch else { return nil }

        let deviceID = String(trimmed[trimmed.startIndex..<match.range.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let detailsStart = trimmed.index(after: match.range.upperBound)
        let details: String?
        if detailsStart < trimmed.endIndex {
            details = String(trimmed[detailsStart...]).trimmingCharacters(
                in: .whitespacesAndNewlines)
        } else {
            details = nil
        }
        return (deviceID, match.state, details)
    }

    // MARK: - App Listing
    func fetchApps(for deviceID: String) {
        // App listing is a scrcpy-server mode, not the scrcpy client. Push the
        // bundled server jar and run it through the in-process adb shell; no
        // scrcpy process (and therefore no external adb server) is spawned.
        guard let serverPath = BundledTools.scrcpyServerPath else {
            error.send(
                "The bundled scrcpy server is missing from this build. Reinstall AndroLaunch to restore it."
            )
            apps.send((deviceID, []))
            return
        }

        var cleanDeviceID = deviceID
        if cleanDeviceID.contains(".:") {
            cleanDeviceID = cleanDeviceID.replacingOccurrences(of: ".:", with: ":")
        }
        let serverVersion = BundledTools.manifest.scrcpyServer ?? "5.0.1"
        let remoteServer = "/data/local/tmp/scrcpy-server.jar"
        let command =
            "CLASSPATH=\(remoteServer) app_process / com.genymobile.scrcpy.Server "
            + "\(serverVersion) log_level=info list_apps=true"

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            self.adbBridge.push(
                serial: cleanDeviceID, local: serverPath, remote: remoteServer
            ) { result in
                switch result {
                case .failure(let error):
                    DispatchQueue.main.async {
                        self.error.send(
                            "Failed to stage scrcpy-server for \(deviceID): \(error.localizedDescription)"
                        )
                        self.apps.send((deviceID, []))
                    }
                case .success:
                    self.adbBridge.shell(serial: cleanDeviceID, command: command) {
                        result in
                        DispatchQueue.main.async {
                            switch result {
                            case .success(let output):
                                let apps = self.parseScrcpyApps(from: output)
                                self.apps.send((deviceID, apps))
                            case .failure(let error):
                                self.error.send(
                                    "Failed to fetch apps for \(deviceID): \(error.localizedDescription)"
                                )
                                self.apps.send((deviceID, []))
                            }
                        }
                    }
                }
            }
        }
    }

    private func parseScrcpyApps(from output: String) -> [AndroidApp] {
        var apps: [AndroidApp] = []
        let lines = output.components(separatedBy: .newlines)

        // Regex to match: * App Name package.name
        // Capture Group 1: App Name (lazy match until last space)
        // Capture Group 2: Package Name (non-whitespace)
        let pattern = #"^\s*[\*\-]\s+(.+?)\s+(\S+)$"#
        let regex = try? NSRegularExpression(pattern: pattern)

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }

            let range = NSRange(trimmed.startIndex..., in: trimmed)
            if let match = regex?.firstMatch(in: trimmed, options: [], range: range),
                match.numberOfRanges == 3
            {

                if let nameRange = Range(match.range(at: 1), in: trimmed),
                    let pkgRange = Range(match.range(at: 2), in: trimmed)
                {

                    let name = String(trimmed[nameRange]).trimmingCharacters(in: .whitespaces)
                    let packageName = String(trimmed[pkgRange]).trimmingCharacters(in: .whitespaces)

                    let app = AndroidApp(
                        id: packageName,
                        name: name,
                        iconName: "android",
                        packageName: packageName
                    )
                    apps.append(app)
                }
            }
        }

        return apps.sorted { $0.name < $1.name }
    }

    /// Fetch serial, android version, API level, battery level, and charging status
    /// in a single in-process ADB shell call.
    private struct DeviceProperties {
        var serialNumber: String?
        var androidVersion: String?
        var apiLevel: String?
        var batteryLevel: Int?
        var isCharging: Bool?
    }

    private func fetchDeviceProperties(deviceID: String) -> DeviceProperties {
        var props = DeviceProperties()
        do {
            let cmd =
                "getprop ro.serialno; getprop ro.build.version.release; getprop ro.build.version.sdk; dumpsys battery"
            let output = try adbBridge.shellSynchronously(serial: deviceID, command: cmd)
            let lines = output.components(separatedBy: .newlines)

            // Line 0: serial number
            if lines.indices.contains(0) {
                let s = lines[0].trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty { props.serialNumber = s }
            }
            // Line 1: android version
            if lines.indices.contains(1) {
                let v = lines[1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty { props.androidVersion = v }
            }
            // Line 2: API level
            if lines.indices.contains(2) {
                let a = lines[2].trimmingCharacters(in: .whitespacesAndNewlines)
                if !a.isEmpty { props.apiLevel = a }
            }
            // Lines 3+: dumpsys battery output
            for line in lines.dropFirst(3) {
                if line.contains("level:") {
                    let parts = line.components(separatedBy: ":")
                    if parts.count == 2 {
                        props.batteryLevel = Int(parts[1].trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                }
                if line.contains("AC powered")
                    || line.contains("USB powered")
                    || line.contains("Wireless powered")
                {
                    let parts = line.components(separatedBy: ":")
                    if parts.count == 2,
                        parts[1].trimmingCharacters(in: .whitespacesAndNewlines) == "true"
                    {
                        props.isCharging = true
                    }
                }
            }
        } catch {
            print("[ADBService] fetchDeviceProperties error for \(deviceID): \(error)")
        }
        return props
    }

    // MARK: - Mirroring (in-process engine)

    /// Mirrors the entire device screen using the in-process engine.
    func mirrorDevice(
        deviceID: String, deviceName: String?, audioEnabled: Bool, clipboardEnabled: Bool,
        maxSize: Int?, maxFPS: Int?, bitRate: Int?, orientation: String?, borderless: Bool,
        flexDisplay: Bool
    ) {
        let options = MirrorOptions(
            audioForwarding: audioEnabled,
            alwaysOnTop: false,
            screenOff: false,
            borderless: borderless,
            clipboard: clipboardEnabled,
            recording: false,
            macKeyboard: true)
        let quality = MirrorQuality(
            maxSize: maxSize,
            maxFPS: maxFPS,
            bitRate: bitRate,
            orientation: orientation,
            flexDisplay: flexDisplay)
        let resolvedName =
            deviceName ?? lastPublishedDevices.first(where: { $0.id == deviceID })?.name
        _ = startMirrorSession(
            deviceID: deviceID,
            deviceName: resolvedName,
            quality: quality,
            options: options,
            recordPath: nil)
    }

    /// Native adapter for the repository's app-window entry point. Routes
    /// through the shared native mirror window; the in-process engine runs
    /// one session at a time, so an active session is not pre-empted.
    func launchApp(
        packageID: String, deviceID: String, appName: String?, deviceName: String?,
        audioEnabled: Bool, resolution: Int, clipboardEnabled: Bool, flexDisplay: Bool,
        useVirtualDisplay: Bool
    ) {
        guard !MirrorWindowController.shared.isPresenting,
            !CameraController.shared.isPreviewing,
            AppWindowController.shared.openWindows.isEmpty,
            activeMirrorSession == nil
        else {
            error.send(
                "A mirror window is already open. Close it before opening an app window.")
            return
        }
        var configuration = MirrorSessionConfiguration()
        configuration.windowTitle =
            "\(appName?.isEmpty == false ? appName! : packageID) — \(deviceName ?? deviceID)"
        configuration.maxSize = max(0, resolution)
        configuration.audio = audioEnabled
        configuration.clipboardAutosync = clipboardEnabled
        configuration.startApp = packageID
        if useVirtualDisplay {
            configuration.newDisplay = ""
            configuration.flexDisplay = flexDisplay
        }
        let accepted = MirrorWindowController.shared.present(
            serial: deviceID, displayName: deviceName, configuration: configuration)
        if !accepted {
            error.send(
                "The in-process engine couldn't open this app window. Close any other mirror window and try again.")
        }
    }

    func launchCamera(deviceID: String, facing: CameraFacing) {
        mirrorCamera(
            deviceID: deviceID, deviceName: nil, audioEnabled: false,
            facing: facing.rawValue, fps: 30, size: 1280, bitRate: 12,
            orientation: nil, aspectRatio: nil)
    }

    /// Native adapter for the repository's camera entry point. `size` is a
    /// max dimension (mirroring `maxSize`), translated to the engine's
    /// `cameraSize` WxH form; `bitRate` is in Mbps and the engine takes
    /// bits per second.
    func mirrorCamera(
        deviceID: String, deviceName: String?, audioEnabled: Bool, facing: String?, fps: Int?,
        size: Int?, bitRate: Int?, orientation: String?, aspectRatio: String?
    ) {
        guard !MirrorWindowController.shared.isPresenting,
            !CameraController.shared.isPreviewing,
            AppWindowController.shared.openWindows.isEmpty,
            activeMirrorSession == nil
        else {
            error.send(
                "A mirror window is already open. Close it before previewing the camera.")
            return
        }
        let facingValue: String? = {
            guard let facing else { return nil }
            let normalized = facing.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard normalized != "auto", !normalized.isEmpty else { return nil }
            return normalized
        }()
        let aspectValue: String? = {
            guard let aspectRatio else { return nil }
            let normalized = aspectRatio.trimmingCharacters(in: .whitespacesAndNewlines)
            guard normalized.lowercased() != "auto", !normalized.isEmpty else { return nil }
            return normalized
        }()
        var configuration = MirrorSessionConfiguration()
        configuration.windowTitle = "AndroLaunch Camera - \(deviceID)"
        configuration.videoSource = .camera
        configuration.audio = audioEnabled
        configuration.clipboardAutosync = false
        configuration.maxSize = max(0, size ?? 0)
        configuration.maxFPS = max(0, fps ?? 0)
        configuration.videoBitRate = max(0, bitRate ?? 0) * 1_000_000
        configuration.cameraFacing = facingValue
        configuration.cameraFPS = max(0, fps ?? 0)
        if let size, size > 0 {
            let height = max(1, (Double(size) * 9.0 / 16.0).rounded())
            configuration.cameraSize = "\(size)x\(Int(height))"
        }
        configuration.cameraAspectRatio = aspectValue
        if let orientation, orientation != "Auto" {
            configuration.orientation = orientation
        }
        let accepted = MirrorWindowController.shared.present(
            serial: deviceID, displayName: deviceName, configuration: configuration)
        if !accepted {
            error.send(
                "The camera preview couldn't start. Close any other mirror window, then try again.")
        }
    }

    // MARK: - Mirror Session (Mirror Controls)

    /// Session lifecycle for the floating mirror panel. The panel must describe
    /// what actually launched, not what the switches wish had launched.
    let mirrorSessionEvents = PassthroughSubject<MirrorSessionEvent, Never>()

    private struct MirrorStartRequest {
        let deviceID: String
        let deviceName: String?
        let quality: MirrorQuality
        let options: MirrorOptions
        let recordPath: String?
    }

    /// The session currently presented by the shared mirror window.
    private var activeMirrorSession: MirrorSessionSnapshot?
    /// A restart requested while the previous session was still stopping.
    private var pendingMirrorRestart: MirrorStartRequest?
    /// The current stop is deliberate (restart/close), so its finish is not a
    /// failure.
    private var mirrorStopRequested = false

    /// What was actually launched for this device, if a mirror session is live.
    func mirrorSession(for deviceID: String) -> MirrorSessionSnapshot? {
        guard activeMirrorSession?.deviceID == deviceID else { return nil }
        return activeMirrorSession
    }

    func isMirrorSessionActive(deviceID: String) -> Bool {
        activeMirrorSession?.deviceID == deviceID
    }

    /// Restart (or start) the mirror for one device with `options`, preserving the
    /// caller's quality preset.
    @discardableResult
    func restartMirror(
        deviceID: String,
        options: MirrorOptions,
        quality: MirrorQuality,
        recordPath: String? = nil
    ) -> Bool {
        let name = lastPublishedDevices.first(where: { $0.id == deviceID })?.name
        return startMirrorSession(
            deviceID: deviceID,
            deviceName: name,
            quality: quality,
            options: options,
            recordPath: recordPath)
    }

    /// Starts the shared mirror window, or restarts it when this device already
    /// owns it. The engine runs one native session at a time, so a restart waits
    /// for the previous session's finish callback before presenting again.
    @discardableResult
    func startMirrorSession(
        deviceID: String,
        deviceName: String?,
        quality: MirrorQuality,
        options: MirrorOptions,
        recordPath: String?
    ) -> Bool {
        assert(Thread.isMainThread, "mirror sessions are presented on the main thread")
        let request = MirrorStartRequest(
            deviceID: deviceID,
            deviceName: deviceName,
            quality: quality,
            options: options,
            recordPath: recordPath)

        if let active = activeMirrorSession {
            guard active.deviceID == deviceID else {
                return failMirrorStart(
                    deviceID: deviceID,
                    message:
                        "\(active.deviceName ?? active.deviceID) is already mirroring. The in-process engine runs one session at a time.")
            }
            pendingMirrorRestart = request
            mirrorStopRequested = true
            MirrorWindowController.shared.stop()
            return true
        }

        if MirrorWindowController.shared.isPresenting {
            return failMirrorStart(
                deviceID: deviceID,
                message:
                    "A mirror window is already open. Close it before changing mirror options.")
        }
        if CameraController.shared.isPreviewing {
            return failMirrorStart(
                deviceID: deviceID,
                message: "The camera preview is using the mirror engine. Stop it first.")
        }
        if !AppWindowController.shared.openWindows.isEmpty {
            return failMirrorStart(
                deviceID: deviceID,
                message: "An app window is using the mirror engine. Close it first.")
        }
        return presentMirror(request)
    }

    private func presentMirror(_ request: MirrorStartRequest) -> Bool {
        var configuration = MirrorSessionConfiguration()
        configuration.windowTitle = "AndroLaunch - \(request.deviceID)"
        configuration.maxSize = max(0, request.quality.maxSize ?? 0)
        configuration.maxFPS = max(0, request.quality.maxFPS ?? 0)
        configuration.videoBitRate = max(0, request.quality.bitRate ?? 0) * 1_000_000
        configuration.audio = request.options.audioForwarding
        configuration.clipboardAutosync = request.options.clipboard
        configuration.flexDisplay = request.quality.flexDisplay
        configuration.orientation = request.quality.orientation
        configuration.alwaysOnTop = request.options.alwaysOnTop
        configuration.screenOff = request.options.screenOff
        configuration.borderless = request.options.borderless
        configuration.macKeyboard = request.options.macKeyboard
        configuration.recordPath = request.recordPath

        let snapshot = MirrorSessionSnapshot(
            deviceID: request.deviceID,
            deviceName: request.deviceName,
            options: request.options,
            quality: request.quality,
            recordPath: request.recordPath,
            startedAt: Date())

        let accepted = MirrorWindowController.shared.present(
            serial: request.deviceID,
            displayName: request.deviceName,
            configuration: configuration,
            onFinished: { [weak self] result, error in
                self?.mirrorFinished(
                    deviceID: request.deviceID, result: result, error: error)
            })

        guard accepted else {
            return failMirrorStart(
                deviceID: request.deviceID,
                message:
                    "The in-process mirror window couldn't start. Close any other mirror window and try again.")
        }

        activeMirrorSession = snapshot
        mirrorStopRequested = false
        mirrorSessionEvents.send(.started(snapshot))
        return true
    }

    private func failMirrorStart(deviceID: String, message: String) -> Bool {
        error.send(message)
        mirrorSessionEvents.send(.failed(deviceID: deviceID, message: message))
        return false
    }

    private func mirrorFinished(deviceID: String, result: Int, error: String?) {
        guard activeMirrorSession?.deviceID == deviceID else { return }
        activeMirrorSession = nil

        if let pending = pendingMirrorRestart {
            pendingMirrorRestart = nil
            mirrorStopRequested = false
            // A restart is a continuation of the same user action: present the
            // new configuration now that the native session is fully destroyed.
            _ = presentMirror(pending)
            return
        }

        let intentional = mirrorStopRequested
        mirrorStopRequested = false
        mirrorSessionEvents.send(.stopped(deviceID: deviceID))

        guard result != 0, !intentional else { return }
        let message =
            error?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? error!
            : "The mirror session ended with an error (result \(result))."
        self.error.send(message)
        mirrorSessionEvents.send(.failed(deviceID: deviceID, message: message))
    }

    /// Stops the mirror session for one device on purpose. The native session
    /// finishes asynchronously; `.stopped` arrives after it is destroyed.
    func stopMirrorSession(deviceID: String) {
        guard activeMirrorSession?.deviceID == deviceID else { return }
        pendingMirrorRestart = nil
        mirrorStopRequested = true
        MirrorWindowController.shared.stop()
    }

    func stopMirroring(deviceID: String) {
        if activeMirrorSession?.deviceID == deviceID {
            stopMirrorSession(deviceID: deviceID)
        } else {
            error.send("No mirror session is running for device \(deviceID).")
        }
    }
    // MARK: - Clipboard Sync Service
    // MARK: - Clipboard Sync Service

    /// Android package that receives Mac clipboard text via the WRITE broadcast.
    private static let clipboardCompanionPackage = CompanionClient.packageName
    /// Missing companions are re-checked after this interval; installed ones stay cached.
    private static let clipboardCompanionRecheckInterval: TimeInterval = 30

    func startClipboardSync(deviceID: String) {
        // Mac -> Android: opt this device into the shared pasteboard watcher.
        clipboardSyncDevices.insert(deviceID)
        startMacClipboardObserver()

        // Android -> Mac: the companion app owns this direction.
        startAndroidToMacClipboardSync(deviceID: deviceID)

        // Learn whether the companion exists so the UI never promises delivery it cannot do.
        checkClipboardCompanion(deviceID: deviceID)
    }

    // MARK: - Android -> Mac

    private func startAndroidToMacClipboardSync(deviceID: String) {
        // Android -> Mac clipboard is handled by the AndroLaunch companion. There
        // is no hidden mirror process to reuse, and none is spawned.
        clipboardEvents.send(
            .failed(
                deviceID: deviceID,
                message:
                    "Phone-to-Mac clipboard needs AndroLaunch Comp. Install it from the Clipboard menu."
            ))
    }

    func stopAllClipboardSync() {
        let ids = Array(clipboardSyncDevices)
        for id in ids { stopClipboardSync(deviceID: id) }
    }

    func stopClipboardSync(deviceID: String) {
        clipboardSyncDevices.remove(deviceID)
        if clipboardSyncDevices.isEmpty {
            stopMacClipboardObserver()
        }
    }

    // MARK: - Mac -> Android Clipboard Sync

    private func startMacClipboardObserver() {
        guard clipboardTimer == nil else { return }

        // Seed from the current pasteboard so enabling sharing does not replay stale text.
        let pasteboard = NSPasteboard.general
        lastClipboardChangeCount = pasteboard.changeCount
        lastClipboardText = pasteboard.string(forType: .string)

        // A light timer is enough: reading changeCount is cheap, and the full string is
        // only read (and synced) when the pasteboard actually changed.
        clipboardTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) {
            [weak self] _ in
            self?.checkMacClipboard()
        }
        clipboardTimer?.tolerance = 0.25
    }

    private func stopMacClipboardObserver() {
        clipboardTimer?.invalidate()
        clipboardTimer = nil
        lastClipboardChangeCount = -1
        lastClipboardText = nil
    }

    private func checkMacClipboard() {
        #if canImport(AppKit)
            let pasteboard = NSPasteboard.general
            guard pasteboard.changeCount != lastClipboardChangeCount else { return }
            lastClipboardChangeCount = pasteboard.changeCount

            guard let content = pasteboard.string(forType: .string), !content.isEmpty else {
                lastClipboardText = nil
                return
            }

            // Device clipboard sync can echo the text we just pushed back onto the
            // pasteboard; do not bounce that echo to the devices again.
            guard content != lastClipboardText else { return }
            lastClipboardText = content

            for deviceID in clipboardSyncDevices {
                // Deliberately not gated on `clipboardCompanionInstalled`: the user can
                // install the companion at any time, and a "missing" result cached before
                // that would silently disable delivery until the toggle was cycled.
                // Delivery itself is cheap when the channel is already up.
                sendClipboardToDevice(deviceID: deviceID, text: content)
            }
        #endif
    }

    func sendClipboardToDevice(
        deviceID: String, text: String, completion: ((Bool) -> Void)? = nil
    ) {
        guard !text.isEmpty else {
            completion?(false)
            return
        }

        // The first-party companion owns clipboard writes. It is reached over the
        // ADB tunnel (forwarded abstract socket), so there is no third-party app to
        // install and no shell quoting to get wrong.
        CompanionClient.shared.pushClipboard(text, deviceID: deviceID) {
            [weak self] delivered in
            guard let self else {
                completion?(false)
                return
            }
            if delivered {
                self.lastClipboardText = text
                self.clipboardEvents.send(.sent(deviceID: deviceID, at: Date()))
                completion?(true)
                return
            }

            self.clipboardEvents.send(
                .failed(
                    deviceID: deviceID,
                    message: "AndroLaunch Comp could not receive the text."))
            // Delivery failed; the app may have been uninstalled, so re-check quietly.
            self.checkClipboardCompanion(deviceID: deviceID, forceRefresh: true)
            completion?(false)
        }
    }

    // MARK: - Companion App Detection

    /// Verifies that the AndroLaunch companion is installed, caching positives and
    /// re-checking missing apps after a short interval. Results are published on
    /// `clipboardEvents` so `ClipboardBridge` can surface them.
    func checkClipboardCompanion(deviceID: String, forceRefresh: Bool = false) {
        if !forceRefresh, let cached = clipboardCompanionInstalled[deviceID] {
            let checkedAt = clipboardCompanionCheckedAt[deviceID] ?? .distantPast
            if cached || Date().timeIntervalSince(checkedAt) < Self.clipboardCompanionRecheckInterval
            {
                return
            }
        }

        // Menu builds can ask several times before the first result arrives.
        guard !clipboardCompanionChecksInFlight.contains(deviceID) else { return }
        clipboardCompanionChecksInFlight.insert(deviceID)

        executeADBCommand(
            arguments: ["-s", deviceID, "shell", "pm", "path", Self.clipboardCompanionPackage]
        ) { [weak self] success, output, _ in
            guard let self else { return }
            // `pm path` exits 0 for a missing package and simply prints nothing.
            let installed = success && (output?.contains("package:") == true)
            DispatchQueue.main.async {
                self.clipboardCompanionChecksInFlight.remove(deviceID)
                self.clipboardCompanionInstalled[deviceID] = installed
                self.clipboardCompanionCheckedAt[deviceID] = Date()
                self.clipboardEvents.send(
                    .companionChecked(deviceID: deviceID, installed: installed))
            }
        }
    }

    /// Last known companion state, `nil` before the first check completes.
    func cachedClipboardCompanionStatus(deviceID: String) -> Bool? {
        clipboardCompanionInstalled[deviceID]
    }

    /// Whether Mac -> Android delivery is currently opted in for this device.
    func isClipboardSyncActive(deviceID: String) -> Bool {
        clipboardSyncDevices.contains(deviceID)
    }

    func uninstallApp(deviceID: String, packageID: String) {
        executeADBCommand(arguments: ["-s", deviceID, "uninstall", packageID]) {
            [weak self] success, output, errorOutput in
            guard let self else { return }
            if success {
                // Refresh apps list after successful uninstall
                self.fetchApps(for: deviceID)
            } else {
                self.error.send(
                    "Failed to uninstall \(packageID): \(errorOutput ?? "Unknown error")")
            }
        }
    }

    func clearAppData(deviceID: String, packageID: String) {
        executeADBCommand(arguments: ["-s", deviceID, "shell", "pm", "clear", packageID]) {
            [weak self] success, output, errorOutput in
            guard let self else { return }
            if success {
                // Success usually returns "Success"
            } else {
                self.error.send(
                    "Failed to clear app data for \(packageID): \(errorOutput ?? "Unknown error")")
            }
        }
    }

    // MARK: - Install APK
    func installAPK(deviceID: String, apkPath: String) {
        executeADBCommand(arguments: ["-s", deviceID, "install", "-r", apkPath]) {
            [weak self] success, output, errorOutput in
            guard let self else { return }
            if success {
                self.error.send(nil)  // Clear any previous errors
                // Optionally refresh apps after install
                self.fetchApps(for: deviceID)
            } else {
                self.error.send(errorOutput ?? "Failed to install APK")
            }
        }
    }

    // MARK: - Disconnect Device
    func disconnectDevice(deviceID: String) {
        // Tell the connection layer this was a deliberate disconnect, so it does not
        // immediately race the device's remembered endpoints and undo the action.
        NotificationCenter.default.post(
            name: .adbIntentionalDisconnect,
            object: nil,
            userInfo: ["deviceID": deviceID])

        // Find all device IDs sharing the same serial number (e.g. IP + mDNS paths)
        let serial = lastPublishedDevices.first(where: { $0.id == deviceID })?.serialNumber
        let idsToDisconnect: [String]
        if let serial {
            idsToDisconnect = lastPublishedDevices
                .filter { $0.serialNumber == serial }
                .map { $0.id }
        } else {
            idsToDisconnect = [deviceID]
        }

        let group = DispatchGroup()
        for id in idsToDisconnect {
            group.enter()
            executeADBCommand(arguments: ["disconnect", id]) { _, _, _ in group.leave() }
        }
        group.notify(queue: .main) { [weak self] in
            self?.listDevices()
        }
    }

    func connectToHost(_ hostPort: String, completion: @escaping (Bool) -> Void) {
        // `adb connect` is how the connection coordinator races endpoints. Some ADB
        // versions exit 0 while printing a failure, so success needs a clean exit
        // status *and* no failure text in the output.
        executeADBCommand(arguments: ["connect", hostPort]) {
            [weak self] success, output, errorOutput in
            let combined = ((output ?? "") + "\n" + (errorOutput ?? "")).lowercased()
            let reportedFailure =
                combined.contains("failed to connect")
                || combined.contains("failed to authenticate")
                || combined.contains("cannot connect")
                || combined.contains("unable to connect")
            let connected = success && !reportedFailure
            if connected {
                self?.listDevices()
            }
            completion(connected)
        }
    }

    // MARK: - Quick Actions
    func reboot(deviceID: String, mode: RebootMode) {
        var args = ["-s", deviceID, "reboot"]
        if !mode.rawValue.isEmpty {
            args.append(mode.rawValue)
        }

        executeADBCommand(arguments: args) { [weak self] success, _, errorOutput in
            if !success {
                self?.error.send(errorOutput ?? "Failed to reboot device")
            }
        }
    }

    func toggleWiFi(deviceID: String, enable: Bool) {
        let state = enable ? "enable" : "disable"
        executeADBCommand(arguments: ["-s", deviceID, "shell", "svc", "wifi", state]) {
            [weak self] success, _, errorOutput in
            if !success {
                self?.error.send(errorOutput ?? "Failed to toggle Wi-Fi")
            }
        }
    }

    func toggleBluetooth(deviceID: String, enable: Bool) {
        let state = enable ? "enable" : "disable"
        executeADBCommand(arguments: ["-s", deviceID, "shell", "svc", "bluetooth", state]) {
            [weak self] success, _, errorOutput in
            if !success {
                self?.error.send(errorOutput ?? "Failed to toggle Bluetooth")
            }
        }
    }

    func toggleDarkMode(deviceID: String, enable: Bool) {
        let mode = enable ? "yes" : "no"
        executeADBCommand(arguments: ["-s", deviceID, "shell", "cmd", "uimode", "night", mode]) {
            [weak self] success, _, errorOutput in
            if !success {
                self?.error.send(errorOutput ?? "Failed to toggle Dark Mode")
            }
        }
    }

    func toggleAirplaneMode(deviceID: String, enable: Bool) {
        let value = enable ? "1" : "0"
        executeADBCommand(arguments: [
            "-s", deviceID, "shell", "settings", "put", "global", "airplane_mode_on", value,
        ]) { [weak self] success, _, errorOutput in
            if !success {
                self?.error.send(errorOutput ?? "Failed to toggle Airplane Mode")
            } else {
                // Broadcast intent is often needed for Airplane mode to take effect immediately
                self?.executeADBCommand(arguments: [
                    "-s", deviceID, "shell", "am", "broadcast", "-a",
                    "android.intent.action.AIRPLANE_MODE",
                ]) { _, _, _ in }
            }
        }
    }

    func toggleMobileData(deviceID: String, enable: Bool) {
        let value = enable ? "1" : "0"
        executeADBCommand(arguments: [
            "-s", deviceID, "shell", "settings", "put", "global", "mobile_data", value,
        ]) { [weak self] success, _, errorOutput in
            if !success {
                self?.error.send(errorOutput ?? "Failed to toggle Mobile Data")
            }
        }
    }

    func toggleLocation(deviceID: String, enable: Bool) {
        // 3 = High Accuracy, 0 = Off
        let value = enable ? "3" : "0"
        executeADBCommand(arguments: [
            "-s", deviceID, "shell", "settings", "put", "secure", "location_mode", value,
        ]) { [weak self] success, _, errorOutput in
            if !success {
                self?.error.send(errorOutput ?? "Failed to toggle Location")
            }
        }
    }

    func toggleDoNotDisturb(deviceID: String, enable: Bool) {
        let value = enable ? "1" : "0"
        executeADBCommand(arguments: [
            "-s", deviceID, "shell", "cmd", "settings", "put", "global", "zen_mode", value,
        ]) { [weak self] success, _, errorOutput in
            if !success {
                self?.error.send(errorOutput ?? "Failed to toggle Do Not Disturb")
            }
        }
    }

    func toggleAutoRotate(deviceID: String, enable: Bool) {
        // 0 = Disable Auto-Rotate (Portrait/Landscape locked), 1 = Enable Auto-Rotate
        // The user request says: "adb shell settings put system accelerometer_rotation 0 (Disable Auto-Rotate)"
        // So enable=true means accelerometer_rotation=1
        let value = enable ? "1" : "0"
        executeADBCommand(arguments: [
            "-s", deviceID, "shell", "settings", "put", "system", "accelerometer_rotation", value,
        ]) { [weak self] success, _, errorOutput in
            if !success {
                self?.error.send(errorOutput ?? "Failed to toggle Auto-Rotate")
            }
        }
    }

    func setRingerMode(deviceID: String, mode: RingerMode) {
        executeADBCommand(arguments: [
            "-s", deviceID, "shell", "cmd", "media_session", "set_volume_mode", mode.rawValue,
        ]) { [weak self] success, _, errorOutput in
            if !success {
                self?.error.send(errorOutput ?? "Failed to set Ringer Mode")
            }
        }
    }

    func toggleAdaptiveBrightness(deviceID: String, enable: Bool) {
        let value = enable ? "1" : "0"
        executeADBCommand(arguments: [
            "-s", deviceID, "shell", "settings", "put", "system", "screen_brightness_mode", value,
        ]) { [weak self] success, _, errorOutput in
            if !success {
                self?.error.send(errorOutput ?? "Failed to toggle Adaptive Brightness")
            }
        }
    }

    func fetchQuickActionsState(deviceID: String, completion: @escaping (QuickActionsState) -> Void)
    {
        // Construct a single command to fetch all states
        // We use echo to separate values for easier parsing
        let cmd = """
            echo "WIFI:$(settings get global wifi_on)";
            echo "BT:$(settings get global bluetooth_on)";
            echo "DARK:$(cmd uimode night)";
            echo "AIR:$(settings get global airplane_mode_on)";
            echo "DATA:$(settings get global mobile_data)";
            echo "LOC:$(settings get secure location_mode)";
            echo "DND:$(cmd settings get global zen_mode)";
            echo "ROT:$(settings get system accelerometer_rotation)";
            echo "BRI:$(settings get system screen_brightness_mode)";
            echo "RINGER:$(cmd media_session volume_mode_for_stream 2)"
            """

        executeADBCommand(arguments: ["-s", deviceID, "shell", cmd]) { success, output, _ in
            var state = QuickActionsState()
            guard success, let output = output else {
                completion(state)
                return
            }

            let lines = output.components(separatedBy: .newlines)
            for line in lines {
                if line.hasPrefix("WIFI:") {
                    state.isWifiEnabled = line.contains("1")
                } else if line.hasPrefix("BT:") {
                    state.isBluetoothEnabled = line.contains("1")
                } else if line.hasPrefix("DARK:") {
                    state.isDarkModeEnabled = line.contains("yes")
                } else if line.hasPrefix("AIR:") {
                    state.isAirplaneModeEnabled = line.contains("1")
                } else if line.hasPrefix("DATA:") {
                    state.isMobileDataEnabled = line.contains("1")
                } else if line.hasPrefix("LOC:") {
                    // 0 = Off, others (1, 2, 3) are On
                    if let val = Int(
                        line.replacingOccurrences(of: "LOC:", with: "").trimmingCharacters(
                            in: .whitespaces)), val > 0
                    {
                        state.isLocationEnabled = true
                    }
                } else if line.hasPrefix("DND:") {
                    // zen_mode: 0 = Off, 1+ = On
                    if let val = Int(
                        line.replacingOccurrences(of: "DND:zen_mode =", with: "")
                            .trimmingCharacters(in: .whitespaces)), val > 0
                    {
                        state.isDoNotDisturbEnabled = true
                    } else if line.contains("1") || line.contains("2") || line.contains("3") {
                        // Fallback parsing if format differs
                        state.isDoNotDisturbEnabled = true
                    }
                } else if line.hasPrefix("ROT:") {
                    // accelerometer_rotation: 0 = Locked (Portrait/Landscape), 1 = Auto-Rotate
                    state.isAutoRotateEnabled = line.contains("1")
                } else if line.hasPrefix("BRI:") {
                    state.isAdaptiveBrightnessEnabled = line.contains("1")
                }
                // Ringer mode is tricky to get via simple command across versions.
                // We'll skip it for now or default to normal, as `mode_ringer` is unreliable.
            }

            completion(state)
        }
    }

    // MARK: - File Management
    func listFiles(
        for deviceID: String, at path: String,
        completion: @escaping (Result<[AndroidFile], Error>) -> Void
    ) {
        // ls -la: Permissions, Links, Owner, Group, Size, Date, Name
        let targetPath = path.hasSuffix("/") ? path : "\(path)/"
        executeADBCommand(arguments: ["-s", deviceID, "shell", "ls", "-la", targetPath]) {
            success, output, errorOutput in
            if success, let output = output {
                let files = self.parseFiles(output, at: path)
                completion(.success(files))
            } else {
                let error = NSError(
                    domain: "ADBService", code: 2,
                    userInfo: [NSLocalizedDescriptionKey: errorOutput ?? "Failed to list files"])
                completion(.failure(error))
            }
        }
    }

    private func parseFiles(_ output: String, at parentPath: String) -> [AndroidFile] {
        var files: [AndroidFile] = []

        // Multiple patterns to handle different ls output formats
        // 1. Standard Toybox: drwxrwx--x 13 root sdcard_rw 4096 2026-04-12 17:00 name
        // 2. Toolbox/Busybox: drwxrwx--x root sdcard_rw 4096 Apr 12 17:00 name
        // 3. Simple: drwxrwx--x 4096 Apr 12 17:00 name
        let patterns = [
            #"^([a-zA-Z-]{10,11})\s+\d+\s+\S+\s+\S+\s+(\d+)\s+(\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2})\s+(.+)$"#,
            #"^([a-zA-Z-]{10,11})\s+\S+\s+\S+\s+(\d+)\s+([A-Z][a-z]{2}\s+\d+\s+[\d:]{4,5})\s+(.+)$"#,
            #"^([a-zA-Z-]{10,11})\s+(\d+)\s+([A-Z][a-z]{2}\s+\d+\s+[\d:]{4,5})\s+(.+)$"#,
        ]

        let regexes = patterns.compactMap {
            try? NSRegularExpression(pattern: $0, options: .anchorsMatchLines)
        }
        let lines = output.components(separatedBy: .newlines)

        for line in lines {
            let nsLine = line.trimmingCharacters(in: .whitespacesAndNewlines) as NSString
            if nsLine.length == 0 || nsLine.hasPrefix("total") { continue }

            var matchFound = false
            for regex in regexes {
                let matches = regex.matches(
                    in: nsLine as String, options: [],
                    range: NSRange(location: 0, length: nsLine.length))
                guard let match = matches.first else { continue }

                if match.numberOfRanges >= 4 {
                    let perms = nsLine.substring(with: match.range(at: 1))
                    let sizeStr = nsLine.substring(with: match.range(at: 2))
                    let dateStr = nsLine.substring(with: match.range(at: 3))
                    var name = nsLine.substring(with: match.range(at: match.numberOfRanges - 1))

                    if let arrowRange = name.range(of: " -> ") {
                        name = String(name[..<arrowRange.lowerBound])
                    }

                    if name == "./" || name == "../" || name == "." || name == ".." {
                        matchFound = true
                        continue
                    }

                    let isDirectory =
                        perms.hasPrefix("d") || perms.hasPrefix("l") || name.hasSuffix("/")
                    if name.hasSuffix("/") {
                        name.removeLast()
                    }

                    let size = Int64(sizeStr) ?? 0
                    let fullPath =
                        parentPath.hasSuffix("/") ? "\(parentPath)\(name)" : "\(parentPath)/\(name)"

                    let file = AndroidFile(
                        name: name,
                        path: fullPath,
                        size: size,
                        modificationDate: dateStr,
                        isDirectory: isDirectory,
                        permissions: perms
                    )
                    files.append(file)
                    matchFound = true
                    break
                }
            }

            // Fallback for very simple ls if everything else fails
            if !matchFound {
                let parts = nsLine.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
                if parts.count >= 1 {
                    let namePart = parts.last!
                    if namePart != "." && namePart != ".." && namePart != "./" && namePart != "../"
                    {
                        let isDirectory =
                            nsLine.hasPrefix("d") || namePart.hasSuffix("/")
                            || nsLine.hasPrefix("l")
                        var name = namePart
                        if let arrowIndex = parts.firstIndex(of: "->"), arrowIndex > 0 {
                            name = parts[arrowIndex - 1]
                        }
                        if name.hasSuffix("/") { name.removeLast() }

                        // Only add if it doesn't look like a metadata line
                        if !name.contains(":") && !name.hasPrefix("d") {
                            let fullPath =
                                parentPath.hasSuffix("/")
                                ? "\(parentPath)\(name)" : "\(parentPath)/\(name)"
                            files.append(
                                AndroidFile(
                                    name: name,
                                    path: fullPath,
                                    size: 0,
                                    modificationDate: nil,
                                    isDirectory: isDirectory,
                                    permissions: isDirectory ? "drwxr-xr-x" : "-rw-r--r--"
                                ))
                        }
                    }
                }
            }
        }
        return files.sorted {
            if $0.isDirectory != $1.isDirectory {
                return $0.isDirectory
            }
            return $0.name.lowercased() < $1.name.lowercased()
        }
    }

    func pushFile(
        deviceID: String, localPath: String, remotePath: String,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        executeADBCommand(arguments: ["-s", deviceID, "push", localPath, remotePath]) {
            success, _, errorOutput in
            if success {
                completion(.success(()))
            } else {
                let error = NSError(
                    domain: "ADBService", code: 3,
                    userInfo: [NSLocalizedDescriptionKey: errorOutput ?? "Failed to push file"])
                completion(.failure(error))
            }
        }
    }

    func pullFile(
        deviceID: String, remotePath: String, localPath: String,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        executeADBCommand(arguments: ["-s", deviceID, "pull", remotePath, localPath]) {
            success, _, errorOutput in
            if success {
                completion(.success(()))
            } else {
                let error = NSError(
                    domain: "ADBService", code: 4,
                    userInfo: [NSLocalizedDescriptionKey: errorOutput ?? "Failed to pull file"])
                completion(.failure(error))
            }
        }
    }

    func deleteFile(
        deviceID: String, path: String, completion: @escaping (Result<Void, Error>) -> Void
    ) {
        executeADBCommand(arguments: ["-s", deviceID, "shell", "rm", "-rf", path]) {
            success, _, errorOutput in
            if success {
                completion(.success(()))
            } else {
                let error = NSError(
                    domain: "ADBService", code: 5,
                    userInfo: [NSLocalizedDescriptionKey: errorOutput ?? "Failed to delete file"])
                completion(.failure(error))
            }
        }
    }

    func createDirectory(
        deviceID: String, path: String, completion: @escaping (Result<Void, Error>) -> Void
    ) {
        executeADBCommand(arguments: ["-s", deviceID, "shell", "mkdir", "-p", path]) {
            success, _, errorOutput in
            if success {
                completion(.success(()))
            } else {
                let error = NSError(
                    domain: "ADBService", code: 6,
                    userInfo: [
                        NSLocalizedDescriptionKey: errorOutput ?? "Failed to create directory"
                    ])
                completion(.failure(error))
            }
        }
    }
}
