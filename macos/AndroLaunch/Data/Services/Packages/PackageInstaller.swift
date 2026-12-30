//
//  PackageInstaller.swift
//  AndroLaunch
//
//  APK / APKS / APKM / XAPK inspection and installation. Inspection extracts
//  split archives to a private temporary directory, reads package details with
//  `aapt2 dump badging` when the Android SDK provides it, and otherwise says so
//  instead of inventing details. Installation runs through the in-process adb
//  file-sync/`pm install` bridge and translates device failures into actionable
//  messages.
//

import AppKit
import Combine
import Foundation
import UniformTypeIdentifiers

// MARK: - Installer

final class PackageInstaller: ObservableObject {
    static let shared = PackageInstaller()

    @Published private(set) var inspection: PackageInspection?
    @Published private(set) var isInspecting = false
    @Published private(set) var isInstalling = false
    @Published private(set) var progressText: String?
    @Published var lastError: String?
    @Published private(set) var lastSuccess: String?
    /// Package reported installed by the last successful run.
    @Published private(set) var installedPackageName: String?

    private let fileManager = FileManager.default
    private let workQueue = DispatchQueue(
        label: "com.androlaunch.package-installer", qos: .userInitiated)
    private var workingDirectory: URL?
    private var installOperation: AdbBridge.Operation?
    private let cancellationLock = NSLock()
    private var cancelledFlag = false

    /// Safe to read from the install queue and to write from the main thread.
    private var installCancelled: Bool {
        get {
            cancellationLock.lock()
            defer { cancellationLock.unlock() }
            return cancelledFlag
        }
        set {
            cancellationLock.lock()
            cancelledFlag = newValue
            cancellationLock.unlock()
        }
    }

    // MARK: - Inspect

    func inspect(url: URL) {
        guard !isInstalling else {
            lastError = "Wait for the current install to finish before inspecting another package."
            return
        }
        cleanupWorkingDirectory()
        let target = url.standardizedFileURL
        inspection = nil
        lastError = nil
        lastSuccess = nil
        installedPackageName = nil
        isInspecting = true
        progressText = "Reading package…"

        workQueue.async { [weak self] in
            let result = PackageInspectionEngine.inspectPackage(
                at: target,
                progress: { message in
                    DispatchQueue.main.async { self?.progressText = message }
                })
            DispatchQueue.main.async {
                guard let self else { return }
                self.isInspecting = false
                self.progressText = nil
                switch result {
                case .success(let inspection):
                    self.inspection = inspection
                    self.workingDirectory = inspection.extractedDirectory
                    self.lastError = nil
                case .failure(let error):
                    self.inspection = nil
                    self.workingDirectory = nil
                    self.lastError = (error as? LocalizedError)?.errorDescription
                        ?? error.localizedDescription
                }
            }
        }
    }

    /// Opens the picker for a package and starts inspection.
    func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.title = "Choose an Android package"
        panel.message = "APK, APKS, APKM and XAPK packages are supported."
        panel.allowedContentTypes = Self.acceptedContentTypes()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.inspect(url: url)
        }
    }

    static func acceptedContentTypes() -> [UTType] {
        let types = ["apk", "apks", "apkm", "xapk"].compactMap {
            UTType(filenameExtension: $0)
        }
        return types.isEmpty ? [.data] : types
    }

    // MARK: - Install

    func install(deviceID: String) {
        guard let inspection else {
            lastError = "Inspect a package before installing it."
            return
        }
        guard !isInstalling, !inspection.apkPaths.isEmpty else {
            lastError = "There is no installable APK in this package."
            return
        }
        guard inspection.apkPaths.allSatisfy({ FileManager.default.fileExists(atPath: $0) }) else {
            lastError = "The extracted package was cleaned up. Inspect the file again to reinstall."
            return
        }
        guard let device = HubStore.shared.devices.first(where: { $0.id == deviceID }) else {
            lastError = "That phone is no longer connected."
            return
        }
        guard device.isConnected else {
            lastError = "\(device.name) is offline. Reconnect it and try again."
            return
        }

        isInstalling = true
        installCancelled = false
        lastError = nil
        lastSuccess = nil
        progressText = inspection.usesMultipleAPKs
            ? "Sending \(inspection.apkPaths.count) APKs to \(device.name)…"
            : "Sending \(inspection.displayName) to \(device.name)…"

        let apkPaths = inspection.apkPaths
        let displayName = inspection.displayName
        let packageName = inspection.packageName
        let operation = AdbBridge.Operation()

        DispatchQueue.main.async {
            guard !self.installCancelled else {
                self.isInstalling = false
                self.progressText = nil
                self.cleanupWorkingDirectory()
                return
            }
            self.installOperation = operation
            self.progressText = "Installing on \(device.name)…"
        }

        workQueue.async { [weak self] in
            guard let self else { return }
            // A cancel can land between "Install" and the call starting; never
            // send the package after the user cancelled.
            guard !self.installCancelled else {
                DispatchQueue.main.async {
                    self.isInstalling = false
                    self.progressText = nil
                    self.cleanupWorkingDirectory()
                }
                return
            }

            do {
                try AdbBridge.shared.installSynchronously(
                    serial: device.id, apkPaths: apkPaths, operation: operation,
                    shouldCancel: { [weak self] in self?.installCancelled ?? true })
                DispatchQueue.main.async {
                    self.installOperation = nil
                    self.finishInstall(
                        status: 0,
                        output: "Success",
                        device: device,
                        displayName: displayName,
                        packageName: packageName)
                }
            } catch {
                DispatchQueue.main.async {
                    self.installOperation = nil
                    self.finishInstall(
                        status: 1,
                        output: error.localizedDescription,
                        device: device,
                        displayName: displayName,
                        packageName: packageName)
                }
            }
        }
    }

    /// Cancels the running install and cleans up. Already-sent bytes are the
    /// phone's problem, not ours — this is reported as a cancellation, never as
    /// success.
    func cancelInstall() {
        guard isInstalling else { return }
        installCancelled = true
        installOperation?.cancel()
        installOperation = nil
        isInstalling = false
        progressText = nil
        lastError = "Install cancelled."
    }

    /// Clears the inspector. A running install is not interrupted.
    func reset() {
        guard !isInstalling else { return }
        cleanupWorkingDirectory()
        inspection = nil
        progressText = nil
        lastError = nil
        lastSuccess = nil
        installedPackageName = nil
        isInspecting = false
    }

    func clearError() { lastError = nil }

    // MARK: - Device compatibility

    /// Copy shown when the package clearly targets a newer Android version than
    /// the selected phone reports.
    func compatibilityNote(for device: AndroidDevice?) -> String? {
        guard let inspection, let minSDK = inspection.minSDK,
            let required = Int(minSDK.prefix { $0.isNumber }),
            let rawLevel = device?.apiLevel,
            let level = Int(rawLevel.prefix { $0.isNumber })
        else { return nil }
        guard level < required else { return nil }
        return
            "This package needs Android API \(required) or newer; \(device?.name ?? "the phone") reports API \(level). The install will fail."
    }


    // MARK: - Finish

    private func finishInstall(
        status: Int32,
        output: String,
        device: AndroidDevice,
        displayName: String,
        packageName: String?
    ) {
        if installCancelled {
            installCancelled = false
            isInstalling = false
            progressText = nil
            cleanupWorkingDirectory()
            return
        }

        isInstalling = false
        progressText = nil

        let succeeded = status == 0 && PackageInstallErrorMapper.succeeded(output: output)
        if succeeded {
            lastError = nil
            lastSuccess = "\(displayName) installed on \(device.name)."
            installedPackageName = packageName
            cleanupWorkingDirectory()
            // The temporary extraction is gone; the inspector shows the success
            // state instead of offering a re-install that points at deleted files.
            // Force a fresh app list so the new app shows up immediately.
            DependencyContainer.shared.deviceRepository.forceRefreshApps(for: device.id)
        } else {
            // Keep the extracted APKs around so "Install" can be retried after
            // the user fixes the cause (e.g. uninstalling the signed app).
            lastError = PackageInstallErrorMapper.message(
                from: output, deviceName: device.name)
        }
    }

    private func cleanupWorkingDirectory() {
        guard let directory = workingDirectory else { return }
        workingDirectory = nil
        try? fileManager.removeItem(at: directory)
        if let inspectionDirectory = inspection?.extractedDirectory {
            try? fileManager.removeItem(at: inspectionDirectory)
        }
    }
}
