//
//  MirrorWindowController.swift
//  AndroLaunch
//
//  The AndroLaunch-owned mirror window: native chrome plus the in-process
//  engine surface. The engine runs asynchronously on the main run loop
//  (state/pump API in native/engine), so the app stays responsive while
//  video renders. No scrcpy window and no adb/scrcpy subprocess is involved.
//
// Chrome is an iPhone-style native window: the engine surface fills the
// full-size content view, while standard traffic lights and the circular
// quick-actions rail expand/collapse with hover. At rest the traffic lights
// and rail are hidden; entering the surface reveals them, leaving hides them
// after a short delay. This preserves native window drag and resize.
//
// When the connection drops, the window stays open with a disconnected
// overlay (headline, Reconnect, expandable Details) and Reconnect restarts
// the engine session inside the same window.
//

import AppKit
import Foundation

struct MirrorSessionConfiguration {
    enum Source { case display, camera }
    var windowTitle: String?
    var maxSize = 0
    var maxFPS = 0
    var videoBitRate = 0
    var audio = false
    var audioToBlackHole = false
    var clipboardAutosync = true
    var videoSource: Source = .display
    var cameraFacing: String?
    var cameraID: String?
    var cameraSize: String?
    var cameraAspectRatio: String?
    var cameraFPS = 0
    var cameraZoom: String?
    var cameraTorch = false
    var startApp: String?
    var newDisplay: String?
    var flexDisplay = false
    var noControl = false
    var orientation: String?
    var recordPath: String?
    var screenOff = false
    var alwaysOnTop = false
    var borderless = false
    var macKeyboard = true

    func nativeConfiguration() -> MirrorEngineConfiguration {
        let result = MirrorEngineConfiguration()
        result.windowTitle = windowTitle
        result.maxSize = UInt16(clamping: maxSize)
        result.maxFPS = UInt16(clamping: maxFPS)
        result.videoBitRate = UInt32(clamping: videoBitRate)
        result.audio = audio
        result.audioToBlackHole = audioToBlackHole
        result.disableClipboardAutosync = !clipboardAutosync
        result.camera = videoSource == .camera
        result.cameraFacing = cameraFacing
        result.cameraID = cameraID
        result.cameraSize = cameraSize
        result.cameraAspectRatio = cameraAspectRatio
        result.cameraFPS = UInt16(clamping: cameraFPS)
        result.cameraZoom = cameraZoom
        result.cameraTorch = cameraTorch
        result.startApp = startApp
        result.virtualDisplay = newDisplay
        result.flexDisplay = flexDisplay
        result.noControl = noControl
        result.orientation = orientation
        result.recordPath = recordPath
        result.screenOff = screenOff
        result.noKeyboard = !macKeyboard
        return result
    }
}

/// Pass-through container: only its buttons ever win a hit-test, so clicks
/// between buttons keep reaching the video surface (and the engine). The
/// intermediate NSStackView/spacers must never swallow them. Tracking
/// areas are geometric, so hover detection is unaffected.
private final class PassThroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        // Hidden or fully faded chrome must never eat video clicks: the
        // hide animation keeps `isHidden` false while alpha nears 0, so
        // an alpha guard is required, not just the hidden check.
        guard !isHidden, alphaValue > 0.05 else { return nil }
         // `point` arrives in superview (surface) coordinates. When this
         // view is detached (no superview) AppKit cannot convert it, so
         // treat the point as already local rather than converting from
         // nil (window space), which would misplace every hit.
         let local = superview != nil ? convert(point, from: superview) : point
         return buttonHit(in: self, at: local)
     }

    private func buttonHit(in view: NSView, at point: NSPoint) -> NSView? {
        guard !view.isHidden, view.bounds.contains(point) else { return nil }
        for subview in view.subviews.reversed() where !subview.isHidden {
            let converted = subview.convert(point, from: view)
            if subview is NSButton {
                // `hitTest` takes a point in the superview's coordinates, so
                // pass the unconverted `point`; passing the button-local
                // point makes nearly every real button click miss.
                if let hit = subview.hitTest(point) {
#if DEBUG
                    NSLog("[MirrorHit] button hit local=%@", String(describing: point))
#endif
                    return hit
                }
            } else if let hit = buttonHit(in: subview, at: converted) {
                return hit
            }
        }
        return nil
    }
 }

/// Transparent full-surface hover detector. `hitTest` is nil and alpha is
/// ~0 so it never blocks or paints over video, while its tracking area still
/// reports pointer enter/exit/move over the whole surface.
private final class HoverTrackingView: NSView {
    var onEntered: (() -> Void)?
    var onExited: (() -> Void)?
    var onMoved: (() -> Void)?

     /// Tracking areas are geometric; never take focus from the engine
     /// surface. Default NSView behavior is already NO, made explicit so
     /// the hover overlay can never hide keyboard/IME focus.
     override var acceptsFirstResponder: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func mouseEntered(with event: NSEvent) { onEntered?() }
    override func mouseExited(with event: NSEvent) { onExited?() }
    override func mouseMoved(with event: NSEvent) { onMoved?() }
}

/// Rail chrome button. The mirror window belongs to a menu-bar (accessory)
/// app, so it can be on screen while another app is frontmost; the button
/// must act on the very first click instead of only activating the window.
private final class FirstMouseButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Invisible edge/corner band that owns window resizing. The mirror window
/// draws its own rounded, translucent chrome, so AppKit's standard resize
/// border is unreliable over it. This overlay makes every edge and corner
/// draggable, including the first drag while the app is not active.
private final class WindowResizeOverlay: NSView {
    private enum Edge: Int { case top, bottom, left, right }

    private let band: CGFloat = 9
    private let corner: CGFloat = 12
    private var active: [Edge] = []
    private var startFrame: NSRect = .zero
    private var startMouse: NSPoint = .zero

    override var acceptsFirstResponder: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let window, !window.styleMask.contains(.fullScreen) else { return nil }
        let local = superview != nil ? convert(point, from: superview) : point
        guard bounds.contains(local) else { return nil }
        let onEdge = local.x < band || local.x > bounds.width - band
            || local.y < band || local.y > bounds.height - band
        return onEdge ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        let p = convert(event.locationInWindow, from: nil)
        var edges: [Edge] = []
        if p.x < band { edges.append(.left) }
        if p.x > bounds.width - band { edges.append(.right) }
        if p.y < band { edges.append(.bottom) }
        if p.y > bounds.height - band { edges.append(.top) }
        guard !edges.isEmpty else { return }
        active = edges
        startFrame = window.frame
        startMouse = window.convertPoint(toScreen: event.locationInWindow)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, !active.isEmpty else { return }
        let current = window.convertPoint(toScreen: event.locationInWindow)
        let dx = current.x - startMouse.x
        let dy = current.y - startMouse.y
        let minFrame = window.frameRect(
            forContentRect: NSRect(origin: .zero, size: window.contentMinSize))
        var frame = startFrame

        if active.contains(.left) {
            let width = max(minFrame.width, startFrame.width - dx)
            frame.origin.x = startFrame.maxX - width
            frame.size.width = width
        } else if active.contains(.right) {
            frame.size.width = max(minFrame.width, startFrame.width + dx)
        }
        if active.contains(.bottom) {
            let height = max(minFrame.height, startFrame.height - dy)
            frame.origin.y = startFrame.maxY - height
            frame.size.height = height
        } else if active.contains(.top) {
            frame.size.height = max(minFrame.height, startFrame.height + dy)
        }

        if frame != window.frame {
            window.setFrame(frame, display: true)
        }
    }

    override func mouseUp(with event: NSEvent) {
        active = []
        super.mouseUp(with: event)
    }

    override func resetCursorRects() {
        let w = bounds.width
        let h = bounds.height
        guard w > 2 * band, h > 2 * band else { return }
        addCursorRect(NSRect(x: band, y: 0, width: w - 2 * band, height: band),
                      cursor: .frameResize(position: .bottom, directions: .all))
        addCursorRect(NSRect(x: band, y: h - band, width: w - 2 * band, height: band),
                      cursor: .frameResize(position: .top, directions: .all))
        addCursorRect(NSRect(x: 0, y: band, width: band, height: h - 2 * band),
                      cursor: .frameResize(position: .left, directions: .all))
        addCursorRect(NSRect(x: w - band, y: band, width: band, height: h - 2 * band),
                      cursor: .frameResize(position: .right, directions: .all))
        addCursorRect(NSRect(x: 0, y: 0, width: corner, height: corner),
                      cursor: .frameResize(position: .bottomLeft, directions: .all))
        addCursorRect(NSRect(x: w - corner, y: 0, width: corner, height: corner),
                      cursor: .frameResize(position: .bottomRight, directions: .all))
        addCursorRect(NSRect(x: 0, y: h - corner, width: corner, height: corner),
                      cursor: .frameResize(position: .topLeft, directions: .all))
        addCursorRect(NSRect(x: w - corner, y: h - corner, width: corner, height: corner),
                      cursor: .frameResize(position: .topRight, directions: .all))
    }
}

final class MirrorWindowController: NSObject, NSWindowDelegate {
    static let shared = MirrorWindowController()

    private var window: NSWindow?
    private var engineHost: MirrorEngineHost?
    private var surface: MirrorEngineView?
    private var geometryTimer: Timer?
    private var activeSerial: String?
    private var serverPath: String?
    private var configuration = MirrorSessionConfiguration()
    private var videoSize = NSSize.zero
    private var stateHandler: ((Int) -> Void)?
    private var finishHandler: ((Int, String?) -> Void)?
    private var stopping = false

    // Last session outcome, kept so the disconnected overlay can explain
    // itself and Reconnect can restart in the same window.
    private var lastState = 1
    private var lastResult = 0
    private var lastErrorMessage: String?
    private var lastDeviceName = ""
    private var engineVersion = ""
    private var lastActionError: String?

    // Frame layout + hover rail + disconnected overlay + popovers.
    private var frameView: NSView?
    private var topTitleLabel: NSTextField?
    private var railView: PassThroughView?
    private var railVisible = false
    private var chromeExpanded = false
    private var surfaceTopConstraint: NSLayoutConstraint?
    private var surfaceLeftConstraint: NSLayoutConstraint?
    private var surfaceBottomConstraint: NSLayoutConstraint?
    private var surfaceRightConstraint: NSLayoutConstraint?
    private var batteryChip: NSButton?
    private var railHideWork: DispatchWorkItem?
    private var trackingView: HoverTrackingView?
    private var resizeOverlay: WindowResizeOverlay?
    private var overlayView: NSView?
    private var overlayDetailsLabel: NSTextField?
    private var overlayDetailsButton: NSButton?
    private var detailsExpanded = false
    private var statusPopover: NSPopover?
    private var metricsPopover: NSPopover?
    var isPresenting: Bool { activeSerial != nil }
    var activeEngineHost: MirrorEngineHost? { engineHost }

    @discardableResult
    func present(
        serial: String, displayName: String? = nil,
        configuration: MirrorSessionConfiguration = .init(),
        onState: ((Int) -> Void)? = nil,
        onFinished: ((Int, String?) -> Void)? = nil
    ) -> Bool {
        precondition(Thread.isMainThread)
        if let window {
            // Same window: if the session is down (disconnected overlay is
            // showing), reconnect in place instead of punting the user to a
            // new window; if it is live, just bring it to the front.
            if engineHost == nil {
                return startSession(
                    serial: serial, configuration: configuration,
                    onState: onState, onFinished: onFinished)
            }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return false
        }
        guard let server = Bundle.main.url(
            forResource: "scrcpy-server", withExtension: nil, subdirectory: "tools")
        else {
            // No window to host an overlay yet; surface via the finish
            // handler so the caller can report it honestly.
            onFinished?(-1, "The bundled mirror server is missing. Reinstall AndroLaunch.")
            return false
        }
        guard AdbBridge.shared.ensureServerHandle() != nil else {
            onFinished?(-1, "The in-process device connection could not start.")
            return false
        }
        serverPath = server.path

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 780),
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.title = configuration.windowTitle ?? displayName ?? "Android"
        // Every click on the mirrored screen belongs to the device. Background
        // dragging would swallow drag gestures and move the host window
        // instead of injecting input; the title strip still moves the window.
        window.isMovableByWindowBackground = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 300, height: 420)
        window.collectionBehavior = [.fullScreenPrimary]
        window.level = configuration.alwaysOnTop ? .floating : .normal
        window.delegate = self

        let frame = NSVisualEffectView(frame: window.contentLayoutRect)
        frame.material = .hudWindow
        frame.blendingMode = .behindWindow
        frame.state = .active
        frame.wantsLayer = true
        frame.layer?.cornerRadius = 20
        frame.layer?.masksToBounds = true
        frame.layer?.borderWidth = 1.0
        frame.layer?.borderColor = NSColor(white: 1.0, alpha: 0.14).cgColor

        let view = MirrorEngineView(frame: frame.bounds)
        view.translatesAutoresizingMaskIntoConstraints = false
        view.wantsLayer = true
        view.layer?.cornerRadius = 14
        view.layer?.masksToBounds = true
        view.layer?.borderWidth = 1.0
        view.layer?.borderColor = NSColor(white: 1.0, alpha: 0.08).cgColor
        frame.addSubview(view)

        surfaceTopConstraint = view.topAnchor.constraint(equalTo: frame.topAnchor, constant: 40)
        surfaceLeftConstraint = view.leftAnchor.constraint(equalTo: frame.leftAnchor, constant: 12)
        surfaceBottomConstraint = view.bottomAnchor.constraint(equalTo: frame.bottomAnchor, constant: -14)
        surfaceRightConstraint = view.rightAnchor.constraint(equalTo: frame.rightAnchor, constant: -64)
        surfaceTopConstraint?.isActive = true
        surfaceLeftConstraint?.isActive = true
        surfaceBottomConstraint?.isActive = true
        surfaceRightConstraint?.isActive = true
        window.contentView = frame
        self.window = window
        self.frameView = frame
        surface = view
        setWindowChromeVisible(true)
        activeSerial = serial
        self.configuration = configuration
        stateHandler = onState
        finishHandler = onFinished
        stopping = false
        videoSize = .zero
        buildChrome(over: frame, surface: view)
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        NSApp.activate(ignoringOtherApps: true)
        // Resolve the chrome constraints before the engine wraps the surface in
        // its SDL window. Otherwise the engine records the surface's pre-layout
        // frame and renders at the wrong viewport, cropping the video.
        frame.layoutSubtreeIfNeeded()
        window.layoutIfNeeded()
        return startSession(
            serial: serial, configuration: configuration,
            onState: onState, onFinished: onFinished)
    }

    /// Starts (or restarts) the engine session inside the existing window.
    /// Used by `present` and by the overlay's Reconnect button.
    private func startSession(
        serial: String,
        configuration: MirrorSessionConfiguration,
        onState: ((Int) -> Void)?,
        onFinished: ((Int, String?) -> Void)?
    ) -> Bool {
        precondition(Thread.isMainThread)
        guard let window, let surface, let serverPath else { return false }
        guard let adb = AdbBridge.shared.ensureServerHandle() else {
            showDisconnected(message: "The in-process device connection could not start.", result: -1)
            return false
        }
        activeSerial = serial
        self.configuration = configuration
        stateHandler = onState
        finishHandler = onFinished
        stopping = false
        lastState = 1
        lastErrorMessage = nil
        videoSize = .zero
        hideDisconnectedOverlay()
        window.subtitle = "Connecting…"

        let host = MirrorEngineHost()
        engineVersion = host.version()
        engineHost = host
        var error: NSString?
        let started = host.startAsync(
            withSerial: serial, serverPath: serverPath, nativeView: surface,
            adbServer: UnsafeMutableRawPointer(adb),
            configuration: configuration.nativeConfiguration(),
            onState: { [weak self] state, name in self?.stateChanged(state, name: name) },
            onFinished: { [weak self] result, message in self?.finished(result, message: message) },
            error: &error)
        guard started else {
            engineHost = nil
            showDisconnected(
                message: (error as String?) ?? "The native mirror could not start.",
                result: -1)
            return false
        }
        window.makeFirstResponder(surface)
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.updateVideoLayout()
        }
        geometryTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        return true
    }

    func stop() {
        guard !stopping else { return }
        stopping = true
        window?.subtitle = "Disconnecting…"
        if engineHost != nil {
            engineHost?.stopAsync()
        } else {
            // Session already down (disconnected overlay): there is no
            // engine finish to wait for, so close straight away.
            cleanup()
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if engineHost != nil {
            // Live session: stop it; `finished` closes the window.
            stop()
            return false
        }
        // Session already down (disconnected overlay): close immediately.
        cleanup()
        return false
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if let surface { window?.makeFirstResponder(surface) }
    }

    func windowDidResize(_ notification: Notification) {
        guard let window, let resizeOverlay else { return }
        window.invalidateCursorRects(for: resizeOverlay)
    }

    private func stateChanged(_ state: Int, name: String) {
        lastState = state
        if !name.isEmpty { lastDeviceName = name }
        switch state {
        case 1:
            hideDisconnectedOverlay()
            window?.subtitle = "Connecting…"
        case 2:
            hideDisconnectedOverlay()
            window?.subtitle = configuration.videoSource == .camera ? "Camera" : "Connected"
            if configuration.windowTitle == nil, !name.isEmpty { window?.title = name }
            topTitleLabel?.stringValue = window?.title ?? name
            refreshBatteryChip()
            if let surface { window?.makeFirstResponder(surface) }
        case 3, 4, 5:
            window?.subtitle = "Disconnected"
            // Do not flash the overlay for a user-initiated stop; the
            // window is closing in that path.
            if !stopping { showDisconnected(message: lastErrorMessage, result: lastResult) }
        default: break
        }
        stateHandler?(state)
    }

    private func updateVideoLayout() {
        guard let window, let size = engineHost?.videoSize,
              size.width > 0, size.height > 0, size != videoSize else { return }
        videoSize = size
        guard !configuration.flexDisplay else { return }
        let padW: CGFloat = 76 // left (12) + right rail (64)
        let padH: CGFloat = 54 // top bar (40) + bottom (14)
        let available = (window.screen ?? NSScreen.main)?.visibleFrame.size
            ?? NSSize(width: 1200, height: 900)
        let ratio = size.width / size.height
        let currentVideoW = max(260, window.contentLayoutRect.width - padW)
        let maxVideoH = available.height - 130 - padH
        let videoH = min(currentVideoW / ratio, maxVideoH)
        let videoW = videoH * ratio
        let totalW = videoW + padW
        let totalH = videoH + padH
        window.contentMinSize = NSSize(
            width: min(220, videoW) + padW,
            height: min(320, 220 / ratio) + padH
        )
        if !window.styleMask.contains(.fullScreen) {
            window.setContentSize(NSSize(width: totalW, height: totalH))
        }
    }

    private func finished(_ result: Int, message: String?) {
        let completion = finishHandler
        let expectedStop = stopping
        lastResult = result
        if let message, !message.isEmpty { lastErrorMessage = message }
        if expectedStop {
            // Deliberate stop (window close / stop()): tear everything down.
            cleanup()
            completion?(result, message)
            return
        }
        if result == 0 {
            // Clean end without a user request: no need to alarm, but keep
            // the window open with the overlay rather than closing it
            // under the user.
            teardownSession()
            showDisconnected(message: nil, result: result)
            completion?(result, message)
            return
        }
        // Unexpected end (disconnect / error): keep the window, show the
        // disconnected overlay, and let Reconnect restart the session in
        // the same window. Connection metadata stays available in Details.
        teardownSession()
        showDisconnected(message: message, result: result)
        completion?(result, message)
    }

    /// Destroys the engine session only; the window, chrome and handlers
    /// survive so Reconnect can restart in place.
    private func teardownSession() {
        geometryTimer?.invalidate()
        geometryTimer = nil
        engineHost?.destroyAsync()
        engineHost = nil
        closePopovers()
        hideRail(immediately: true)
    }

    private func cleanup() {
        teardownSession()
        window?.delegate = nil
        window?.orderOut(nil)
        window?.close()
        window = nil
        frameView = nil
        topTitleLabel = nil
        surface = nil
        trackingView = nil
        resizeOverlay = nil
        railView = nil
        overlayView = nil
        overlayDetailsLabel = nil
        overlayDetailsButton = nil
        statusPopover = nil
        metricsPopover = nil
        activeSerial = nil
        stateHandler = nil
        finishHandler = nil
    }

    // MARK: - Chrome (top bar + side rail + disconnected overlay)

    private func buildChrome(over frame: NSView, surface: MirrorEngineView) {
        let titleLabel = NSTextField(labelWithString: window?.title ?? "Android")
        titleLabel.font = .systemFont(ofSize: 12, weight: .medium)
        titleLabel.textColor = NSColor(white: 1.0, alpha: 0.65)
        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        frame.addSubview(titleLabel)
        titleLabel.centerXAnchor.constraint(equalTo: frame.centerXAnchor).isActive = true
        titleLabel.topAnchor.constraint(equalTo: frame.topAnchor, constant: 11).isActive = true
        titleLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 200).isActive = true
        self.topTitleLabel = titleLabel

        buildDisconnectedOverlay(over: surface)
        buildRail(over: frame)
        // Tracking view last (topmost); it never hit-tests, so video input
        // is unaffected.
        let tracker = HoverTrackingView(frame: frame.bounds)
        tracker.autoresizingMask = [.width, .height]
        tracker.alphaValue = 0.01
        tracker.translatesAutoresizingMaskIntoConstraints = false
        tracker.addTrackingArea(
            NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                owner: tracker, userInfo: nil))
        tracker.onEntered = { [weak self] in self?.pointerEnteredSurface() }
        tracker.onExited = { [weak self] in self?.pointerExitedSurface() }
        tracker.onMoved = { [weak self] in self?.pointerMovedOverSurface() }
        frame.addSubview(tracker)
        tracker.topAnchor.constraint(equalTo: frame.topAnchor).isActive = true
        tracker.bottomAnchor.constraint(equalTo: frame.bottomAnchor).isActive = true
        tracker.leftAnchor.constraint(equalTo: frame.leftAnchor).isActive = true
        tracker.rightAnchor.constraint(equalTo: frame.rightAnchor).isActive = true
        trackingView = tracker

        // Resize band above everything else. It only hit-tests the outer band,
        // so buttons and the video keep their own clicks.
        let overlay = WindowResizeOverlay(frame: frame.bounds)
        overlay.translatesAutoresizingMaskIntoConstraints = false
        frame.addSubview(overlay)
        overlay.topAnchor.constraint(equalTo: frame.topAnchor).isActive = true
        overlay.bottomAnchor.constraint(equalTo: frame.bottomAnchor).isActive = true
        overlay.leftAnchor.constraint(equalTo: frame.leftAnchor).isActive = true
        overlay.rightAnchor.constraint(equalTo: frame.rightAnchor).isActive = true
        resizeOverlay = overlay
    }

    private func buildRail(over frame: NSView) {
        let rail = PassThroughView(frame: NSRect(x: 0, y: 0, width: 64, height: frame.bounds.height))
        rail.translatesAutoresizingMaskIntoConstraints = false
        rail.alphaValue = 0.85
        rail.isHidden = false

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.distribution = .fill
        stack.alignment = .centerX
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.defaultLow, for: .vertical)
        spacer.heightAnchor.constraint(greaterThanOrEqualToConstant: 8).isActive = true

        stack.addArrangedSubview(circleButton(symbol: "wifi", title: "Connection and battery", action: #selector(statusPressed(_:))))
        let chip = batteryChipButton()
        batteryChip = chip
        stack.addArrangedSubview(chip)
        stack.addArrangedSubview(circleButton(symbol: "ellipsis", title: "Mirror menu", action: #selector(menuPressed(_:))))
        stack.addArrangedSubview(spacer)
        stack.addArrangedSubview(circleButton(symbol: "square", title: "Recents", action: #selector(recentsPressed(_:))))
        stack.addArrangedSubview(circleButton(symbol: "circle", title: "Home", action: #selector(homePressed(_:))))
        stack.addArrangedSubview(circleButton(symbol: "triangle", title: "Back", action: #selector(backPressed(_:))))

        rail.addSubview(stack)
        stack.topAnchor.constraint(equalTo: rail.topAnchor).isActive = true
        stack.bottomAnchor.constraint(equalTo: rail.bottomAnchor).isActive = true
        stack.leftAnchor.constraint(equalTo: rail.leftAnchor).isActive = true
        stack.rightAnchor.constraint(equalTo: rail.rightAnchor).isActive = true

        frame.addSubview(rail)
        rail.topAnchor.constraint(equalTo: frame.topAnchor, constant: 40).isActive = true
        rail.bottomAnchor.constraint(equalTo: frame.bottomAnchor, constant: -14).isActive = true
        rail.rightAnchor.constraint(equalTo: frame.rightAnchor).isActive = true
        rail.widthAnchor.constraint(equalToConstant: 64).isActive = true
        railView = rail
    }

    private func circleButton(symbol: String, title: String, action: Selector) -> NSButton {
        let button = FirstMouseButton(
            image: NSImage(systemSymbolName: symbol, accessibilityDescription: title) ?? NSImage(),
            target: self, action: action)
        button.isBordered = false
        button.toolTip = title
        button.contentTintColor = .white
        button.wantsLayer = true
        button.layer?.cornerRadius = 18
        button.layer?.backgroundColor = NSColor(white: 0.14, alpha: 0.92).cgColor
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: 36).isActive = true
        button.heightAnchor.constraint(equalToConstant: 36).isActive = true
        return button
    }

    private func batteryChipButton() -> NSButton {
        let button = FirstMouseButton(title: batteryText(), target: self, action: #selector(statusPressed(_:)))
        button.isBordered = false
        button.toolTip = "Battery"
        button.font = .boldSystemFont(ofSize: 14)
        button.contentTintColor = .white
        button.wantsLayer = true
        button.layer?.cornerRadius = 18
        button.layer?.backgroundColor = NSColor(white: 0.14, alpha: 0.92).cgColor
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: 44).isActive = true
        button.heightAnchor.constraint(equalToConstant: 36).isActive = true
        return button
    }

    private func batteryText() -> String {
        guard let level = currentDevice()?.batteryLevel else { return "—" }
        return "\(level)%"
    }

    private func refreshBatteryChip() {
        batteryChip?.title = batteryText()
    }

    private func buildDisconnectedOverlay(over surface: MirrorEngineView) {
        let overlay = NSView(frame: surface.bounds)
        overlay.autoresizingMask = [.width, .height]
        overlay.wantsLayer = true
        overlay.layer?.backgroundColor = NSColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1).cgColor
        overlay.translatesAutoresizingMaskIntoConstraints = false
        overlay.isHidden = true

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.distribution = .fill
        stack.alignment = .centerX
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false

        // Centered chevron glyph in a rounded chip.
        let chip = NSView()
        chip.wantsLayer = true
        chip.layer?.cornerRadius = 14
        chip.layer?.backgroundColor = NSColor(white: 0.10, alpha: 1).cgColor
        chip.translatesAutoresizingMaskIntoConstraints = false
        chip.widthAnchor.constraint(equalToConstant: 56).isActive = true
        chip.heightAnchor.constraint(equalToConstant: 56).isActive = true
        let glyph = NSImageView(image: NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil) ?? NSImage())
        glyph.contentTintColor = NSColor.white
        glyph.translatesAutoresizingMaskIntoConstraints = false
        chip.addSubview(glyph)
        glyph.centerXAnchor.constraint(equalTo: chip.centerXAnchor).isActive = true
        glyph.centerYAnchor.constraint(equalTo: chip.centerYAnchor).isActive = true
        glyph.widthAnchor.constraint(equalToConstant: 28).isActive = true
        glyph.heightAnchor.constraint(equalToConstant: 28).isActive = true

        let headline = NSTextField(labelWithString: "Disconnected")
        headline.font = .boldSystemFont(ofSize: 20)
        headline.textColor = .white
        headline.alignment = .center

        let body = NSTextField(
            labelWithString: "The phone connection was lost. Check your phone, then reconnect.")
        body.font = .systemFont(ofSize: 13)
        body.textColor = NSColor(white: 0.62, alpha: 1)
        body.alignment = .center
        body.lineBreakMode = .byWordWrapping
        body.preferredMaxLayoutWidth = 300

        let reconnect = FirstMouseButton(title: "Reconnect", target: self, action: #selector(reconnectPressed))
        reconnect.isBordered = false
        reconnect.wantsLayer = true
        reconnect.layer?.cornerRadius = 8
        reconnect.layer?.masksToBounds = true
        reconnect.layer?.backgroundColor = NSColor.systemPurple.cgColor
        reconnect.font = .boldSystemFont(ofSize: 13)
        reconnect.attributedTitle = NSAttributedString(
            string: "Reconnect",
            attributes: [
                .foregroundColor: NSColor.white,
                .font: NSFont.boldSystemFont(ofSize: 13),
            ])
        reconnect.translatesAutoresizingMaskIntoConstraints = false
        reconnect.widthAnchor.constraint(greaterThanOrEqualToConstant: 140).isActive = true
        reconnect.heightAnchor.constraint(equalToConstant: 32).isActive = true

        let details = FirstMouseButton(title: "Details ▾", target: self, action: #selector(detailsPressed))
        details.isBordered = false
        details.font = .systemFont(ofSize: 12)
        details.attributedTitle = NSAttributedString(
            string: "Details ▾",
            attributes: [
                .foregroundColor: NSColor(white: 0.55, alpha: 1),
                .font: NSFont.systemFont(ofSize: 12),
            ])
        let detailsText = NSTextField(labelWithString: "")
        detailsText.font = .systemFont(ofSize: 11)
        detailsText.textColor = NSColor(white: 0.50, alpha: 1)
        detailsText.alignment = .center
        detailsText.lineBreakMode = .byWordWrapping
        detailsText.preferredMaxLayoutWidth = 320
        detailsText.isHidden = true

        for view in [chip, headline, body, reconnect, details, detailsText] {
            stack.addArrangedSubview(view)
        }
        overlay.addSubview(stack)
        stack.centerXAnchor.constraint(equalTo: overlay.centerXAnchor).isActive = true
        stack.centerYAnchor.constraint(equalTo: overlay.centerYAnchor).isActive = true

        surface.addSubview(overlay)
        overlay.topAnchor.constraint(equalTo: surface.topAnchor).isActive = true
        overlay.bottomAnchor.constraint(equalTo: surface.bottomAnchor).isActive = true
        overlay.leftAnchor.constraint(equalTo: surface.leftAnchor).isActive = true
        overlay.rightAnchor.constraint(equalTo: surface.rightAnchor).isActive = true

        overlayView = overlay
        overlayDetailsLabel = detailsText
        overlayDetailsButton = details
        detailsExpanded = false
    }

    private func showDisconnected(message: String?, result: Int) {
        guard let overlay = overlayView else { return }
        lastResult = result
        if let message, !message.isEmpty { lastErrorMessage = message }
        detailsExpanded = false
        overlayDetailsButton?.attributedTitle = NSAttributedString(
            string: "Details ▾",
            attributes: [
                .foregroundColor: NSColor(white: 0.55, alpha: 1),
                .font: NSFont.systemFont(ofSize: 12),
            ])
        overlayDetailsLabel?.isHidden = true
        let device = lastDeviceName.isEmpty ? (window?.title ?? "") : lastDeviceName
        let error = lastErrorMessage ?? "No error was reported by the engine."
        overlayDetailsLabel?.stringValue = """
            Error: \(error)
            Result: \(result) · State: \(lastState) · Serial: \(activeSerial ?? "—")
            Device: \(device.isEmpty ? "—" : device) · Engine: \(engineVersion.isEmpty ? "—" : engineVersion)
            """
        overlay.isHidden = false
        setChromeExpanded(true)
        showRail()
    }

    private func hideDisconnectedOverlay() {
        overlayView?.isHidden = true
    }


    // MARK: - Hover show/hide

    private func pointerEnteredSurface() {
#if DEBUG
        NSLog("[MirrorChrome] hover enter rail=%@", railView == nil ? "nil" : "present")
#endif
        railHideWork?.cancel()
        railHideWork = nil
        setChromeExpanded(true)
        showRail()
    }

    private func pointerMovedOverSurface() {
        railHideWork?.cancel()
        railHideWork = nil
        showRail()
    }

    private func pointerExitedSurface() {
        scheduleRailHide()
    }

    private func scheduleRailHide() {
        railHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.statusPopover?.isShown == true || self.metricsPopover?.isShown == true {
                self.scheduleRailHide()
                return
            }
            self.hideRail()
            self.setChromeExpanded(false)
        }
        railHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private func showRail() {
        guard let rail = railView else { return }
        railVisible = true
        refreshBatteryChip()
        rail.isHidden = false
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            rail.alphaValue = 1.0
        }
    }

    private func hideRail(immediately: Bool = false) {
        guard let rail = railView else { return }
        railVisible = false
        railHideWork?.cancel()
        railHideWork = nil
        if immediately {
            rail.alphaValue = 0.85
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            rail.alphaValue = 0.85
        }
    }

    private func setWindowChromeVisible(_ visible: Bool) {
        window?.standardWindowButton(.closeButton)?.isHidden = !visible
        window?.standardWindowButton(.miniaturizeButton)?.isHidden = !visible
        window?.standardWindowButton(.zoomButton)?.isHidden = !visible
    }

    private func setChromeExpanded(_ expanded: Bool) {
        chromeExpanded = expanded
    }

    private func closePopovers() {
        statusPopover?.performClose(nil)
        metricsPopover?.performClose(nil)
    }

    // MARK: - Rail actions

    @objc private func backPressed(_ sender: NSButton) { navigate(4) }
    @objc private func homePressed(_ sender: NSButton) { navigate(3) }
    @objc private func recentsPressed(_ sender: NSButton) { navigate(187) }

    private func navigate(_ keycode: Int) {
#if DEBUG
        NSLog("[MirrorNav] keyevent %d activeSerial=%@", keycode, activeSerial ?? "nil")
#endif
        if let host = engineHost, host.state == 2 {
            let handled: Bool
            switch keycode {
            case 3: handled = host.navigateHome()
            case 4: handled = host.navigateBack()
            case 187: handled = host.navigateRecents()
            default: handled = host.injectKeycode(UInt16(keycode))
            }
            if handled {
#if DEBUG
                NSLog("[MirrorNav] keyevent %d injected directly into scrcpy controller", keycode)
#endif
                return
            }
        }
        guard let serial = activeSerial else { return }
        AdbBridge.shared.shell(serial: serial, command: "input keyevent \(keycode)") { [weak self] result in
#if DEBUG
            switch result {
            case .success:
                NSLog("[MirrorNav] keyevent %d delivered", keycode)
            case .failure(let error):
                NSLog("[MirrorNav] keyevent %d failed: %@", keycode, error.localizedDescription)
            }
#endif
            if case .failure(let error) = result {
                DispatchQueue.main.async {
                    self?.lastActionError = error.localizedDescription
                }
            }
        }
    }

    private func currentDevice() -> AndroidDevice? {
        guard let activeSerial else { return nil }
        return HubStore.shared.devices.first { $0.id == activeSerial }
    }

    @objc private func statusPressed(_ sender: NSButton) {
#if DEBUG
        NSLog("[MirrorStatus] pressed activeSerial=%@", activeSerial ?? "nil")
#endif
        let popover = statusPopover ?? NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = NSViewController()
        popover.contentViewController?.view = statusView()
        statusPopover = popover
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minX)
        railHideWork?.cancel()
        railHideWork = nil
    }

    @objc private func metricsPressed(_ sender: NSButton) {
        let popover = metricsPopover ?? NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = NSViewController()
        popover.contentViewController?.view = metricsView()
        metricsPopover = popover
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minX)
        railHideWork?.cancel()
        railHideWork = nil
    }

    private func statusView() -> NSView {
        let device = currentDevice()
        let stateText: String
        switch lastState {
        case 2: stateText = "Connected"
        case 1: stateText = "Connecting"
        default: stateText = "Disconnected"
        }
        let transport = (device?.isWirelessTransport == true) ? "Wi-Fi" : "USB"
        let battery: (String, String) = {
            guard let level = device?.batteryLevel else { return ("battery.0percent", "Battery —") }
            let charging = device?.isCharging == true
            let symbol: String
            if charging { symbol = "battery.100percent.bolt" }
            else if level >= 90 { symbol = "battery.100percent" }
            else if level >= 60 { symbol = "battery.75percent" }
            else if level >= 35 { symbol = "battery.50percent" }
            else if level >= 15 { symbol = "battery.25percent" }
            else { symbol = "battery.0percent" }
            let text = charging ? "Battery \(level)% · Charging" : "Battery \(level)%"
            return (symbol, text)
        }()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.distribution = .fill
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        stack.addArrangedSubview(infoRow(symbol: device?.isWirelessTransport == true ? "wifi" : "cable.connector",
                                        text: "\(transport) · \(stateText)"))
        stack.addArrangedSubview(infoRow(symbol: battery.0, text: battery.1))
        if let name = device?.name, !name.isEmpty {
            stack.addArrangedSubview(infoRow(symbol: "iphone.gen3", text: name))
        }
        stack.addArrangedSubview(infoRow(symbol: "arrow.up.arrow.down", text: "Traffic: not measured in this build"))
        if let error = lastActionError, !error.isEmpty {
            stack.addArrangedSubview(infoRow(symbol: "exclamationmark.triangle", text: error))
        }
        stack.widthAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true
        return stack
    }

    private func metricsView() -> NSView {
        let device = currentDevice()
        let size = engineHost?.videoSize ?? .zero
        let videoText = size.width > 0 ? "Video \(Int(size.width))×\(Int(size.height))" : "Video —"
        let androidText: String = {
            var parts: [String] = []
            if let version = device?.androidVersion, !version.isEmpty { parts.append("Android \(version)") }
            if let api = device?.apiLevel, !api.isEmpty { parts.append("API \(api)") }
            return parts.isEmpty ? "Android —" : parts.joined(separator: " · ")
        }()
        let stateText: String
        switch lastState {
        case 2: stateText = "Streaming"
        case 1: stateText = "Connecting"
        default: stateText = "Disconnected"
        }
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.distribution = .fill
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        stack.addArrangedSubview(infoRow(symbol: "video.fill", text: videoText))
        stack.addArrangedSubview(infoRow(symbol: "antenna.radiowaves.left.and.right", text: stateText))
        stack.addArrangedSubview(infoRow(symbol: "iphone.gen3", text: androidText))
        stack.addArrangedSubview(infoRow(symbol: "cpu", text: engineVersion.isEmpty ? "Engine —" : engineVersion))
        if configuration.maxFPS > 0 {
            stack.addArrangedSubview(infoRow(symbol: "gauge", text: "Up to \(configuration.maxFPS) fps"))
        }
        stack.widthAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true
        return stack
    }

    private func infoRow(symbol: String, text: String) -> NSView {
        let row = NSView()
        let image = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        image.imageScaling = .scaleProportionallyDown
        image.contentTintColor = NSColor(white: 0.6, alpha: 1)
        image.translatesAutoresizingMaskIntoConstraints = false
        image.widthAnchor.constraint(equalToConstant: 16).isActive = true
        image.heightAnchor.constraint(equalToConstant: 16).isActive = true
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 12)
        label.textColor = NSColor(white: 0.92, alpha: 1)
        label.lineBreakMode = .byWordWrapping
        label.preferredMaxLayoutWidth = 240
        label.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(image)
        row.addSubview(label)
        image.leftAnchor.constraint(equalTo: row.leftAnchor).isActive = true
        image.centerYAnchor.constraint(equalTo: row.centerYAnchor).isActive = true
        label.leftAnchor.constraint(equalTo: image.rightAnchor, constant: 8).isActive = true
        label.rightAnchor.constraint(equalTo: row.rightAnchor).isActive = true
        label.centerYAnchor.constraint(equalTo: row.centerYAnchor).isActive = true
        label.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor).isActive = true
        label.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor).isActive = true
        return row
    }

    // MARK: - Mirror menu (real actions via MirrorControlsController)

    @objc private func menuPressed(_ sender: NSButton) {
#if DEBUG
        NSLog("[MirrorMenu] pressed activeSerial=%@", activeSerial ?? "nil")
#endif
        guard activeSerial != nil else { return }
        let controller = MirrorControlsController.shared
        controller.select(deviceID: activeSerial!)
        let menu = NSMenu()

        func toggle(
            _ title: String, on: Bool,
            action: Selector
        ) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.state = on ? .on : .off
            return item
        }
        func action(_ title: String, action: Selector) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            return item
        }

        menu.addItem(toggle("Audio Forwarding", on: controller.options.audioForwarding, action: #selector(menuAudio(_:))))
        menu.addItem(toggle("Pin Window", on: controller.options.alwaysOnTop, action: #selector(menuPin(_:))))
        menu.addItem(toggle("Use with Screen Off", on: controller.options.screenOff, action: #selector(menuScreenOff(_:))))
        menu.addItem(toggle("Clipboard", on: controller.options.clipboard, action: #selector(menuClipboard(_:))))
        menu.addItem(action("Screenshot", action: #selector(menuScreenshot(_:))))
        menu.addItem(action("Record", action: #selector(menuRecord(_:))))
        menu.addItem(toggle("Use Mac Keyboard", on: controller.options.macKeyboard, action: #selector(menuKeyboard(_:))))

        menu.popUp(
            positioning: nil,
            at: NSPoint(x: 0, y: sender.bounds.midY),
            in: sender)
    }

    private func controls() -> MirrorControlsController? {
        guard let activeSerial else { return nil }
        let controller = MirrorControlsController.shared
        controller.select(deviceID: activeSerial)
        return controller
    }

    @objc private func menuAudio(_ sender: NSMenuItem) {
        guard let controller = controls() else { return }
        controller.setAudioForwarding(!controller.options.audioForwarding)
        configuration.audio = controller.options.audioForwarding
        controller.applyMirrorOptions()
    }

    @objc private func menuPin(_ sender: NSMenuItem) {
        guard let controller = controls() else { return }
        controller.setAlwaysOnTop(!controller.options.alwaysOnTop)
        configuration.alwaysOnTop = controller.options.alwaysOnTop
        // Host-side level applies immediately; no engine restart needed.
        window?.level = controller.options.alwaysOnTop ? .floating : .normal
    }

    @objc private func menuScreenOff(_ sender: NSMenuItem) {
        guard let controller = controls() else { return }
        controller.setScreenOff(!controller.options.screenOff)
        configuration.screenOff = controller.options.screenOff
        controller.applyMirrorOptions()
    }

    @objc private func menuClipboard(_ sender: NSMenuItem) {
        guard let controller = controls() else { return }
        controller.toggleClipboard()
        configuration.clipboardAutosync = controller.options.clipboard
        controller.applyMirrorOptions()
    }

    @objc private func menuScreenshot(_ sender: NSMenuItem) {
        controls()?.screenshot()
    }

    @objc private func menuRecord(_ sender: NSMenuItem) {
        controls()?.startOrStopRecording()
    }

    @objc private func menuKeyboard(_ sender: NSMenuItem) {
        guard let controller = controls() else { return }
        controller.setMacKeyboard(!controller.options.macKeyboard)
        configuration.macKeyboard = controller.options.macKeyboard
        controller.applyMirrorOptions()
    }

    // MARK: - Overlay actions

    @objc private func reconnectPressed() {
        guard let serial = activeSerial else { return }
        _ = startSession(
            serial: serial, configuration: configuration,
            onState: stateHandler, onFinished: finishHandler)
    }

    @objc private func detailsPressed() {
        detailsExpanded.toggle()
        let text = detailsExpanded ? "Details ▴" : "Details ▾"
        overlayDetailsButton?.attributedTitle = NSAttributedString(
            string: text,
            attributes: [
                .foregroundColor: NSColor(white: 0.55, alpha: 1),
                .font: NSFont.systemFont(ofSize: 12),
            ])
        overlayDetailsLabel?.isHidden = !detailsExpanded
    }
}
