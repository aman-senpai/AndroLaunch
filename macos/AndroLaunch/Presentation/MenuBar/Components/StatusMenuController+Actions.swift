//
//  StatusMenuController+Actions.swift
//  AndroLaunch
//
//  Created by AndroLaunch on 11/29/25.
//

import AppKit
import SwiftUI

extension StatusMenuController {

    private func actionDeviceID(_ sender: Any) -> String? {
        if let item = sender as? NSMenuItem {
            return item.representedObject as? String
        }
        return (sender as? DeviceActionButton)?.deviceID
    }
    
    @objc func refreshDevices() {
        viewModel.refresh()
        currentDeviceID = nil
    }
    
    @objc func refreshApps(_ sender: NSButton) {
        // Use custom button class or check sender
        if let refreshButton = sender as? DeviceActionButton, let deviceID = refreshButton.deviceID {
             currentDeviceID = deviceID
             viewModel.forceRefreshApps(for: deviceID)
             // Do NOT cancel tracking to keep menu open
        }
    }
    
    @objc func mirrorDevice(_ sender: Any) {
        var deviceID: String?
        
        if let deviceButton = sender as? DeviceActionButton {
            deviceID = deviceButton.deviceID
        } else if let menuItem = sender as? NSMenuItem, let id = menuItem.representedObject as? String {
            deviceID = id
        }
        
        if let deviceID = deviceID {
             viewModel.mirrorDevice(deviceID: deviceID)
             if let menu = statusItem.menu { menu.cancelTracking() }
        }
    }
    
    @objc func disconnectDevice(_ sender: Any) {
        if let deviceID = actionDeviceID(sender) {
            viewModel.disconnectDevice(deviceID: deviceID)
            if let menu = statusItem.menu { menu.cancelTracking() }
        }
    }
    
    @objc func installAPK(_ sender: Any) {
        if let deviceID = actionDeviceID(sender) {
            let openPanel = NSOpenPanel()
            let deviceName = viewModel.devices.first(where: { $0.id == deviceID })?.name ?? "Android device"
            openPanel.title = "Install APK on \(deviceName)"
            openPanel.message = "Target device: \(deviceName) (\(deviceID)). Choose an APK from a source you trust."
            openPanel.showsHiddenFiles = false
            openPanel.canChooseDirectories = false
            openPanel.canCreateDirectories = false
            openPanel.allowsMultipleSelection = false
            openPanel.allowedContentTypes = [.init(filenameExtension: "apk")!]
            
            // Bring open panel to front
            NSApp.activate(ignoringOtherApps: true)
            
            openPanel.begin { [weak self] (result) in
                if result == .OK {
                    if let url = openPanel.url {
                        self?.viewModel.installAPK(deviceID: deviceID, apkPath: url.path)
                        // Close menu after selection
                        if let menu = self?.statusItem.menu { menu.cancelTracking() }
                    }
                }
            }
        }
    }
    
    @objc func launchShell(_ sender: Any) {
        guard let deviceID = actionDeviceID(sender) else { return }
        presentNativeShellWindow(deviceID: deviceID)
        if let menu = statusItem.menu { menu.cancelTracking() }
    }
    
    @objc func launchLogcat(_ sender: Any) {
        guard let deviceID = actionDeviceID(sender) else { return }
        presentLogcatWindow(deviceID: deviceID)
        if let menu = statusItem.menu { menu.cancelTracking() }
    }
    
    @objc func mirrorCamera(_ sender: Any) {
        if let deviceID = actionDeviceID(sender) {
            viewModel.mirrorCamera(deviceID: deviceID)
            if let menu = statusItem.menu { menu.cancelTracking() }
        }
    }
    
    // MARK: - Shell Command Actions
    
    @objc func manageShellCommands(_ sender: NSMenuItem) {
        if manageCommandsWindow == nil {
            let manageView = ManageCommandsView(viewModel: viewModel)
            let hostingController = NSHostingController(rootView: manageView)
            
            let window = NSWindow(contentViewController: hostingController)
            window.title = "Commands"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.center()
            window.isReleasedWhenClosed = false
            self.manageCommandsWindow = window
        }
        
        manageCommandsWindow?.center() // Center again to be sure
        manageCommandsWindow?.makeKeyAndOrderFront(nil)
        manageCommandsWindow?.orderFrontRegardless()
        
        // Force app activation - using standard API
        NSApp.activate(ignoringOtherApps: true)
    }
    
    @objc func openEmulatorManager(_ sender: NSMenuItem) {
        if emulatorManagerWindow == nil {
            let container = DependencyContainer.shared
            let managerView = EmulatorManagerView(viewModel: container.emulatorManagerViewModel)
            let hostingController = NSHostingController(rootView: managerView)
            
            let window = NSWindow(contentViewController: hostingController)
            window.title = "Emulator Manager"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.center()
            window.isReleasedWhenClosed = false
            self.emulatorManagerWindow = window
        }
        
        emulatorManagerWindow?.center()
        emulatorManagerWindow?.makeKeyAndOrderFront(nil)
        emulatorManagerWindow?.orderFrontRegardless()
        
        NSApp.activate(ignoringOtherApps: true)
    }
    
    @objc func executeSavedShellCommand(_ sender: NSMenuItem) {
        guard let wrapper = sender.representedObject as? ShellCommandWrapper else { return }
        let command = wrapper.command
        let deviceID = wrapper.deviceID

        if command.isHostCommand {
            // `adb …` host commands run through the in-process adb library
            // via MenuViewModel; other host commands are genuine macOS
            // commands. Neither path spawns an `adb` executable.
            viewModel.runHostShellCommand(command.command, for: deviceID)
            return
        }

        if command.isBackground {
            viewModel.runBackgroundShellCommand(command.command, for: deviceID)
        } else {
            launchSpecificShellCommand(deviceID: deviceID, command: command.command)
        }
    }
    
    private func launchSpecificShellCommand(deviceID: String, command: String) {
        presentNativeShellWindow(deviceID: deviceID, initialCommand: command, autoRun: true)
    }

    // MARK: - Native shell / logcat windows

    private func presentNativeShellWindow(deviceID: String, initialCommand: String = "", autoRun: Bool = false) {
        if let existingWindow = shellWindows[deviceID] {
            existingWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let shellView = NativeShellView(
            deviceID: deviceID, initialCommand: initialCommand, autoRun: autoRun)
        let hostingController = NSHostingController(rootView: shellView)

        let window = NSWindow(contentViewController: hostingController)
        window.title = "ADB Shell - \(deviceID)"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.center()
        window.isReleasedWhenClosed = false

        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: nil
        ) { [weak self] _ in
            self?.shellWindows.removeValue(forKey: deviceID)
        }

        shellWindows[deviceID] = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func presentLogcatWindow(deviceID: String) {
        if let existingWindow = logcatWindows[deviceID] {
            existingWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let logcatView = NativeLogcatView(deviceID: deviceID)
        let hostingController = NSHostingController(rootView: logcatView)

        let window = NSWindow(contentViewController: hostingController)
        window.title = "Logcat - \(deviceID)"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.center()
        window.isReleasedWhenClosed = false

        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: nil
        ) { [weak self] _ in
            self?.logcatWindows.removeValue(forKey: deviceID)
        }

        logcatWindows[deviceID] = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }


    @objc func openGitHub() {
        if let url = URL(string: "https://github.com/aman-senpai/AndroLaunch") {
            NSWorkspace.shared.open(url)
        }
    }
    
    @objc func pairDeviceWirelessly() {
        if pairingWindow == nil {
            let pairingView = PairingView()
            let hostingController = NSHostingController(rootView: pairingView)
            
            let window = NSWindow(contentViewController: hostingController)
            window.title = "Pair Device"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.center()
            window.isReleasedWhenClosed = false
            
            self.pairingWindow = window
        }
        
        pairingWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Previous Device Actions

    func configurePreviousDeviceSubmenu(_ submenu: NSMenu, previousDevice: PreviousDevice) {
        let isConnecting = viewModel.connectingDeviceID == previousDevice.serialNumber

        let connectTitle = isConnecting ? "Connecting..." : "Connect"
        let connectItem = NSMenuItem(title: connectTitle, action: #selector(connectPreviousDevice(_:)), keyEquivalent: "")
        connectItem.target = self
        connectItem.isEnabled = !isConnecting
        connectItem.representedObject = previousDevice
        connectItem.image = NSImage(systemSymbolName: isConnecting ? "arrow.triangle.2.circlepath" : "link", accessibilityDescription: "Connect")
        connectItem.image?.size = NSSize(width: 16, height: 16)
        submenu.addItem(connectItem)

        submenu.addItem(NSMenuItem.separator())

        let removeItem = NSMenuItem(title: "Remove", action: #selector(removePreviousDevice(_:)), keyEquivalent: "")
        removeItem.target = self
        removeItem.representedObject = previousDevice
        removeItem.image = NSImage(systemSymbolName: "trash", accessibilityDescription: "Remove")
        removeItem.image?.size = NSSize(width: 16, height: 16)
        submenu.addItem(removeItem)
    }

    @objc func connectPreviousDevice(_ sender: NSMenuItem) {
        guard let prevDevice = sender.representedObject as? PreviousDevice else { return }
        viewModel.connectToPreviousDevice(prevDevice)
        if let menu = statusItem.menu { menu.cancelTracking() }
    }

    @objc func removePreviousDevice(_ sender: NSMenuItem) {
        guard let prevDevice = sender.representedObject as? PreviousDevice else { return }
        viewModel.removePreviousDevice(serialNumber: prevDevice.serialNumber)
        rebuildMenu()
    }
    
    @objc func toggleAudio(_ sender: NSMenuItem) {
        guard let deviceID = sender.representedObject as? String else { return }
        viewModel.toggleAudio(for: deviceID)
        // Update menu item state
        sender.state = viewModel.isAudioEnabled(for: deviceID) ? .on : .off
    }
    
    @objc func toggleClipboard(_ sender: NSMenuItem) {
        guard let deviceID = sender.representedObject as? String else { return }
        viewModel.toggleClipboard(for: deviceID)
        // Update menu item state
        sender.state = viewModel.isClipboardEnabled(for: deviceID) ? .on : .off
    }
    
    @objc func openFileExplorer(_ sender: Any) {
        var deviceID: String?
        if let button = sender as? DeviceActionButton {
            deviceID = button.deviceID
        } else if let item = sender as? NSMenuItem {
            deviceID = item.representedObject as? String
        }
        
        guard let deviceID = deviceID else { return }
        
        // If window already exists, bring it to front
        if let existingWindow = fileExplorerWindows[deviceID] {
            existingWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        
        // Create new window
        let explorerViewModel = FileExplorerViewModel(repository: viewModel.repository, deviceID: deviceID)
        let explorerView = FileExplorerView(viewModel: explorerViewModel)
        let hostingController = NSHostingController(rootView: explorerView)
        
        let window = NSWindow(contentViewController: hostingController)
        window.title = "File Explorer - \(deviceID)"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.minSize = NSSize(width: 800, height: 500)
        window.center()
        window.isReleasedWhenClosed = false
        
        // Remove from map when closed
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: nil) { [weak self] _ in
            self?.fileExplorerWindows.removeValue(forKey: deviceID)
        }
        
        fileExplorerWindows[deviceID] = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        
        if let menu = statusItem.menu { menu.cancelTracking() }
    }
}
