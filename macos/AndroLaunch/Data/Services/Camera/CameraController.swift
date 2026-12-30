//
//  CameraController.swift
//  AndroLaunch
//
//  Phone camera preview via the in-process mirror engine plus honest status for
//  the Mac camera extension. Owned by the platform-extras feature.
//
//  What is real in this build:
//  - A live camera preview in its own MirrorWindowController window (front/back
//    lens, torch, zoom, aspect ratio) driven by the selected Hub device.
//  - State reflects the actual engine session: it is cleared when the window is
//    closed or the device disappears, and failures use the engine's own
//    error text.
//
//  What is limited (stated plainly in the UI, never faked):
//  - The CoreMediaIO system extension that lets Zoom/QuickTime pick the phone
//    as a webcam is a separately signed bundle. The local-signing test lane
//    (`scripts/install-local-camera-extension.sh`) embeds one that sends a
//    720p test pattern; Android frame delivery into that extension is not
//    wired yet. The in-app preview is the real phone feed.
//

import AppKit
import Combine
import Foundation
import SystemExtensions

final class CameraController: ObservableObject {
    static let shared = CameraController()

    // MARK: - Published state

    /// Single source of truth for the camera card. Rebuilt whenever settings,
    /// device state or the preview process change.
    @Published private(set) var state = CameraPreviewState()
    @Published private(set) var isSwitchingUSBWebcam = false
    @Published private(set) var isMicrophoneRunning = false

    // MARK: - Preview settings (apply to the next launch)

    private var lens: CameraLens = .back
    private var aspect: CameraAspect = .wide
    private var torchEnabled = false
    private var zoom: Double = CameraZoom.minimum
    private var routeMicrophone = false
    private var microphoneHost: MirrorEngineHost?
    private var message: String?
    private var needsRestart = false

    // MARK: - Preview session tracking

    private var previewDeviceID: String?
    private var isStarting = false
    private var previewActive = false
    private var windowController: MirrorWindowController?
    /// Incremented for every start/stop so a late engine callback cannot revive
    /// a session the user already replaced.
    private var startToken = UUID()
    /// A settings change asked for a new session; start it once the current one
    /// finishes stopping.
    private var pendingRestart = false
    /// The finish callback should treat the session end as deliberate, not a
    /// camera failure.
    private var stopRequested = false
    private var cancellables = Set<AnyCancellable>()

    // MARK: - Init

    init() {
        observeDevices()
        refreshExtensionStatus()
        syncState()
    }

    // MARK: - Public read access

    /// True while a preview window is starting or running.
    var isPreviewing: Bool { previewActive || isStarting }

    var actions: CameraSettingsActions {
        CameraSettingsActions(
            startPreview: { [weak self] in self?.preview() },
            stopPreview: { [weak self] in self?.stopPreview() },
            restartPreview: { [weak self] in self?.applyPendingChanges() },
            setLens: { [weak self] in self?.setLens($0) },
            setAspect: { [weak self] in self?.setAspect($0) },
            setTorch: { [weak self] in self?.setTorch($0) },
            setZoom: { [weak self] in self?.setZoom($0) },
            setRouteMicrophone: { [weak self] in self?.setRouteMicrophone($0) },
            refreshExtensionStatus: { [weak self] in self?.refreshExtensionStatus() },
            openExtensionSettings: { [weak self] in self?.openExtensionSettings() },
            installExtension: { [weak self] in self?.installExtension() },
            clearMessage: { [weak self] in self?.clearMessage() }
        )
    }

    func canPreview(deviceID: String) -> Bool {
        HubStore.shared.devices.contains { $0.id == deviceID && $0.isConnected }
    }

    private func setRouteMicrophone(_ enabled: Bool) {
        guard enabled != routeMicrophone else { return }
        routeMicrophone = enabled
        markNeedsRestartIfPreviewing()
        syncState()
    }

    func requestUSBWebcam(deviceID: String) {
        guard !isPreviewing, !isSwitchingUSBWebcam,
            HubStore.shared.devices.contains(where: { $0.id == deviceID && $0.isConnected })
        else { return }

        isSwitchingUSBWebcam = true
        setMessage("Checking Android USB Webcam support…")
        DispatchQueue.global(qos: .userInitiated).async {
            let message: String
            do {
                let bridge = AdbBridge.shared
                // Try the switch first: many phones support UVC without
                // advertising `ro.usb.uvc.enabled`, so refusing on that
                // property alone hides a working camera mode.
                let result = try bridge.shellOutputSynchronously(
                    serial: deviceID, command: "svc usb setFunctions uvc", timeout: 8)
                if result.status == 0 {
                    let state = (try? bridge.shellOutputSynchronously(
                        serial: deviceID, command: "getprop sys.usb.state", timeout: 5))?
                        .trimmedOutput.lowercased() ?? ""
                    message = state.contains("uvc")
                        ? "USB Webcam mode is active. Select the phone in your Mac app’s camera picker."
                        : "Android accepted USB Webcam mode. If no camera appears, open the phone’s USB preferences and choose Webcam."
                } else {
                    let detail = result.trimmedError
                    message =
                        detail.isEmpty
                        ? "This phone does not support USB Webcam mode. Use OBS Virtual Camera instead."
                        : "This phone refused USB Webcam mode: \(detail). Use OBS Virtual Camera instead."
                }
            } catch {
                message = "Could not confirm the switch. Check the phone’s USB preferences and select Webcam if available."
            }
            DispatchQueue.main.async {
                self.isSwitchingUSBWebcam = false
                self.setMessage(message)
            }
        }
    }

    func startMicrophone(deviceID: String) {
        guard !isPreviewing, microphoneHost == nil, !isSwitchingUSBWebcam,
            HubStore.shared.devices.contains(where: { $0.id == deviceID && $0.isConnected })
        else { return }
        guard let server = Bundle.main.url(
            forResource: "scrcpy-server", withExtension: nil, subdirectory: "tools")
        else {
            setMessage("The bundled mirror server is missing. Reinstall AndroLaunch.")
            return
        }
        guard let adb = AdbBridge.shared.ensureServerHandle() else {
            setMessage("The in-process device connection could not start.")
            return
        }

        let configuration = MirrorEngineConfiguration()
        configuration.audio = true
        configuration.audioOnly = true
        configuration.audioToBlackHole = true
        let host = MirrorEngineHost()
        var error: NSString?
        guard host.startAsync(
            withSerial: deviceID, serverPath: server.path, nativeView: nil,
            adbServer: UnsafeMutableRawPointer(adb), configuration: configuration,
            onState: { [weak self] state, _ in
                if state == 2 {
                    self?.setMessage("The phone microphone session is connected. Select BlackHole 2ch as your call app’s input.")
                }
            },
            onFinished: { [weak self] _, message in
                self?.stopMicrophone()
                self?.setMessage(
                    message.isEmpty
                        ? "Phone microphone disconnected. Check the device connection and BlackHole 2ch."
                        : message)
            },
            error: &error)
        else {
            setMessage((error as String?) ?? "The microphone session could not start. Close any active mirror and try again.")
            return
        }
        microphoneHost = host
        isMicrophoneRunning = true
        setMessage("Connecting the phone microphone…")
    }

    func stopMicrophone() {
        guard let host = microphoneHost else { return }
        microphoneHost = nil
        host.destroyAsync()
        isMicrophoneRunning = false
        setMessage("Phone microphone stopped.")
    }

    /// The mirror engine is linked into this build; runtime failures are
    /// reported per session instead of gating the whole surface.
    private let engineAvailable = true

    // MARK: - Preview lifecycle

    /// Start (or keep) the camera preview for `deviceID`, defaulting to the
    /// selected Hub device.
    func preview(deviceID: String? = nil) {
        guard !isSwitchingUSBWebcam else { return }
        guard microphoneHost == nil else {
            setMessage("Stop the microphone-only session before starting the camera preview.")
            return
        }
        guard let device = resolveDevice(deviceID) else {
            setMessage("Connect an Android device in the Hub to preview its camera.")
            return
        }
        guard device.isConnected else {
            setMessage("\(device.name) is not connected.")
            return
        }
        guard engineAvailable else {
            setMessage("The in-process mirror engine is unavailable in this build.")
            return
        }
        if isPreviewing {
            if previewDeviceID == device.id { return }
            stopPreview(silently: true)
        }
        // Do not block the launch on a dumpsys preflight: on some Xiaomi builds
        // `dumpsys media.camera` can stall the shared ADB queue indefinitely.
        // The engine reports CAMERA_IN_USE from its own session.
        launchPreview(device: device)
    }

    func stopPreview() {
        stopPreview(silently: false)
    }

    func switchCamera() {
        setLens(lens == .back ? .front : .back)
    }

    func toggleTorch() {
        setTorch(!torchEnabled)
    }

    func applyPendingChanges() {
        restartPreview()
    }

    func clearMessage() {
        message = nil
        syncState()
    }

    // MARK: - Settings

    func setLens(_ newLens: CameraLens) {
        guard newLens != lens else { return }
        lens = newLens
        if !newLens.supportsTorch { torchEnabled = false }
        if isPreviewing {
            restartPreview()
        } else {
            needsRestart = false
            syncState()
        }
    }

    func setAspect(_ newAspect: CameraAspect) {
        guard newAspect != aspect else { return }
        aspect = newAspect
        markNeedsRestartIfPreviewing()
    }

    func setTorch(_ enabled: Bool) {
        let effective = enabled && lens.supportsTorch
        guard effective != torchEnabled else { return }
        torchEnabled = effective
        markNeedsRestartIfPreviewing()
    }

    func setZoom(_ newZoom: Double) {
        let clamped = CameraZoom.clamp(newZoom)
        guard abs(clamped - zoom) > 0.001 else { return }
        zoom = clamped
        markNeedsRestartIfPreviewing()
    }

    private func markNeedsRestartIfPreviewing() {
        needsRestart = isPreviewing
        if isPreviewing {
            message = "Restart the preview to apply the new setting."
        }
        syncState()
    }

    // MARK: - Extension

    func refreshExtensionStatus() {
        state.extensionStatus = .querying
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let status = Self.probeExtensionStatus()
            DispatchQueue.main.async {
                self?.state.extensionStatus = status
                self?.syncState()
            }
        }
    }

    /// Opens System Settings where system extensions are managed and explains
    /// how to install the local-signing test extension.
    func openExtensionSettings() {
        setMessage(
            "Camera extensions live in System Settings › General › Login Items & Extensions. For the local test extension, run scripts/install-local-camera-extension.sh and follow its SIP/developer-mode steps."
        )
        let candidates = [
            "x-apple.systempreferences:com.apple.LoginItems-Settings.extension",
            "x-apple.systempreferences:com.apple.preference.security?LoginItems",
        ]
        for candidate in candidates {
            if let url = URL(string: candidate), NSWorkspace.shared.open(url) { break }
        }
    }

    func installExtension() {
        guard Bundle.main.bundlePath.hasPrefix("/Applications/") else {
            setMessage(
                "Install the app in /Applications first, then run scripts/install-local-camera-extension.sh. macOS won't activate a system extension from a DerivedData build.")
            return
        }
        setMessage("Requesting camera-extension activation…")
        CameraExtensionInstaller.shared.activate { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let detail):
                self.setMessage(detail)
                self.refreshExtensionStatus()
            case .failure(let error):
                self.setMessage(
                    "Camera extension activation failed: \(error.localizedDescription). Run `sudo systemextensionsctl developer on` (requires the SIP developer-mode reduction) and try again."
                )
            }
        }
    }

    // MARK: - Device observation

    private func observeDevices() {
        HubStore.shared.$devices
            .receive(on: DispatchQueue.main)
            .sink { [weak self] devices in
                guard let self else { return }
                if let deviceID = self.previewDeviceID,
                    !devices.contains(where: { $0.id == deviceID && $0.isConnected })
                {
                    self.stopPreview(silently: true)
                    self.message = "Device disconnected — camera preview stopped."
                }
                self.syncState()
            }
            .store(in: &cancellables)
    }

    private func resolveDevice(_ deviceID: String?) -> AndroidDevice? {
        let store = HubStore.shared
        let devices = store.devices
        if let deviceID, let requested = devices.first(where: { $0.id == deviceID }) {
            if requested.isConnected { return requested }
            // ADB can leave a stale Wi-Fi transport visible as "offline" while the
            // same phone is online under its mDNS/another endpoint. Prefer the
            // live transport instead of failing the camera on the stale id.
            if let serial = requested.serialNumber,
                let alternate = devices.first(where: {
                    $0.isConnected && $0.id != requested.id && $0.serialNumber == serial
                })
            {
                return alternate
            }
            if let model = requested.model,
                let alternate = devices.first(where: {
                    $0.isConnected && $0.id != requested.id && $0.model == model
                })
            {
                return alternate
            }
            return requested
        }
        if let selected = store.selectedDevice, selected.isConnected {
            return selected
        }
        return devices.first(where: \.isConnected)
    }

    // MARK: - Launch

    private func launchPreview(device: AndroidDevice) {
        message = nil
        needsRestart = false
        isStarting = true
        previewActive = false
        previewDeviceID = device.id
        pendingRestart = false
        stopRequested = false
        windowController?.stop()
        windowController = nil

        if MirrorWindowController.shared.isPresenting
            || !AppWindowController.shared.openWindows.isEmpty
        {
            isStarting = false
            previewDeviceID = nil
            setMessage(
                "A mirror window is already open. Close it before previewing the camera.")
            return
        }

        let token = UUID()
        startToken = token
        let controller = MirrorWindowController()
        windowController = controller

        // Camera settings are session options, so changing them while
        // previewing restarts the session (see `needsRestart`).
        var configuration = MirrorSessionConfiguration()
        // Dedicated camera window: this controller is a separate
        // `MirrorWindowController` instance (not `.shared`, which owns the
        // display-mirror window), so the preview opens in its own window with
        // the standard mirror toolbar (back, home, screenshot, record,
        // controls, fullscreen, stop) available.
        configuration.windowTitle = "AndroLaunch Camera"
        configuration.videoSource = .camera
        configuration.audio = routeMicrophone
        configuration.audioToBlackHole = routeMicrophone
        configuration.clipboardAutosync = false
        // `maxSize` is the encoded-video max dimension; `cameraSize` is the
        // camera sensor capture size in WxH. Bit rate is bits per second.
        configuration.maxSize = 1280
        configuration.maxFPS = 30
        configuration.videoBitRate = 12_000_000
        configuration.cameraAspectRatio = aspect.scrcpyValue
        configuration.cameraFPS = 30
        configuration.cameraZoom = CameraZoom.scrcpyValue(zoom).map {
            String(format: "%.1fx", $0)
        }
        configuration.cameraTorch = torchEnabled && lens.supportsTorch
        configuration.cameraFacing = lens.scrcpyValue
        // `cameraID` stays nil (automatic sensor ID); `cameraFacing`
        // selects the front/back lens.

        let accepted = controller.present(
            serial: device.id,
            displayName: device.name,
            configuration: configuration,
            onState: { [weak self] state in
                self?.engineStateChanged(state, token: token, deviceID: device.id)
            },
            onFinished: { [weak self] result, error in
                self?.engineFinished(
                    result: result, error: error, token: token, deviceID: device.id)
            })

        if !accepted {
            windowController = nil
            isStarting = false
            previewDeviceID = nil
            setMessage(
                "The camera preview couldn't start. Close any other mirror window, then try again."
            )
            return
        }
        syncState()
    }

    private func engineStateChanged(_ state: Int, token: UUID, deviceID: String) {
        guard startToken == token, previewDeviceID == deviceID else { return }
        switch state {
        case 1:
            isStarting = true
            previewActive = false
        case 2:
            isStarting = false
            previewActive = true
            message = nil
        case 3, 4, 5:
            isStarting = false
            previewActive = false
        default:
            return
        }
        syncState()
    }

    private func engineFinished(
        result: Int, error: String?, token: UUID, deviceID: String
    ) {
        guard startToken == token, previewDeviceID == deviceID else { return }
        isStarting = false
        previewActive = false

        if pendingRestart {
            pendingRestart = false
            windowController = nil
            guard let device = resolveDevice(deviceID) else {
                previewDeviceID = nil
                setMessage("Device disconnected — camera preview stopped.")
                return
            }
            launchPreview(device: device)
            return
        }

        // Unexpected disconnect/error: the camera window stays open with
        // its disconnected overlay (and Reconnect), so keep the dedicated
        // controller and device alive until the user closes it.
        let keepWindow = !stopRequested && result != 0
        if !keepWindow {
            windowController = nil
            previewDeviceID = nil
        }
        if !stopRequested, result != 0 {
            message = CameraEngineFailure.message(from: error)
        } else if !stopRequested, message == nil {
            message = "Camera preview closed."
        }
        stopRequested = false
        syncState()
    }

    private func restartPreview() {
        guard let deviceID = previewDeviceID else {
            needsRestart = false
            syncState()
            return
        }
        guard windowController != nil else {
            guard let device = resolveDevice(deviceID) else {
                setMessage("Device disconnected — camera preview stopped.")
                return
            }
            launchPreview(device: device)
            return
        }
        // The engine stops asynchronously; the new session starts in the finish
        // callback so the single native session is never double-owned.
        pendingRestart = true
        stopRequested = true
        isStarting = true
        previewActive = false
        message = nil
        windowController?.stop()
        syncState()
    }

    private func stopPreview(silently: Bool) {
        let hadSession = windowController != nil || previewActive || isStarting
        startToken = UUID()
        pendingRestart = false
        stopRequested = hadSession
        isStarting = false
        previewActive = false
        previewDeviceID = nil
        needsRestart = false
        windowController?.stop()
        windowController = nil

        if !silently {
            message = "Camera preview stopped."
        } else if hadSession {
            message = nil
        }
        syncState()
    }

    // MARK: - State

    private func setMessage(_ text: String?) {
        message = text
        syncState()
    }

    private func syncState() {
        let store = HubStore.shared
        let selected = store.selectedDevice
        let device: AndroidDevice? = {
            if let id = previewDeviceID {
                return store.devices.first(where: { $0.id == id }) ?? selected
            }
            return selected
        }()

        var next = CameraPreviewState()
        next.deviceID = device?.id
        next.deviceName = device?.name
        next.isDeviceConnected = device?.isConnected ?? false
        next.isNativeAvailable = engineAvailable
        next.lens = lens
        next.aspect = aspect
        next.torchEnabled = torchEnabled
        next.zoom = zoom
        next.routeMicrophone = routeMicrophone
        next.isPreviewing = previewActive
        next.isStarting = isStarting
        next.needsRestart = needsRestart
        next.extensionStatus = state.extensionStatus
        next.message = message
        state = next
    }

    // MARK: - Extension probe

    private static func probeExtensionStatus() -> CameraExtensionStatus {
        let bundleURL = Bundle.main.bundleURL
        let directories: [URL?] = [
            bundleURL.appendingPathComponent("Contents/Library/SystemExtensions", isDirectory: true),
            bundleURL.appendingPathComponent("Contents/PlugIns", isDirectory: true),
            Bundle.main.builtInPlugInsURL,
        ]
        if let output = runTool(
            "/usr/bin/systemextensionsctl", ["list"], timeout: 2.0),
            let label = CameraExtensionProbe.extensionLabel(fromSystemExtensionList: output)
        {
            return .installed(label)
        }
        if let bundled = CameraExtensionProbe.bundledCameraExtensionName(in: directories) {
            return .installable(bundled)
        }
        if sipIsEnabled() {
            return .unavailable(
                "SIP is enabled, so the self-signed camera extension cannot activate. Use USB Webcam mode or OBS Virtual Camera, or reduce SIP (csrutil enable --without kext --without debug) and run scripts/install-local-camera-extension.sh Release."
            )
        }
        return .unavailable(
            "No camera extension is bundled in this build. Run scripts/install-local-camera-extension.sh to build and install the local-signing test extension."
        )
    }

    /// SIP blocks `systemextensionsctl developer` and the restricted install
    /// entitlement for self-signed builds; report that instead of a vague
    /// "not available".
    private static func sipIsEnabled() -> Bool {
        guard let status = runTool("/usr/bin/csrutil", ["status"], timeout: 2.0) else {
            return false
        }
        return status.localizedCaseInsensitiveContains("status: enabled")
    }

    /// Runs a small read-only tool with a hard timeout. Always call off the main
    /// queue: `systemextensionsctl` can take a moment under load.
    private static func runTool(
        _ path: String, _ arguments: [String], timeout: TimeInterval
    ) -> String? {
        guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        do {
            try task.run()
        } catch {
            return nil
        }
        let deadline = Date().addingTimeInterval(timeout)
        while task.isRunning && Date() < deadline {
            usleep(20_000)
        }
        if task.isRunning {
            task.terminate()
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - Engine failure copy

/// Turns the engine's camera failure text into something a person can act on.
private enum CameraEngineFailure {
    static func message(from error: String?) -> String {
        let output = error ?? ""
        let lowered = output.lowercased()
        if lowered.contains("camera_in_use") || lowered.contains("higher-priority client") {
            return "Another app is using the phone's camera. Close the Camera/Settings app on the phone, then press Start preview again."
        }
        if lowered.contains("permission") || lowered.contains("denied") {
            return "The phone denied camera access. Allow Camera permission for the scrcpy server / Android shell, then retry."
        }
        if lowered.contains("camera")
            && (lowered.contains("not found") || lowered.contains("unavailable"))
        {
            return "The phone did not expose a usable camera. Unlock it, close other camera apps, and retry."
        }
        let line = output
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("INFO:") }
        return line.map { "The camera preview couldn't start: \($0)" }
            ?? "The camera preview couldn't start. Unlock the phone and close any other camera app, then try again."
    }
}


// MARK: - System extension activation

/// Local-signing friendly activation. Works with an Apple Development / Developer
/// ID signature in normal builds, and with a self-signed certificate when
/// `systemextensionsctl developer on` is enabled.
final class CameraExtensionInstaller: NSObject, OSSystemExtensionRequestDelegate {
    static let shared = CameraExtensionInstaller()
    static let extensionIdentifier = "com.senpai.AndroLaunch.CameraExtension"

    private var completion: ((Result<String, Error>) -> Void)?

    func activate(completion: @escaping (Result<String, Error>) -> Void) {
        self.completion = completion
        let request = OSSystemExtensionRequest.activationRequest(
            forExtensionWithIdentifier: Self.extensionIdentifier,
            queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func request(
        _ request: OSSystemExtensionRequest,
        didFinishWithResult result: OSSystemExtensionRequest.Result
    ) {
        switch result {
        case .completed:
            completion?(.success("AndroLaunch Camera extension activated. Pick it in FaceTime, Zoom or QuickTime."))
        case .willCompleteAfterReboot:
            completion?(.success("Camera extension activated; restart the Mac to finish."))
        @unknown default:
            completion?(.success("Camera extension request finished."))
        }
        completion = nil
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        completion?(.failure(error))
        completion = nil
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        // The system shows its own approval prompt; the app stays out of the way.
    }

    func request(
        _ request: OSSystemExtensionRequest,
        actionForReplacingExtension existing: OSSystemExtensionProperties,
        withExtension extension: OSSystemExtensionProperties
    ) -> OSSystemExtensionRequest.ReplacementAction {
        .replace
    }
}
