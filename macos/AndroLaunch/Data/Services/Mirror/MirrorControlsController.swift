//
//  MirrorControlsController.swift
//  AndroLaunch
//
//  Floating mirror controls: audio forwarding, always-on-top, screen-off,
//  clipboard, screenshot, recording, keyboard mode, frame toggle and navigation.
//
//  Every action is real: option changes restart the scrcpy mirror with the new
//  flags (the panel says so), screenshots come from `adb exec-out screencap`,
//  recording is Android's own `screenrecord` pulled to ~/Movies, and navigation
//  sends `input keyevent` codes. No capability is simulated.
//

import AppKit
import Combine
import Foundation

enum MirrorControlsError: LocalizedError {
    case adbUnavailable
    case noDevice
    case deviceOffline(String)
    case desktopUnavailable
    case moviesUnavailable
    case invalidScreenshot(String)
    case screenshotFailed(String)
    case recordingFailed(String)
    case recordingPullFailed(String)

    var errorDescription: String? {
        switch self {
        case .adbUnavailable:
            return "ADB isn't available. Install Android Platform Tools and try again."
        case .noDevice:
            return "Select a phone before using mirror controls."
        case .deviceOffline(let name):
            return "\(name) is offline. Reconnect it and try again."
        case .desktopUnavailable:
            return "The Desktop folder isn't available, so the screenshot couldn't be saved."
        case .moviesUnavailable:
            return "The Movies folder isn't available, so the recording couldn't be saved."
        case .invalidScreenshot(let detail):
            return "The screenshot wasn't a valid PNG. \(detail)"
        case .screenshotFailed(let detail):
            return "The screenshot failed: \(detail)"
        case .recordingFailed(let detail):
            return "Screen recording failed: \(detail)"
        case .recordingPullFailed(let detail):
            return "The recording finished on the phone but couldn't be pulled to this Mac. \(detail)"
        }
    }
}

/// The result of a successful screenshot capture.
struct MirrorCaptureOutcome {
    let url: URL
    let copiedToClipboard: Bool
    let warning: String?
}

final class MirrorControlsController: ObservableObject {
    static let shared = MirrorControlsController()

    // MARK: - Published state

    @Published private(set) var isPresented = false
    @Published private(set) var deviceID: String?
    @Published private(set) var deviceName = "No device"
    @Published private(set) var isDeviceConnected = false
    @Published private(set) var options = MirrorOptions.default
    /// Options per ADB device id, so switching devices does not lose switches.
    @Published private(set) var optionsByDevice: [String: MirrorOptions] = [:]
    @Published private(set) var isMirroring = false
    @Published private(set) var recordingStartedAt: Date?
    @Published private(set) var isSavingRecording = false
    @Published private(set) var lastCapturePath: String?
    @Published private(set) var statusMessage: String?
    @Published private(set) var lastError: String?
    @Published private(set) var isApplying = false

    // MARK: - Dependencies

    private let adb: ADBService
    private let repository: any DeviceRepositoryProtocol
    private let preferences = DeviceScopedPreferences.shared
    private var cancellables = Set<AnyCancellable>()
    private var panel: MirrorControlsPanelWindowController?

    // MARK: - Recording state

    private var recordingOperation: AdbBridge.Operation?
    private var recordingRemotePath: String?
    private var recordingDeviceID: String?
    private var isFinalizingRecording = false

    // MARK: - Debounced restart

    private var applyWorkItem: DispatchWorkItem?

    // MARK: - Lifecycle

    init(
        adb: ADBService = DependencyContainer.shared.adb,
        deviceRepository: any DeviceRepositoryProtocol = DependencyContainer.shared.deviceRepository
    ) {
        self.adb = adb
        self.repository = deviceRepository
        bind()
    }

    private func bind() {
        adb.mirrorSessionEvents
            .receive(on: DispatchQueue.main)
            .sink { [weak self] event in
                guard let self else { return }
                switch event {
                case .started(let snapshot):
                    guard snapshot.deviceID == self.deviceID else { return }
                    self.isMirroring = true
                    self.options = snapshot.options
                    self.options.recording = self.recordingStartedAt != nil
                    self.publishOptions()
                    if self.statusMessage == nil || self.statusMessage?.hasPrefix("Restarting") == true
                        || self.statusMessage?.hasPrefix("Starting") == true
                    {
                        self.statusMessage = "Mirror running with the selected options."
                    }
                case .stopped(let stoppedID):
                    guard stoppedID == self.deviceID else { return }
                    self.isMirroring = false
                    self.statusMessage = "Mirror stopped."
                case .failed(let failedID, let message):
                    guard failedID == self.deviceID else { return }
                    self.isMirroring = false
                    self.lastError = message
                }
            }
            .store(in: &cancellables)

        repository.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshDeviceState() }
            .store(in: &cancellables)
    }

    // MARK: - Presentation

    /// Attach this controller to a device without presenting the floating panel.
    /// Used by the in-panel Mirror Controls page.
    func select(deviceID: String) {
        if let recordingDeviceID, recordingDeviceID != deviceID {
            stopRecording()
        }
        self.deviceID = deviceID
        refreshDeviceState()
        loadOptions(for: deviceID)
        isMirroring = adb.isMirrorSessionActive(deviceID: deviceID)
        if let snapshot = adb.mirrorSession(for: deviceID) {
            options = snapshot.options
            options.recording = recordingStartedAt != nil
            publishOptions()
        }
        if !isMirroring, statusMessage == nil {
            statusMessage = "No mirror running. Start it from here or change an option."
        }
    }

    func show(deviceID: String) {
        select(deviceID: deviceID)
        isPresented = true
        presentPanel()
    }

    func hide() {
        isPresented = false
        panel?.hide()
    }

    private func presentPanel() {
        if panel == nil {
            panel = MirrorControlsPanelWindowController(controller: self)
        }
        panel?.show()
    }

    // MARK: - Device

    private func currentDevice() -> AndroidDevice? {
        guard let deviceID else { return nil }
        return repository.devices.first { $0.id == deviceID }
    }

    private func refreshDeviceState() {
        guard let deviceID else { return }
        if let device = repository.devices.first(where: { $0.id == deviceID }) {
            // Only publish real changes; the repository notifies on every poll.
            if deviceName != device.name { deviceName = device.name }
            if isDeviceConnected != device.isConnected {
                isDeviceConnected = device.isConnected
            }
        } else if isDeviceConnected {
            isDeviceConnected = false
        }
    }

    /// Keeps the per-device published map in sync with the visible options.
    private func publishOptions() {
        guard let deviceID else { return }
        optionsByDevice[deviceID] = options
    }

    private func identity(for deviceID: String) -> String {
        repository.devices.first(where: { $0.id == deviceID })?.stableID ?? deviceID
    }

    // MARK: - Options

    private func loadOptions(for deviceID: String) {
        let identity = identity(for: deviceID)
        options = MirrorOptions(
            audioForwarding: repository.isAudioEnabled(for: deviceID),
            alwaysOnTop: preferences.bool(
                "mirrorControls.alwaysOnTop", for: identity, default: false),
            screenOff: preferences.bool(
                "mirrorControls.screenOff", for: identity, default: false),
            borderless: repository.isBorderlessEnabled(for: deviceID),
            clipboard: repository.isClipboardEnabled(for: deviceID),
            recording: recordingStartedAt != nil,
            macKeyboard: preferences.bool(
                "mirrorControls.macKeyboard", for: identity, default: true))
        publishOptions()
    }

    func setAudioForwarding(_ enabled: Bool) {
        guard options.audioForwarding != enabled else { return }
        options.audioForwarding = enabled
        publishOptions()
        if repository.isAudioEnabled(for: deviceID ?? "") != enabled {
            repository.toggleAudio(for: deviceID ?? "")
        }
        scheduleApply()
    }

    func setAlwaysOnTop(_ enabled: Bool) {
        guard options.alwaysOnTop != enabled else { return }
        options.alwaysOnTop = enabled
        publishOptions()
        persistToggleOptions()
        scheduleApply()
    }

    func setScreenOff(_ enabled: Bool) {
        guard options.screenOff != enabled else { return }
        options.screenOff = enabled
        publishOptions()
        persistToggleOptions()
        scheduleApply()
    }

    func setFrameChoice(_ choice: MirrorFrameChoice) {
        setBorderless(choice.borderless)
    }

    func setBorderless(_ enabled: Bool) {
        guard options.borderless != enabled else { return }
        options.borderless = enabled
        publishOptions()
        if repository.isBorderlessEnabled(for: deviceID ?? "") != enabled {
            repository.toggleBorderless(for: deviceID ?? "")
        }
        scheduleApply()
    }

    /// Real clipboard-bridge toggle (starts/stops the watcher); the mirror is
    /// restarted so scrcpy's autosync flag matches.
    func toggleClipboard() {
        setClipboard(!options.clipboard)
    }

    func setClipboard(_ enabled: Bool) {
        guard options.clipboard != enabled else { return }
        options.clipboard = enabled
        publishOptions()
        if repository.isClipboardEnabled(for: deviceID ?? "") != enabled {
            repository.toggleClipboard(for: deviceID ?? "")
        }
        scheduleApply()
    }

    func setMacKeyboard(_ enabled: Bool) {
        guard options.macKeyboard != enabled else { return }
        options.macKeyboard = enabled
        publishOptions()
        persistToggleOptions()
        scheduleApply()
    }

    private func persistToggleOptions() {
        guard let deviceID else { return }
        let identity = identity(for: deviceID)
        preferences.setBool(options.alwaysOnTop, "mirrorControls.alwaysOnTop", for: identity)
        preferences.setBool(options.screenOff, "mirrorControls.screenOff", for: identity)
        preferences.setBool(options.macKeyboard, "mirrorControls.macKeyboard", for: identity)
    }

    /// Only the option toggles restart the mirror; the restart is debounced so
    /// flipping two switches in a row produces one process, not two.
    private func scheduleApply() {
        guard isPresented else { return }
        applyWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.applyMirrorOptions() }
        applyWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: item)
    }

    // MARK: - Apply

    /// Restarts (or starts) the mirror with the current options, reusing the
    /// user's existing quality preset from the repository.
    func applyMirrorOptions() {
        applyWorkItem?.cancel()
        applyWorkItem = nil

        guard let deviceID else {
            lastError = MirrorControlsError.noDevice.errorDescription
            return
        }
        guard let device = currentDevice() else {
            lastError = MirrorControlsError.noDevice.errorDescription
            return
        }
        guard device.isConnected else {
            lastError = MirrorControlsError.deviceOffline(device.name).errorDescription
            return
        }

        let quality = MirrorQuality(
            maxSize: repository.getMaxSize(for: deviceID),
            maxFPS: repository.getMaxFPS(for: deviceID),
            bitRate: repository.getBitRate(for: deviceID),
            orientation: repository.getOrientation(for: deviceID),
            flexDisplay: repository.isFlexDisplayEnabled(for: deviceID))
        let wasMirroring = adb.isMirrorSessionActive(deviceID: deviceID)

        isApplying = true
        lastError = nil
        statusMessage = wasMirroring ? "Restarting the mirror…" : "Starting the mirror…"

        let started = adb.startMirrorSession(
            deviceID: deviceID,
            deviceName: device.name,
            quality: quality,
            options: options,
            recordPath: nil)

        isApplying = false
        if started {
            isMirroring = true
            statusMessage =
                wasMirroring
                ? "Mirror restarted. The new options are live."
                : "Mirror started with the selected options."
        } else {
            isMirroring = adb.isMirrorSessionActive(deviceID: deviceID)
            lastError = "The mirror could not start. Check the error alert for details."
        }
    }

    // MARK: - Screenshot

    func screenshot() {
        guard let deviceID else {
            lastError = MirrorControlsError.noDevice.errorDescription
            return
        }
        guard let device = currentDevice() else {
            lastError = MirrorControlsError.noDevice.errorDescription
            return
        }
        guard device.isConnected else {
            lastError = MirrorControlsError.deviceOffline(device.name).errorDescription
            return
        }

        statusMessage = "Capturing a screenshot…"
        lastError = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Self.captureScreenshot(deviceID: deviceID)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                switch result {
                case .success(let outcome):
                    self.lastCapturePath = MirrorCaptureNaming.displayPath(outcome.url)
                    self.statusMessage = outcome.copiedToClipboard
                        ? "Screenshot saved to \(MirrorCaptureNaming.displayPath(outcome.url)) and copied to the clipboard."
                        : "Screenshot saved to \(MirrorCaptureNaming.displayPath(outcome.url))."
                    self.lastError = outcome.copiedToClipboard ? nil : outcome.warning
                case .failure(let error):
                    self.statusMessage = nil
                    self.lastError = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Recording

    func startOrStopRecording() {
        guard !isSavingRecording else { return }
        if recordingStartedAt != nil {
            stopRecording()
        } else {
            startRecording()
        }
    }

    private func startRecording() {
        guard recordingStartedAt == nil else { return }
        guard let deviceID else {
            lastError = MirrorControlsError.noDevice.errorDescription
            return
        }
        guard let device = currentDevice() else {
            lastError = MirrorControlsError.noDevice.errorDescription
            return
        }
        guard device.isConnected else {
            lastError = MirrorControlsError.deviceOffline(device.name).errorDescription
            return
        }
        let stamp = MirrorCaptureNaming.timestamp(Date())
        let remotePath = "/sdcard/AndroLaunch-record-\(stamp).mp4"
        let operation = AdbBridge.Operation()
        recordingOperation = operation
        recordingRemotePath = remotePath
        recordingDeviceID = deviceID
        recordingStartedAt = Date()
        options.recording = true
        publishOptions()
        lastError = nil
        statusMessage = "Recording on \(device.name). It stops automatically after 3 minutes."
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let output: String
            do {
                let result = try AdbBridge.shared.shellOutputSynchronously(
                    serial: deviceID,
                    command: "screenrecord --time-limit 180 \(remotePath)",
                    timeout: 200, operation: operation)
                output = result.combinedText
            } catch {
                output = error.localizedDescription
            }
            DispatchQueue.main.async {
                self?.finalizeRecording(output: output)
            }
        }
    }

    private func stopRecording() {
        guard !isSavingRecording else { return }
        guard let deviceID = recordingDeviceID else { return }
        statusMessage = "Stopping the recording…"
        // Android finalizes the MP4 on SIGINT; pkill reaches the phone-side
        // screenrecord through the in-process bridge (no adb executable).
        adb.executeADBCommand(
            arguments: ["-s", deviceID, "shell", "pkill", "-INT", "screenrecord"]
        ) { [weak self] _, _, _ in
            guard let self else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, self.recordingOperation != nil else { return }
                self.adb.executeADBCommand(
                    arguments: [
                        "-s", deviceID, "shell", "kill", "-2", "$(pidof screenrecord)",
                    ]) { _, _, _ in }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                self?.recordingOperation?.cancel()
            }
        }
    }

    private func finalizeRecording(output: String) {
        guard !isFinalizingRecording,
            let remotePath = recordingRemotePath,
            let deviceID = recordingDeviceID
        else { return }
        isFinalizingRecording = true
        isSavingRecording = true
        let startedAt = recordingStartedAt ?? Date()
        recordingOperation = nil
        recordingRemotePath = nil
        recordingDeviceID = nil
        recordingStartedAt = nil
        options.recording = false
        statusMessage = "Saving the recording…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Self.pullRecording(
                deviceID: deviceID,
                remotePath: remotePath,
                startedAt: startedAt)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isFinalizingRecording = false
                self.isSavingRecording = false
                switch result {
                case .success(let url):
                    self.lastCapturePath = MirrorCaptureNaming.displayPath(url)
                    self.statusMessage =
                        "Recording saved to \(MirrorCaptureNaming.displayPath(url))."
                    self.lastError = nil
                    self.options.recording = false
                case .failure(let error):
                    self.statusMessage = nil
                    self.lastError = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Navigation

    func press(_ key: MirrorNavKey) {
        if let host = MirrorWindowController.shared.activeEngineHost, host.state == 2 {
            let handled: Bool
            switch key.keycode {
            case 3: handled = host.navigateHome()
            case 4: handled = host.navigateBack()
            case 187: handled = host.navigateRecents()
            default: handled = false
            }
            if handled {
                statusMessage = "Sent \(key.title)."
                lastError = nil
                return
            }
        }
        guard let deviceID else {
            lastError = MirrorControlsError.noDevice.errorDescription
            return
        }
        guard isDeviceConnected else {
            lastError = MirrorControlsError.deviceOffline(deviceName).errorDescription
            return
        }
        adb.executeADBCommand(
            arguments: ["-s", deviceID, "shell", "input", "keyevent", "\(key.keycode)"]
        ) { [weak self] success, _, errorOutput in
            DispatchQueue.main.async {
                guard let self else { return }
                if success {
                    self.statusMessage = "Sent \(key.title)."
                    self.lastError = nil
                } else {
                    self.lastError =
                        errorOutput?.trimmingCharacters(in: .whitespacesAndNewlines)
                        ?? "The \(key.title.lowercased()) key could not be sent."
                }
            }
        }
    }

    // MARK: - Recording cleanup

    deinit {
        applyWorkItem?.cancel()
    }

    // MARK: - Native capture helpers

    /// Captures a PNG with the binary-safe `screencap -p` exec-out bridge call,
    /// saves it to the Desktop under a unique timestamped name and copies it
    /// to the pasteboard.
    private static func captureScreenshot(
        deviceID: String
    ) -> Result<MirrorCaptureOutcome, MirrorControlsError> {
        let data: Data
        do {
            data = try AdbBridge.shared.execOutSynchronously(
                serial: deviceID, command: "screencap -p", timeout: 30)
        } catch {
            return .failure(.screenshotFailed(error.localizedDescription))
        }
        guard data.count > 8 else {
            return .failure(.invalidScreenshot("adb returned no image data."))
        }
        let pngMagic: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard Array(data.prefix(8)) == pngMagic else {
            return .failure(
                .invalidScreenshot(
                    "The phone returned data that isn't PNG. Update the phone or use screen recording instead."))
        }
        let fileManager = FileManager.default
        guard let desktop = fileManager.urls(for: .desktopDirectory, in: .userDomainMask).first,
            fileManager.fileExists(atPath: desktop.path)
        else {
            return .failure(.desktopUnavailable)
        }
        let existing = (try? fileManager.contentsOfDirectory(atPath: desktop.path)) ?? []
        let name = MirrorCaptureNaming.fileName(
            prefix: "AndroLaunch", date: Date(), fileExtension: "png", existingNames: existing)
        let url = desktop.appendingPathComponent(name)
        do {
            try data.write(to: url)
        } catch {
            return .failure(.screenshotFailed(error.localizedDescription))
        }
        var copied = false
        if let image = NSImage(data: data), image.size.width > 0 {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            copied = pasteboard.setData(data, forType: .png)
        }
        return .success(
            MirrorCaptureOutcome(
                url: url,
                copiedToClipboard: copied,
                warning: copied ? nil : "Saved the screenshot, but the clipboard copy failed."))
    }

    private static func pullRecording(
        deviceID: String, remotePath: String, startedAt: Date
    ) -> Result<URL, MirrorControlsError> {
        let fileManager = FileManager.default
        let temporaryURL = fileManager.temporaryDirectory
            .appendingPathComponent("AndroLaunch-record-\(UUID().uuidString).mp4")
        defer { try? fileManager.removeItem(at: temporaryURL) }
        func pull() -> Bool {
            (try? AdbBridge.shared.pullSynchronously(
                serial: deviceID, remote: remotePath, local: temporaryURL.path,
                timeout: 120)) != nil
        }
        var ok = pull()
        func fileSize() -> Int {
            (try? fileManager.attributesOfItem(atPath: temporaryURL.path)[.size] as? NSNumber)?.intValue ?? 0
        }
        if ok, fileSize() < 10_000 {
            Thread.sleep(forTimeInterval: 1.5)
            ok = pull()
        }
        guard ok, fileSize() > 0 else {
            return .failure(
                .recordingPullFailed(
                    "The file is still on the phone at \(remotePath)."))
        }
        let moviesDirectory: URL
        if let movies = fileManager.urls(for: .moviesDirectory, in: .userDomainMask).first {
            moviesDirectory = movies
        } else {
            moviesDirectory = URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Movies")
        }
        do {
            try fileManager.createDirectory(
                at: moviesDirectory, withIntermediateDirectories: true)
        } catch {
            return .failure(.moviesUnavailable)
        }
        let existing = (try? fileManager.contentsOfDirectory(atPath: moviesDirectory.path)) ?? []
        let name = MirrorCaptureNaming.fileName(
            prefix: "AndroLaunch", date: startedAt, fileExtension: "mp4",
            existingNames: existing)
        let destination = moviesDirectory.appendingPathComponent(name)
        do {
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            try fileManager.moveItem(at: temporaryURL, to: destination)
        } catch {
            do {
                try fileManager.copyItem(at: temporaryURL, to: destination)
            } catch {
                return .failure(.recordingPullFailed(error.localizedDescription))
            }
        }
        _ = try? AdbBridge.shared.shellOutputSynchronously(
            serial: deviceID, command: "rm -f \(remotePath)", timeout: 15)
        return .success(destination)
    }
}
