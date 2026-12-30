//
//  StatusMenuController+AppList.swift
//  AndroLaunch
//
//  Created by AndroLaunch on 11/29/25.
//

import AppKit
import UserNotifications

extension StatusMenuController {

    // Helper struct for actions
    struct AppActionData {
        let app: AndroidApp
        let deviceID: String
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let searchField = obj.object as? DeviceSearchField,
              let deviceID = searchField.deviceID else { return }

        let searchText = searchField.stringValue.lowercased()
        updateAppMenuItems(for: deviceID, filter: searchText)
    }

    private func updateAppMenuItems(for deviceID: String, filter: String) {
        guard let menu = statusItem.menu,
              let deviceItem = menu.items.first(where: { ($0.representedObject as? String) == deviceID }),
              let submenu = deviceItem.submenu else { return }

        var startIndex = -1
        for (index, item) in submenu.items.enumerated() {
            if item.view is SearchMenuItemView {
                startIndex = index + 1
                break
            }
        }

        guard startIndex != -1 else { return }

        let endIndex = submenu.items.count - 1

        if startIndex < endIndex {
            let countToRemove = endIndex - startIndex
            for _ in 0..<countToRemove {
                submenu.removeItem(at: startIndex)
            }
        }

        // 3. Add filtered apps
        let apps = viewModel.deviceApps[deviceID] ?? []
        let filteredApps: [AndroidApp]
        if filter.isEmpty {
            filteredApps = apps
        } else {
            let searchTerms = filter.lowercased().split(separator: " ")
            filteredApps = apps.filter { app in
                let appName = app.name.lowercased()
                let appId = app.id.lowercased()
                return searchTerms.allSatisfy { term in
                    appName.contains(term) || appId.contains(term)
                }
            }
        }

        // Insert items at startIndex
        for (offset, app) in filteredApps.enumerated() {
            let appItem = createAppMenuItem(app: app, deviceID: deviceID)
            submenu.insertItem(appItem, at: startIndex + offset)
        }
    }

    func createAppMenuItem(app: AndroidApp, deviceID: String) -> NSMenuItem {
        let item = NSMenuItem(title: app.name, action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: AppIconMapper.getIconName(for: app), accessibilityDescription: nil)
        item.image?.size = NSSize(width: 16, height: 16)

        let submenu = NSMenu()

        // Launch
        let launchItem = NSMenuItem(title: "Launch", action: #selector(launchAppAction(_:)), keyEquivalent: "")
        launchItem.target = self
        launchItem.representedObject = AppActionData(app: app, deviceID: deviceID)
        launchItem.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: "Launch")
        submenu.addItem(launchItem)

        submenu.addItem(NSMenuItem.separator())

        // Clear Data
        let clearDataItem = NSMenuItem(title: "Clear Data", action: #selector(clearDataAction(_:)), keyEquivalent: "")
        clearDataItem.target = self
        clearDataItem.representedObject = AppActionData(app: app, deviceID: deviceID)
        clearDataItem.image = NSImage(systemSymbolName: "trash.slash", accessibilityDescription: "Clear Data")
        submenu.addItem(clearDataItem)

        // Get Version
        let getVersionItem = NSMenuItem(title: "Get Version", action: #selector(getAppVersionAction(_:)), keyEquivalent: "")
        getVersionItem.target = self
        getVersionItem.representedObject = AppActionData(app: app, deviceID: deviceID)
        getVersionItem.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: "Get Version")
        submenu.addItem(getVersionItem)

        // Get Permissions
        let getPermissionsItem = NSMenuItem(title: "Permissions", action: #selector(getAppPermissionsAction(_:)), keyEquivalent: "")
        getPermissionsItem.target = self
        getPermissionsItem.representedObject = AppActionData(app: app, deviceID: deviceID)
        getPermissionsItem.image = NSImage(systemSymbolName: "lock.shield", accessibilityDescription: "Permissions")
        submenu.addItem(getPermissionsItem)

        // Get APK
        let getAPKItem = NSMenuItem(title: "Get APK", action: #selector(getAPKAction(_:)), keyEquivalent: "")
        getAPKItem.target = self
        getAPKItem.representedObject = AppActionData(app: app, deviceID: deviceID)
        getAPKItem.image = NSImage(systemSymbolName: "arrow.down.doc", accessibilityDescription: "Get APK")
        submenu.addItem(getAPKItem)

        submenu.addItem(NSMenuItem.separator())

        // Uninstall
        let uninstallItem = NSMenuItem(title: "Uninstall", action: #selector(uninstallAction(_:)), keyEquivalent: "")
        uninstallItem.target = self
        uninstallItem.representedObject = AppActionData(app: app, deviceID: deviceID)
        uninstallItem.image = NSImage(systemSymbolName: "trash", accessibilityDescription: "Uninstall")
        submenu.addItem(uninstallItem)

        item.submenu = submenu
        return item
    }

    @objc func launchAppAction(_ sender: NSMenuItem) {
        guard let data = sender.representedObject as? AppActionData else { return }
        launchApp(deviceID: data.deviceID, appID: data.app.id, appName: data.app.name)
    }

    @objc func clearDataAction(_ sender: NSMenuItem) {
        guard let data = sender.representedObject as? AppActionData else { return }
        clearAppData(deviceID: data.deviceID, app: data.app)
    }

    @objc func uninstallAction(_ sender: NSMenuItem) {
        guard let data = sender.representedObject as? AppActionData else { return }
        uninstallApp(deviceID: data.deviceID, app: data.app)
    }

    @objc func getAppVersionAction(_ sender: NSMenuItem) {
        guard let data = sender.representedObject as? AppActionData else { return }
        getAppVersion(deviceID: data.deviceID, app: data.app)
    }

    @objc func getAppPermissionsAction(_ sender: NSMenuItem) {
        guard let data = sender.representedObject as? AppActionData else { return }
        getAppPermissions(deviceID: data.deviceID, app: data.app)
    }

    @objc func getAPKAction(_ sender: NSMenuItem) {
        guard let data = sender.representedObject as? AppActionData else { return }
        getAPK(deviceID: data.deviceID, app: data.app)
    }

    private func launchApp(deviceID: String, appID: String, appName: String) {
        viewModel.launchApp(packageID: appID, deviceID: deviceID, appName: appName)
        NSApp.stopModal()
    }

    func uninstallApp(deviceID: String, app: AndroidApp) {
        let alert = NSAlert()
        alert.messageText = "Uninstall \(app.name)?"
        alert.informativeText = "Are you sure you want to uninstall this app? This action cannot be undone."
        alert.addButton(withTitle: "Uninstall")
        alert.addButton(withTitle: "Cancel")
        alert.alertStyle = .warning

        // Bring alert to front
        NSApp.activate(ignoringOtherApps: true)

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            viewModel.uninstallApp(deviceID: deviceID, packageID: app.id)
        }
    }

    func clearAppData(deviceID: String, app: AndroidApp) {
        let alert = NSAlert()
        alert.messageText = "Clear Data for \(app.name)?"
        alert.informativeText = "Are you sure you want to clear all data for this app? This includes accounts, settings, and files. This action cannot be undone."
        alert.addButton(withTitle: "Clear Data")
        alert.addButton(withTitle: "Cancel")
        alert.alertStyle = .warning

        // Bring alert to front
        NSApp.activate(ignoringOtherApps: true)

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            viewModel.repository.clearAppData(deviceID: deviceID, packageID: app.id)
        }
    }

    func getAppVersion(deviceID: String, app: AndroidApp) {
        queryAppPackage(deviceID: deviceID, app: app, title: "Version", keyword: "version")
    }

    func getAppPermissions(deviceID: String, app: AndroidApp) {
        queryAppPackage(
            deviceID: deviceID, app: app, title: "Permissions", keyword: "permission")
    }

    /// Reads the package dump over the in-process bridge and shows the matching
    /// lines in an alert; the old path opened Terminal and spawned `adb`.
    private func queryAppPackage(
        deviceID: String, app: AndroidApp, title: String, keyword: String
    ) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let message: String
            do {
                let result = try AdbBridge.shared.shellOutputSynchronously(
                    serial: deviceID, command: "dumpsys package \(app.id)", timeout: 25)
                let lines = result.stdoutText
                    .components(separatedBy: .newlines)
                    .filter { $0.lowercased().contains(keyword) }
                message =
                    lines.isEmpty
                    ? "No \(title.lowercased()) information was reported for \(app.id)."
                    : lines.joined(separator: "\n")
                DispatchQueue.main.async {
                    self.presentAppQuery(title: "\(app.name) — \(title)", text: message)
                }
            } catch {
                DispatchQueue.main.async {
                    self.viewModel.sendNotification(
                        title: "\(title) Unavailable",
                        body: "Could not read \(app.name) from \(deviceID): "
                            + error.localizedDescription)
                }
            }
        }
    }

    private func presentAppQuery(title: String, text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = String(text.prefix(6000))
        alert.addButton(withTitle: "Copy")
        alert.addButton(withTitle: "Close")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
        }
    }

    func getAPK(deviceID: String, app: AndroidApp) {
        let savePanel = NSSavePanel()
        savePanel.title = "Save APK"
        savePanel.nameFieldStringValue = "\(app.name)"
        savePanel.allowedContentTypes = [.init(filenameExtension: "apk")!]
        savePanel.canCreateDirectories = true

        NSApp.activate(ignoringOtherApps: true)

        savePanel.begin { [weak self] response in
            guard response == .OK, let url = savePanel.url else { return }

            // Perform in background to avoid blocking UI
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.performAPKExport(deviceID: deviceID, app: app, destination: url)
            }
        }
    }

    private func performAPKExport(deviceID: String, app: AndroidApp, destination: URL) {
        let output: String
        do {
            let result = try AdbBridge.shared.shellOutputSynchronously(
                serial: deviceID, command: "pm path \(app.id)", timeout: 15)
            output = result.stdoutText
        } catch {
            DispatchQueue.main.async {
                self.viewModel.sendNotification(
                    title: "Export Failed",
                    body: "Could not reach \(deviceID): \(error.localizedDescription)")
            }
            return
        }
        guard let apkPathLine = output.split(separator: "\n").first(where: {
            $0.contains("package:")
        }) else {
            DispatchQueue.main.async {
                self.viewModel.sendNotification(
                    title: "Export Failed",
                    body: "Could not find APK path for \(app.name)")
            }
            return
        }

        let remotePath = String(apkPathLine)
            .replacingOccurrences(of: "package:", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // 2. Pull the APK through adb's file-sync protocol.
        DispatchQueue.main.async {
            self.viewModel.sendNotification(
                title: "Exporting APK", body: "Downloading \(app.name)...")
        }
        AdbBridge.shared.pull(
            serial: deviceID, remote: remotePath, local: destination.path
        ) { result in
            DispatchQueue.main.async {
                switch result {
                case .success:
                    self.viewModel.sendNotification(
                        title: "Export Successful",
                        body: "Saved \(app.name) to \(destination.lastPathComponent)")
                    NSWorkspace.shared.activateFileViewerSelecting([destination])
                case .failure(let error):
                    self.viewModel.sendNotification(
                        title: "Export Failed",
                        body: "Failed to pull APK from device: \(error.localizedDescription)")
                }
            }
        }
    }
}
