//
//  MenuViewModel.swift
//  AndroLaunch
//
//  Created by Aman Raj on 21/4/25.
//

import Combine
import SwiftUI
import UserNotifications

final class MenuViewModel: ObservableObject {
    @Published var devices: [AndroidDevice] = []
    @Published var deviceApps: [String: [AndroidApp]] = [:]  // Apps per device ID
    @Published var error: String? = nil
    @Published var isLoading: Bool = false
    @Published var isLoadingApps: Bool = false
    @Published var currentDeviceID: String? = nil
    @Published var previousDevices: [PreviousDevice] = []
    @Published var connectingDeviceID: String? = nil

    internal let repository: any DeviceRepositoryProtocol
    internal let shellCommandManager = ShellCommandManager.shared
    private var cancellables = Set<AnyCancellable>()

    init(deviceRepository: any DeviceRepositoryProtocol) {
        self.repository = deviceRepository
        setupObservers()
    }

    private func setupObservers() {
        repository.devicesPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] devices in
                self?.devices = devices
                // Clear connecting state if the device is now connected
                if let connectingID = self?.connectingDeviceID,
                    devices.contains(where: { $0.serialNumber == connectingID })
                {
                    self?.connectingDeviceID = nil
                }
            }
            .store(in: &cancellables)

        repository.appsPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] apps in
                guard let self = self, let deviceID = self.currentDeviceID else { return }
                // Store apps for the current device
                self.deviceApps[deviceID] = apps
            }
            .store(in: &cancellables)

        repository.errorPublisher
            .receive(on: DispatchQueue.main)
            .assign(to: &$error)

        repository.isLoadingPublisher
            .receive(on: DispatchQueue.main)
            .assign(to: &$isLoading)

        repository.isLoadingAppsPublisher
            .receive(on: DispatchQueue.main)
            .assign(to: &$isLoadingApps)

        repository.previousDevicesPublisher
            .receive(on: DispatchQueue.main)
            .assign(to: &$previousDevices)

        // Observe shell command changes
        shellCommandManager.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
    }

    func refresh() { repository.refreshDevices() }
    func fetchApps(for deviceID: String) {
        currentDeviceID = deviceID
        repository.fetchApps(for: deviceID)
    }
    func forceRefreshApps(for deviceID: String) {
        currentDeviceID = deviceID
        repository.forceRefreshApps(for: deviceID)
    }
    func launchApp(packageID: String, deviceID: String, appName: String) {
        repository.launchApp(packageID: packageID, deviceID: deviceID, appName: appName)
    }
    func mirrorDevice(deviceID: String) {
        // Native adapter path: repository preserves the per-device quality
        // preset and ADBService presents through the in-process engine.
        repository.mirrorDevice(deviceID: deviceID)
    }
    func launchCamera(deviceID: String, facing: CameraFacing) {
        repository.launchCamera(deviceID: deviceID, facing: facing)
    }
    func disconnectDevice(deviceID: String) { repository.disconnectDevice(deviceID: deviceID) }

    func connectToPreviousDevice(_ device: PreviousDevice) {
        connectingDeviceID = device.serialNumber
        repository.connectToPreviousDevice(device)
        // Clear connecting state after a timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            if self?.connectingDeviceID == device.serialNumber {
                self?.connectingDeviceID = nil
            }
        }
    }

    func removePreviousDevice(serialNumber: String) {
        repository.removePreviousDevice(serialNumber: serialNumber)
    }
    func installAPK(deviceID: String, apkPath: String) {
        repository.installAPK(deviceID: deviceID, apkPath: apkPath)
    }
    func uninstallApp(deviceID: String, packageID: String) {
        repository.uninstallApp(deviceID: deviceID, packageID: packageID)
    }

    func toggleAudio(for deviceID: String) {
        repository.toggleAudio(for: deviceID)
        objectWillChange.send()  // Notify UI of change
    }

    func isAudioEnabled(for deviceID: String) -> Bool {
        return repository.isAudioEnabled(for: deviceID)
    }

    func toggleClipboard(for deviceID: String) {
        repository.toggleClipboard(for: deviceID)
        objectWillChange.send()
    }

    func isClipboardEnabled(for deviceID: String) -> Bool {
        return repository.isClipboardEnabled(for: deviceID)
    }

    func setResolution(for deviceID: String, resolution: Int) {
        repository.setResolution(for: deviceID, resolution: resolution)
        objectWillChange.send()
    }

    func getResolution(for deviceID: String) -> Int {
        return repository.getResolution(for: deviceID)
    }

    func setMaxSize(for deviceID: String, size: Int) {
        repository.setMaxSize(for: deviceID, size: size)
        objectWillChange.send()
    }

    func getMaxSize(for deviceID: String) -> Int {
        return repository.getMaxSize(for: deviceID)
    }

    // FPS
    func setMaxFPS(for deviceID: String, fps: Int) {
        repository.setMaxFPS(for: deviceID, fps: fps)
        objectWillChange.send()
    }

    func getMaxFPS(for deviceID: String) -> Int {
        return repository.getMaxFPS(for: deviceID)
    }

    // Bit Rate
    func setBitRate(for deviceID: String, bitRate: Int) {
        repository.setBitRate(for: deviceID, bitRate: bitRate)
        objectWillChange.send()
    }

    func getBitRate(for deviceID: String) -> Int {
        return repository.getBitRate(for: deviceID)
    }

    // Orientation
    func setOrientation(for deviceID: String, orientation: String) {
        repository.setOrientation(for: deviceID, orientation: orientation)
        objectWillChange.send()
    }

    func getOrientation(for deviceID: String) -> String {
        return repository.getOrientation(for: deviceID)
    }

    func isCaptureOrientationEnabled(for deviceID: String) -> Bool {
        return repository.isCaptureOrientationEnabled(for: deviceID)
    }

    func toggleCaptureOrientation(for deviceID: String) {
        repository.toggleCaptureOrientation(for: deviceID)
        objectWillChange.send()
    }

    // Borderless
    func toggleBorderless(for deviceID: String) {
        repository.toggleBorderless(for: deviceID)
        objectWillChange.send()
    }

    func isBorderlessEnabled(for deviceID: String) -> Bool {
        return repository.isBorderlessEnabled(for: deviceID)
    }

    // Flex Display
    func toggleFlexDisplay(for deviceID: String) {
        repository.toggleFlexDisplay(for: deviceID)
        objectWillChange.send()
    }

    func isFlexDisplayEnabled(for deviceID: String) -> Bool {
        return repository.isFlexDisplayEnabled(for: deviceID)
    }

    // MARK: - Camera
    func setCameraFacing(for deviceID: String, facing: String) {
        repository.setCameraFacing(for: deviceID, facing: facing)
        objectWillChange.send()
    }

    func getCameraFacing(for deviceID: String) -> String {
        return repository.getCameraFacing(for: deviceID)
    }

    func setCameraFPS(for deviceID: String, fps: Int) {
        repository.setCameraFPS(for: deviceID, fps: fps)
        objectWillChange.send()
    }

    func getCameraFPS(for deviceID: String) -> Int {
        return repository.getCameraFPS(for: deviceID)
    }

    func setCameraSize(for deviceID: String, size: Int) {
        repository.setCameraSize(for: deviceID, size: size)
        objectWillChange.send()
    }

    func getCameraSize(for deviceID: String) -> Int {
        return repository.getCameraSize(for: deviceID)
    }

    func setCameraAR(for deviceID: String, ar: String) {
        repository.setCameraAR(for: deviceID, ar: ar)
        objectWillChange.send()
    }

    func getCameraAR(for deviceID: String) -> String {
        return repository.getCameraAR(for: deviceID)
    }

    func mirrorCamera(deviceID: String) {
        repository.mirrorCamera(deviceID: deviceID)
    }


    // MARK: - Quick Actions
    @Published var quickActionsStates: [String: QuickActionsState] = [:]

    func fetchQuickActionsState(for deviceID: String) {
        repository.fetchQuickActionsState(deviceID: deviceID) { [weak self] state in
            DispatchQueue.main.async {
                self?.quickActionsStates[deviceID] = state
            }
        }
    }

    func reboot(deviceID: String, mode: RebootMode) {
        repository.reboot(deviceID: deviceID, mode: mode)
    }

    func toggleWifi(for deviceID: String) {
        let currentState = quickActionsStates[deviceID]?.isWifiEnabled ?? false
        repository.toggleWiFi(deviceID: deviceID, enable: !currentState)
        if var state = quickActionsStates[deviceID] {
            state.isWifiEnabled.toggle()
            quickActionsStates[deviceID] = state
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.fetchQuickActionsState(for: deviceID)
        }
    }

    func toggleBluetooth(for deviceID: String) {
        let currentState = quickActionsStates[deviceID]?.isBluetoothEnabled ?? false
        repository.toggleBluetooth(deviceID: deviceID, enable: !currentState)
        if var state = quickActionsStates[deviceID] {
            state.isBluetoothEnabled.toggle()
            quickActionsStates[deviceID] = state
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.fetchQuickActionsState(for: deviceID)
        }
    }

    func toggleDarkMode(for deviceID: String) {
        let currentState = quickActionsStates[deviceID]?.isDarkModeEnabled ?? false
        repository.toggleDarkMode(deviceID: deviceID, enable: !currentState)
        if var state = quickActionsStates[deviceID] {
            state.isDarkModeEnabled.toggle()
            quickActionsStates[deviceID] = state
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.fetchQuickActionsState(for: deviceID)
        }
    }

    func toggleAirplaneMode(for deviceID: String) {
        let currentState = quickActionsStates[deviceID]?.isAirplaneModeEnabled ?? false
        repository.toggleAirplaneMode(deviceID: deviceID, enable: !currentState)
        if var state = quickActionsStates[deviceID] {
            state.isAirplaneModeEnabled.toggle()
            quickActionsStates[deviceID] = state
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.fetchQuickActionsState(for: deviceID)
        }
    }

    func toggleMobileData(for deviceID: String) {
        let currentState = quickActionsStates[deviceID]?.isMobileDataEnabled ?? false
        repository.toggleMobileData(deviceID: deviceID, enable: !currentState)
        if var state = quickActionsStates[deviceID] {
            state.isMobileDataEnabled.toggle()
            quickActionsStates[deviceID] = state
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.fetchQuickActionsState(for: deviceID)
        }
    }

    func toggleLocation(for deviceID: String) {
        let currentState = quickActionsStates[deviceID]?.isLocationEnabled ?? false
        repository.toggleLocation(deviceID: deviceID, enable: !currentState)
        if var state = quickActionsStates[deviceID] {
            state.isLocationEnabled.toggle()
            quickActionsStates[deviceID] = state
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.fetchQuickActionsState(for: deviceID)
        }
    }

    func toggleDoNotDisturb(for deviceID: String) {
        let currentState = quickActionsStates[deviceID]?.isDoNotDisturbEnabled ?? false
        repository.toggleDoNotDisturb(deviceID: deviceID, enable: !currentState)
        if var state = quickActionsStates[deviceID] {
            state.isDoNotDisturbEnabled.toggle()
            quickActionsStates[deviceID] = state
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.fetchQuickActionsState(for: deviceID)
        }
    }

    func toggleAutoRotate(for deviceID: String) {
        let currentState = quickActionsStates[deviceID]?.isAutoRotateEnabled ?? false
        repository.toggleAutoRotate(deviceID: deviceID, enable: !currentState)
        if var state = quickActionsStates[deviceID] {
            state.isAutoRotateEnabled.toggle()
            quickActionsStates[deviceID] = state
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.fetchQuickActionsState(for: deviceID)
        }
    }

    func toggleAdaptiveBrightness(for deviceID: String) {
        let currentState = quickActionsStates[deviceID]?.isAdaptiveBrightnessEnabled ?? false
        repository.toggleAdaptiveBrightness(deviceID: deviceID, enable: !currentState)
        if var state = quickActionsStates[deviceID] {
            state.isAdaptiveBrightnessEnabled.toggle()
            quickActionsStates[deviceID] = state
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.fetchQuickActionsState(for: deviceID)
        }
    }

    // MARK: - Shell Commands
    // MARK: - Shell Commands
    func getGlobalShellCommands() -> [ShellCommand] {
        return shellCommandManager.getAllCommands()
    }

    func saveShellCommand(_ command: ShellCommand) {
        shellCommandManager.saveCommand(command)
    }

    func deleteShellCommand(id: UUID) {
        shellCommandManager.deleteCommand(id: id)
    }

    func runBackgroundShellCommand(_ command: String, for deviceID: String) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            do {
                let result = try AdbBridge.shared.shellOutputSynchronously(
                    serial: deviceID, command: command, timeout: 60)
                let output = result.combinedText
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                DispatchQueue.main.async {
                    self.sendNotification(
                        title: "Command Executed (\(deviceID))",
                        body: output.isEmpty ? "Done." : output)
                }
            } catch {
                DispatchQueue.main.async {
                    self.sendNotification(
                        title: "Command Failed (\(deviceID))",
                        body: error.localizedDescription)
                }
            }
        }
    }
    /// Runs a saved host command. Commands starting with `adb` run through
    /// the in-process adb library (`AdbBridge`); any other command is a
    /// genuine macOS command and runs in `/bin/bash` as before. No `adb`
    /// executable is ever spawned.
    func runHostShellCommand(_ command: String, for deviceID: String? = nil) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            sendNotification(title: "Host Command Failed", body: "The command is empty.")
            return
        }

        let tokens = Self.shellWords(trimmed)
        if let first = tokens.first, first == "adb" || first.hasSuffix("/adb") {
            runNativeADBCommand(tokens: tokens, deviceID: deviceID)
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            let process = Process()
            process.launchPath = "/bin/bash"
            process.arguments = ["-c", trimmed]

            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe

            do {
                try process.run()
                process.waitUntilExit()

                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                if let output = String(data: data, encoding: .utf8) {
                    print("Host Command Output: \(output)")
                    DispatchQueue.main.async {
                        self.sendNotification(title: "Host Command Executed", body: output)
                    }
                }
            } catch {
                print("Failed to run host command: \(error)")
                DispatchQueue.main.async {
                    self.sendNotification(
                        title: "Host Command Failed", body: error.localizedDescription)
                }
            }
        }
    }

    /// Executes one `adb …` command line through `AdbBridge`, matching the
    /// argument shapes `ADBService.executeADBCommand` routes natively. A
    /// `-s <serial>` in the command wins over `deviceID`; device-scoped
    /// verbs fall back to `deviceID` when the command names no serial.
    private func runNativeADBCommand(tokens: [String], deviceID: String?) {
        var args = Array(tokens.dropFirst())
        var serial = deviceID
        if args.first == "-s", args.count >= 2 {
            serial = args[1]
            args = Array(args.dropFirst(2))
        }
        guard let verb = args.first else {
            failNativeADB(serial: serial, body: "No adb subcommand was given.")
            return
        }
        let rest = Array(args.dropFirst())
        let bridge = AdbBridge.shared

        func requireSerial() -> String? { serial }

        switch verb {
        case "shell":
            guard let device = requireSerial() else {
                failNativeADB(serial: serial, body: "This command needs a connected device.")
                return
            }
            let shellCommand = rest.joined(separator: " ")
            guard !shellCommand.isEmpty else {
                failNativeADB(serial: serial, body: "`adb shell` needs a command.")
                return
            }
            bridge.shell(serial: device, command: shellCommand) { result in
                self.doneNativeADB(result, serial: device)
            }

        case "logcat":
            guard let device = requireSerial() else {
                failNativeADB(serial: serial, body: "This command needs a connected device.")
                return
            }
            let logcat = "logcat" + (rest.isEmpty ? "" : " " + rest.joined(separator: " "))
            bridge.shell(serial: device, command: logcat) { result in
                self.doneNativeADB(result, serial: device)
            }

        case "install":
            guard let device = requireSerial() else {
                failNativeADB(serial: serial, body: "This command needs a connected device.")
                return
            }
            guard let apk = rest.last, apk.hasSuffix(".apk") else {
                failNativeADB(serial: serial, body: "Install needs a .apk path.")
                return
            }
            bridge.install(serial: device, apkPath: apk) { result in
                self.doneNativeADB(result, serial: device, successBody: "Success")
            }

        case "push":
            guard let device = requireSerial() else {
                failNativeADB(serial: serial, body: "This command needs a connected device.")
                return
            }
            guard rest.count >= 2 else {
                failNativeADB(serial: serial, body: "`adb push` needs <local> <remote>.")
                return
            }
            bridge.push(serial: device, local: rest[0], remote: rest[1]) { result in
                self.doneNativeADB(result, serial: device)
            }

        case "pull":
            guard let device = requireSerial() else {
                failNativeADB(serial: serial, body: "This command needs a connected device.")
                return
            }
            guard rest.count >= 2 else {
                failNativeADB(serial: serial, body: "`adb pull` needs <remote> <local>.")
                return
            }
            bridge.pull(serial: device, remote: rest[0], local: rest[1]) { result in
                self.doneNativeADB(result, serial: device)
            }

        case "uninstall":
            guard let device = requireSerial() else {
                failNativeADB(serial: serial, body: "This command needs a connected device.")
                return
            }
            guard let package = rest.first else {
                failNativeADB(serial: serial, body: "`adb uninstall` needs a package.")
                return
            }
            bridge.shell(serial: device, command: "pm uninstall \(package)") { result in
                self.doneNativeADB(result, serial: device)
            }

        case "reboot":
            guard let device = requireSerial() else {
                failNativeADB(serial: serial, body: "This command needs a connected device.")
                return
            }
            let mode = rest.joined(separator: " ")
            bridge.shell(serial: device, command: mode.isEmpty ? "reboot" : "reboot \(mode)") {
                result in
                self.doneNativeADB(result, serial: device)
            }

        case "devices":
            bridge.devices { result in self.doneNativeADB(result, serial: serial) }

        case "connect":
            guard let target = rest.first else {
                failNativeADB(serial: serial, body: "`adb connect` needs an address.")
                return
            }
            bridge.hostCommand("connect:\(target)") { result in
                self.doneNativeADB(result, serial: serial)
            }

        case "disconnect":
            bridge.hostCommand("disconnect:\(rest.first ?? "")") { result in
                self.doneNativeADB(result, serial: serial)
            }

        case "pair":
            guard rest.count >= 2 else {
                failNativeADB(serial: serial, body: "`adb pair` needs <address> <code>.")
                return
            }
            bridge.hostCommand("pair:\(rest[1]):\(rest[0])") { result in
                self.doneNativeADB(result, serial: serial)
            }

        case "start-server":
            bridge.start { result in
                switch result {
                case .success:
                    self.doneNativeADB(.success(""), serial: serial)
                case .failure(let error):
                    self.failNativeADB(serial: serial, body: error.localizedDescription)
                }
            }

        case "kill-server":
            // The in-process server is owned by the app; report success
            // without tearing it down (mirrors ADBService).
            DispatchQueue.main.async {
                self.sendNotification(
                    title: "Command Executed (\(serial ?? "adb"))",
                    body: "The embedded adb server keeps running in native mode.")
            }

        case "forward":
            guard let device = requireSerial() else {
                failNativeADB(serial: serial, body: "This command needs a connected device.")
                return
            }
            if rest.first == "--remove" {
                guard rest.count >= 2 else {
                    failNativeADB(serial: serial, body: "`adb forward --remove` needs <local>.")
                    return
                }
                bridge.forwardRemove(serial: device, local: rest[1]) { result in
                    self.doneNativeADB(result, serial: device)
                }
            } else {
                guard rest.count >= 2 else {
                    failNativeADB(serial: serial, body: "`adb forward` needs <local> <remote>.")
                    return
                }
                bridge.forward(serial: device, local: rest[0], remote: rest[1]) { result in
                    self.doneNativeADB(result, serial: device)
                }
            }

        case "reverse":
            guard let device = requireSerial() else {
                failNativeADB(serial: serial, body: "This command needs a connected device.")
                return
            }
            if rest.first == "--remove" {
                guard rest.count >= 2 else {
                    failNativeADB(serial: serial, body: "`adb reverse --remove` needs <remote>.")
                    return
                }
                bridge.reverseRemove(serial: device, remote: rest[1]) { result in
                    self.doneNativeADB(result, serial: device)
                }
            } else {
                guard rest.count >= 2 else {
                    failNativeADB(serial: serial, body: "`adb reverse` needs <remote> <local>.")
                    return
                }
                bridge.reverse(serial: device, remote: rest[0], local: rest[1]) { result in
                    self.doneNativeADB(result, serial: device)
                }
            }

        case "mdns":
            bridge.hostCommand("mdns:" + rest.joined(separator: ":")) { result in
                self.doneNativeADB(result, serial: serial)
            }

        default:
            failNativeADB(
                serial: serial,
                body:
                    "Unsupported in native mode: `adb \(verb)`. "
                    + "No adb executable fallback is available.")
        }
    }

    private func doneNativeADB(
        _ result: Result<String, AdbBridge.BridgeError>, serial: String?,
        successBody: String? = nil
    ) {
        switch result {
        case .success(let output):
            let body = (successBody ?? output).trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async {
                self.sendNotification(
                    title: "Command Executed (\(serial ?? "adb"))",
                    body: body.isEmpty ? "Done." : body)
            }
        case .failure(let error):
            failNativeADB(serial: serial, body: error.localizedDescription)
        }
    }

    private func doneNativeADB(
        _ result: Result<Void, AdbBridge.BridgeError>, serial: String?,
        successBody: String? = nil
    ) {
        switch result {
        case .success:
            let body = (successBody ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async {
                self.sendNotification(
                    title: "Command Executed (\(serial ?? "adb"))",
                    body: body.isEmpty ? "Done." : body)
            }
        case .failure(let error):
            failNativeADB(serial: serial, body: error.localizedDescription)
        }
    }

    private func failNativeADB(serial: String?, body: String) {
        DispatchQueue.main.async {
            self.sendNotification(title: "Command Failed (\(serial ?? "adb"))", body: body)
        }
    }

    /// Splits one command line into words, honouring single/double quotes and
    /// backslash escapes, so `adb shell dumpsys …` and quoted paths survive.
    private static func shellWords(_ string: String) -> [String] {
        var words: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaped = false
        var hasWord = false
        for character in string {
            if escaped {
                current.append(character)
                hasWord = true
                escaped = false
                continue
            }
            if character == "\\", !inSingle {
                escaped = true
                hasWord = true
                continue
            }
            if character == "'", !inDouble {
                inSingle.toggle()
                hasWord = true
                continue
            }
            if character == "\"", !inSingle {
                inDouble.toggle()
                hasWord = true
                continue
            }
            if character.isWhitespace, !inSingle, !inDouble {
                if hasWord {
                    words.append(current)
                    current = ""
                    hasWord = false
                }
                continue
            }
            current.append(character)
            hasWord = true
        }
        if escaped {
            current.append("\\")
        }
        if hasWord {
            words.append(current)
        }
        return words
    }

    func sendNotification(title: String, body: String) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) {
            granted, _ in
            guard granted else { return }

            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default

            let request = UNNotificationRequest(
                identifier: UUID().uuidString, content: content, trigger: nil)
            UNUserNotificationCenter.current().add(request)
        }
    }

    // MARK: - Import / Export

    func exportCommands() {
        let commands = getGlobalShellCommands()
        guard !commands.isEmpty else { return }

        let savePanel = NSSavePanel()
        savePanel.title = "Export Shell Commands"
        savePanel.nameFieldStringValue = "androlaunch_commands.json"
        savePanel.allowedContentTypes = [.json]
        savePanel.canCreateDirectories = true

        savePanel.begin { response in
            if response == .OK, let url = savePanel.url {
                do {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = .prettyPrinted
                    let data = try encoder.encode(commands)
                    try data.write(to: url)
                } catch {
                    print("Failed to export commands: \(error)")
                }
            }
        }
    }

    func importCommands() {
        let openPanel = NSOpenPanel()
        openPanel.title = "Import Shell Commands"
        openPanel.allowedContentTypes = [.json]
        openPanel.allowsMultipleSelection = false
        openPanel.canChooseDirectories = false

        openPanel.begin { [weak self] response in
            if response == .OK, let url = openPanel.url {
                do {
                    let data = try Data(contentsOf: url)
                    let commands = try JSONDecoder().decode([ShellCommand].self, from: data)

                    // Import commands (Append/Merge)
                    for command in commands {
                        // We generate a new ID to avoid conflict if importing same file?
                        // Or keep ID to update?
                        // User requested simple import. Let's keep ID to allow updating existing,
                        // or we can generate new IDs to allow duplicates.
                        // Given the user might edit json, let's keep it simple: Just save.
                        // If ID exists it updates, if not it acts as new.
                        self?.saveShellCommand(command)
                    }
                } catch {
                    print("Failed to import commands: \(error)")
                }
            }
        }
    }
}
