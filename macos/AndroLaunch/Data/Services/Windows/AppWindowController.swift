//
//  AppWindowController.swift
//  AndroLaunch
//
//  Per-app phone windows ("Frame Mode"). One in-process MirrorWindowController
//  per window: Android 14+ gets its own virtual display, Android 12–13 mirrors
//  the main display with the app in front. The controller owns the window
//  registry and honest failure reporting. No scrcpy or adb executable is
//  launched from this path.
//

import AppKit
import Combine
import Foundation

struct OpenAppWindow: Identifiable, Equatable {
    var id: String { "\(deviceID)-\(packageID)" }
    let deviceID: String
    let packageID: String
    let appName: String
    let mode: AppLaunchMode
    var openedAt: Date
    /// `true` when the window is backed by a virtual display (Android 14+).
    var isVirtualDisplay: Bool = false
    /// Last engine state reported for this window (1 connecting, 2 live,
    /// 3 stopped, 4 disconnect, 5 error).
    var state: Int = 1

    var displayName: String { appName.isEmpty ? packageID : appName }
    var isLive: Bool { state == 2 }
}

final class AppWindowController: ObservableObject {
    static let shared = AppWindowController()

    @Published private(set) var openWindows: [OpenAppWindow] = []
    /// Last launch failure, already phrased for people.
    @Published private(set) var lastError: String?
    /// A non-fatal explanation (e.g. Frame Mode falling back to a mirrored display).
    @Published private(set) var lastNotice: String?
    @Published private(set) var isOpening = false

    private var windowControllers: [String: MirrorWindowController] = [:]
    private var windowTokens: [String: UUID] = [:]
    private var terminationObservers: [NSObjectProtocol] = []

    private init() {
        let center = NotificationCenter.default
        terminationObservers.append(
            center.addObserver(
                forName: NSApplication.willTerminateNotification,
                object: nil, queue: .main
            ) { [weak self] _ in
                self?.closeAll()
            })
    }

    deinit {
        for observer in terminationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: - Queries

    var mostRecent: OpenAppWindow? {
        openWindows.max { $0.openedAt < $1.openedAt }
    }

    func isOpen(packageID: String, deviceID: String) -> Bool {
        openWindows.contains { $0.packageID == packageID && $0.deviceID == deviceID }
    }

    func window(packageID: String, deviceID: String) -> OpenAppWindow? {
        openWindows.first { $0.packageID == packageID && $0.deviceID == deviceID }
    }

    func openWindowCount(forDeviceID deviceID: String) -> Int {
        openWindows.filter { $0.deviceID == deviceID }.count
    }

    /// What Frame Mode will actually do for a phone, for the Apps tab copy.
    func behavior(for device: AndroidDevice?) -> MeldWindowBehavior {
        guard let device else {
            return .mainDisplayFallback(
                reason: "Connect a phone to open app windows.")
        }
        // `virtualDisplayIsUnsafe` already protects Android 12–13; MeldModeSupport
        // additionally requires Android 14 so lower versions never attempt it.
        if device.virtualDisplayIsUnsafe {
            return .mainDisplayFallback(
                reason:
                    "Frame Mode windows need Android 14 or later. This phone mirrors its main display instead.")
        }
        return MeldModeSupport.behavior(apiLevel: device.apiLevel)
    }

    // MARK: - Open

    @discardableResult
    func openApp(_ app: AndroidApp, deviceID: String, mode: AppLaunchMode) -> Bool {
        openApp(
            packageID: app.packageName, appName: app.name, deviceID: deviceID, mode: mode)
    }

    @discardableResult
    func openApp(
        packageID: String,
        appName: String,
        deviceID: String,
        mode: AppLaunchMode
    ) -> Bool {
        let packageID = packageID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !packageID.isEmpty else {
            lastError = "This app has no package name to launch."
            return false
        }

        let store = HubStore.shared
        guard !store.isPreview else {
            lastError = "Snapshot mode does not launch windows."
            return false
        }

        guard let device = store.devices.first(where: { $0.id == deviceID || $0.stableID == deviceID })
        else {
            lastError = "That phone is no longer connected."
            return false
        }
        guard device.isConnected else {
            lastError = "\(device.name) is offline. Reconnect it and try again."
            return false
        }
        if isOpen(packageID: packageID, deviceID: device.id) {
            lastError = "\(appName.isEmpty ? packageID : appName) already has a window open on \(device.name)."
            return false
        }
        if MirrorWindowController.shared.isPresenting {
            lastError = "A mirror window is already open. Close it before opening an app window."
            return false
        }
        if CameraController.shared.isPreviewing {
            lastError = "The camera preview is using the mirror engine. Stop it before opening an app window."
            return false
        }
        if let active = openWindows.first {
            lastError =
                "\(active.displayName) is already open. The in-process engine runs one window at a time; close it first."
            return false
        }

        // Settings → Fusion mode → Frame Mode is a real preference. Turning it off
        // makes every app open as a normal screen mirror, including deep links.
        let requestedMode = mode
        let effectiveMode: AppLaunchMode =
            (mode == .meldWindow && !AppPreferences.shared.meldModeEnabled) ? .mirror : mode
        var settingNotice: String?
        if effectiveMode != requestedMode {
            settingNotice = "Frame Mode is off in Settings; opened as Screen Mirroring."
        }

        let behavior = self.behavior(for: device)
        // Screen mirroring always uses the main display; only Frame Mode can ask
        // for a dedicated virtual display.
        let useVirtualDisplay = effectiveMode == .meldWindow && behavior.isVirtualDisplay
        let resolution = DependencyContainer.shared.deviceRepository.getResolution(for: device.id)
        let audioEnabled = DependencyContainer.shared.deviceRepository.isAudioEnabled(for: device.id)
        let clipboardEnabled = DependencyContainer.shared.deviceRepository.isClipboardEnabled(
            for: device.id)
        let flexDisplay =
            useVirtualDisplay
            && DependencyContainer.shared.deviceRepository.isFlexDisplayEnabled(for: device.id)

        let title = "\(appName.isEmpty ? packageID : appName) — \(device.name)"
        var configuration = MirrorSessionConfiguration()
        configuration.windowTitle = title
        configuration.maxSize = max(0, resolution)
        configuration.audio = audioEnabled
        configuration.clipboardAutosync = clipboardEnabled
        configuration.startApp = packageID
        if useVirtualDisplay {
            // Empty string asks scrcpy for its default virtual-display size;
            // `maxSize` still constrains the encoded video.
            configuration.newDisplay = ""
            configuration.flexDisplay = flexDisplay
        }

        let windowID = "\(device.id)-\(packageID)"
        let token = UUID()
        let controller = MirrorWindowController()
        windowControllers[windowID] = controller
        windowTokens[windowID] = token
        isOpening = true

        let accepted = controller.present(
            serial: device.id,
            displayName: device.name,
            configuration: configuration,
            onState: { [weak self] state in
                self?.engineStateChanged(windowID: windowID, token: token, state: state)
            },
            onFinished: { [weak self] result, error in
                self?.engineFinished(
                    windowID: windowID, token: token, result: result, error: error)
            })

        isOpening = false
        guard accepted else {
            windowControllers[windowID] = nil
            windowTokens[windowID] = nil
            lastError =
                "The in-process engine couldn't open this app window. Close any other mirror window and try again."
            return false
        }

        openWindows.append(
            OpenAppWindow(
                deviceID: device.id,
                packageID: packageID,
                appName: appName,
                mode: effectiveMode,
                openedAt: Date(),
                isVirtualDisplay: useVirtualDisplay,
                state: 1))

        lastError = nil
        if effectiveMode == .meldWindow, case .mainDisplayFallback(let reason) = behavior {
            lastNotice = settingNotice ?? reason
            // Feature alerts → Frame Mode: the app is opening on the phone screen
            // instead of its own window.
            FeatureAlertCenter.shared.post(
                .meldMode,
                title: "Frame Mode",
                body: reason)
        } else if let settingNotice {
            lastNotice = settingNotice
        } else {
            lastNotice = nil
        }

        return true
    }

    /// Brings an existing app window to the front (handoff row).
    func activate(_ window: OpenAppWindow) {
        NSApp.activate(ignoringOtherApps: true)
        let title = windowTitle(for: window)
        for candidate in NSApp.windows where candidate.title == title {
            candidate.makeKeyAndOrderFront(nil)
            return
        }
    }

    // MARK: - Close

    func closeApp(_ window: OpenAppWindow) {
        windowTokens[window.id] = nil
        guard let controller = windowControllers.removeValue(forKey: window.id) else {
            openWindows.removeAll { $0.id == window.id }
            return
        }
        openWindows.removeAll { $0.id == window.id }
        controller.stop()
    }

    func closeApp(packageID: String, deviceID: String) {
        guard let window = window(packageID: packageID, deviceID: deviceID) else { return }
        closeApp(window)
    }

    func closeWindows(forDeviceID deviceID: String) {
        for window in openWindows where window.deviceID == deviceID {
            closeApp(window)
        }
    }

    func closeAll() {
        let controllers = windowControllers
        windowControllers.removeAll()
        openWindows.removeAll()
        for (_, controller) in controllers {
            controller.stop()
        }
    }

    // MARK: - Messages

    func clearError() { lastError = nil }
    func clearNotice() { lastNotice = nil }

    // MARK: - Engine callbacks

    private func engineStateChanged(windowID: String, token: UUID, state: Int) {
        guard windowTokens[windowID] == token else { return }
        guard let index = openWindows.firstIndex(where: { $0.id == windowID }) else { return }
        if openWindows[index].state != state {
            openWindows[index].state = state
        }
    }

    private func engineFinished(
        windowID: String, token: UUID, result: Int, error: String?
    ) {
        guard windowTokens[windowID] == token else { return }
        guard result != 0 else {
            // Deliberate stop / clean end: forget the window (it closed).
            windowTokens[windowID] = nil
            let controller = windowControllers.removeValue(forKey: windowID)
            let wasTracked = openWindows.contains { $0.id == windowID }
            openWindows.removeAll { $0.id == windowID }
            guard controller != nil || wasTracked else { return }
            return
        }
        // Disconnect / error: the mirror window stays open showing its
        // disconnected overlay (with Reconnect), so keep tracking it until
        // the user closes it. Only surface the error when there is no
        // window to show it in.
        guard windowControllers[windowID] != nil
            || openWindows.contains(where: { $0.id == windowID })
        else { return }
        let detail = error?.trimmingCharacters(in: .whitespacesAndNewlines)
        lastError =
            (detail?.isEmpty == false)
            ? "The app window lost its connection: \(detail!)"
            : "The app window lost its connection (engine result \(result))."
    }

    private func windowTitle(for window: OpenAppWindow) -> String {
        let deviceName =
            HubStore.shared.devices.first(where: { $0.id == window.deviceID })?.name
            ?? window.deviceID
        return "\(window.displayName) — \(deviceName)"
    }
}
