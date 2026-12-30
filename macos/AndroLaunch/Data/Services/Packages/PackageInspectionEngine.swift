//
//  PackageInspectionEngine.swift
//  AndroLaunch
//
//  Archive extraction and package-detail reading for APK / APKS / APKM / XAPK
//  files. Foundation-only so it can be exercised without AppKit, a device or a
//  running app; PackageInstaller owns the UI state and adb install process.
//

import Foundation

// MARK: - Inspection model


struct PackageInspection: Equatable, Identifiable {
    var id: String { url.path }
    let url: URL
    let format: PackageFormat
    let displayName: String
    let packageName: String?
    let versionName: String?
    let versionCode: String?
    let minSDK: String?
    let targetSDK: String?
    let permissions: [String]
    let launchableActivity: String?
    let splitCount: Int
    let fileSize: Int64
    /// Absolute path of the base APK; `nil` only when inspection failed to
    /// locate one (the install action is then disabled).
    let baseAPKPath: String?
    let splitAPKPaths: [String]
    /// Temporary extraction directory for bundles, removed after install.
    let extractedDirectory: URL?
    let aapt2Path: String?
    /// Honest limitations shown in the inspector sheet.
    let notes: [String]

    var apkPaths: [String] {
        var paths: [String] = []
        if let baseAPKPath { paths.append(baseAPKPath) }
        paths.append(contentsOf: splitAPKPaths)
        return paths
    }

    var usesMultipleAPKs: Bool { !splitAPKPaths.isEmpty }

    var sizeText: String { Self.formattedSize(fileSize) }

    static func formattedSize(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.isAdaptive = true
        return formatter.string(fromByteCount: bytes)
    }

    var installArguments: [String] {
        guard let baseAPKPath else { return [] }
        if splitAPKPaths.isEmpty {
            return ["install", "-r", baseAPKPath]
        }
        return ["install-multiple", "-r", baseAPKPath] + splitAPKPaths
    }
}

enum PackageInspectorError: LocalizedError {
    case unsupportedFormat(String)
    case unreadable(String)
    case unsafeArchive(String)
    case extractionFailed(String)
    case adbUnavailable
    case deviceUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let name):
            return "“\(name)” is not an APK, APKS, APKM or XAPK package."
        case .unreadable(let detail):
            return "The package couldn't be read: \(detail)"
        case .unsafeArchive(let entry):
            return "The archive contains an unsafe path (“\(entry)”), so it was not extracted."
        case .extractionFailed(let detail):
            return "The archive couldn't be extracted: \(detail)"
        case .adbUnavailable:
            return "ADB wasn't found. Install Android Platform Tools and try again."
        case .deviceUnavailable(let detail):
            return detail
        }
    }
}


// MARK: - Engine

enum PackageInspectionEngine {
    // MARK: - Inspection (background)

    static func inspectPackage(
        at url: URL,
        progress: @escaping (String) -> Void
    ) -> Result<PackageInspection, Error> {
        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
            guard values.isDirectory != true else {
                throw PackageInspectorError.unreadable("That is a folder, not a package file.")
            }
            let fileSize = Int64(values.fileSize ?? 0)
            let format = PackageFormat.detect(fileName: url.lastPathComponent)
            guard format != .unknown else {
                throw PackageInspectorError.unsupportedFormat(url.lastPathComponent)
            }

            let aapt2Path = AaptLocator.aapt2Path()
            switch format {
            case .apk:
                return .success(
                    singleAPKInspection(
                        url: url, fileSize: fileSize, aapt2Path: aapt2Path))
            case .apks, .apkm, .xapk:
                progress("Extracting \(format.displayName)…")
                return .success(
                    try bundleInspection(
                        url: url, format: format, fileSize: fileSize,
                        aapt2Path: aapt2Path, progress: progress))
            case .unknown:
                throw PackageInspectorError.unsupportedFormat(url.lastPathComponent)
            }
        } catch {
            return .failure(error)
        }
    }

    private static func singleAPKInspection(
        url: URL,
        fileSize: Int64,
        aapt2Path: String?
    ) -> PackageInspection {
        var notes: [String] = []
        var parsedBadging: AaptBadging?
        if let aapt2Path {
            if let parsed = badging(for: url, aapt2Path: aapt2Path) {
                parsedBadging = parsed
            } else {
                notes.append(
                    "aapt2 found at \(aapt2Path) but could not read this APK's manifest.")
            }
        } else {
            notes.append(
                "aapt2 was not found, so package details (name, version, permissions) are unavailable. Install Android SDK build-tools to see them. Android Studio normally provides aapt2."
            )
        }

        let fallbackName = url.deletingPathExtension().lastPathComponent
        return PackageInspection(
            url: url,
            format: .apk,
            displayName: parsedBadging?.applicationLabel ?? fallbackName,
            packageName: parsedBadging?.packageName,
            versionName: parsedBadging?.versionName,
            versionCode: parsedBadging?.versionCode,
            minSDK: parsedBadging?.minSDK,
            targetSDK: parsedBadging?.targetSDK,
            permissions: parsedBadging?.permissions ?? [],
            launchableActivity: parsedBadging?.launchableActivity,
            splitCount: 0,
            fileSize: fileSize,
            baseAPKPath: url.path,
            splitAPKPaths: [],
            extractedDirectory: nil,
            aapt2Path: aapt2Path,
            notes: notes)
    }

    private static func bundleInspection(
        url: URL,
        format: PackageFormat,
        fileSize: Int64,
        aapt2Path: String?,
        progress: @escaping (String) -> Void
    ) throws -> PackageInspection {
        let extraction = try extractArchive(url)
        do {
            return try makeBundleInspection(
                url: url,
                format: format,
                fileSize: fileSize,
                aapt2Path: aapt2Path,
                directory: extraction.directory,
                entries: extraction.entries,
                progress: progress)
        } catch {
            try? FileManager.default.removeItem(at: extraction.directory)
            throw error
        }
    }

    private static func makeBundleInspection(
        url: URL,
        format: PackageFormat,
        fileSize: Int64,
        aapt2Path: String?,
        directory: URL,
        entries: [String],
        progress: @escaping (String) -> Void
    ) throws -> PackageInspection {
        var notes: [String] = []
        var manifest: ArchiveManifest?
        var manifestName: String?
        for candidate in ["manifest.json", "info.json"] {
            if let parsed = archiveManifest(named: candidate, in: directory) {
                manifest = parsed
                manifestName = candidate
                break
            }
        }

        let apkEntries = entries.filter { $0.lowercased().hasSuffix(".apk") }
        guard let selection = PackageSplitSelector.select(
            from: apkEntries, baseHint: manifest?.baseEntryHint)
        else {
            throw PackageInspectorError.extractionFailed(
                "No APK files were found inside the \(format.displayName) archive.")
        }

        let baseURL = directory.appendingPathComponent(selection.baseEntry)
        let splitURLs = selection.splitEntries.map { directory.appendingPathComponent($0) }
        guard FileManager.default.fileExists(atPath: baseURL.path) else {
            throw PackageInspectorError.extractionFailed("The base APK is missing from the archive.")
        }

        var parsedBadging: AaptBadging?
        if let aapt2Path {
            progress("Reading package details…")
            parsedBadging = badging(for: baseURL, aapt2Path: aapt2Path)
        }
        if parsedBadging == nil {
            notes.append(
                "aapt2 is unavailable, so package details were read from the archive metadata only. Install Android SDK build-tools for full manifest details."
            )
        }
        if let manifestName {
            notes.append("Details include \(manifestName) from the archive.")
        }

        let fallbackName = url.deletingPathExtension().lastPathComponent
        let displayName =
            parsedBadging?.applicationLabel ?? manifest?.name ?? manifest?.packageName
            ?? fallbackName

        var permissions = parsedBadging?.permissions ?? []
        if permissions.isEmpty, let manifestPermissions = manifest?.permissions {
            permissions = manifestPermissions
        }

        if selection.count > 1 {
            notes.append(
                "\(selection.count) APKs install together with `adb install-multiple`; the phone picks the splits that match it."
            )
        }
        if format == .xapk, manifest == nil {
            notes.append("No XAPK manifest.json was found; the APK files were used directly.")
        }

        return PackageInspection(
            url: url,
            format: format,
            displayName: displayName,
            packageName: parsedBadging?.packageName ?? manifest?.packageName,
            versionName: parsedBadging?.versionName ?? manifest?.versionName,
            versionCode: parsedBadging?.versionCode ?? manifest?.versionCode,
            minSDK: parsedBadging?.minSDK ?? manifest?.minSDK,
            targetSDK: parsedBadging?.targetSDK,
            permissions: permissions,
            launchableActivity: parsedBadging?.launchableActivity,
            splitCount: splitURLs.count,
            fileSize: fileSize,
            baseAPKPath: baseURL.path,
            splitAPKPaths: splitURLs.map(\.path),
            extractedDirectory: directory,
            aapt2Path: aapt2Path,
            notes: notes)
    }

    // MARK: - Archive helpers

    private struct Extraction {
        let directory: URL
        let entries: [String]
    }

    private static func extractArchive(_ url: URL) throws -> Extraction {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("androlaunch-inspect-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let listing = try runProcess(
            executable: "/usr/bin/unzip", arguments: ["-Z1", url.path])
        let entries =
            listing.output
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !entries.isEmpty else {
            try? FileManager.default.removeItem(at: directory)
            throw PackageInspectorError.extractionFailed(
                "The archive is empty or not a valid ZIP container.")
        }
        for entry in entries where !PackageArchivePath.isSafeRelativePath(entry) {
            try? FileManager.default.removeItem(at: directory)
            throw PackageInspectorError.unsafeArchive(entry)
        }

        // Zip-bomb guard: a package installer should never let a crafted archive
        // fill the disk while it is only being inspected. Check declared entry
        // count and uncompressed size before extracting anything.
        let maximumEntries = 5_000
        let maximumUncompressedBytes: Int64 = 2 * 1024 * 1024 * 1024
        guard entries.count <= maximumEntries else {
            try? FileManager.default.removeItem(at: directory)
            throw PackageInspectorError.extractionFailed(
                "The package contains too many files to inspect safely.")
        }
        let sizeListing = try runProcess(
            executable: "/usr/bin/unzip", arguments: ["-l", url.path])
        let declaredBytes = sizeListing.output
            .split(whereSeparator: \.isNewline)
            .compactMap { line -> Int64? in
                guard let first = line.split(whereSeparator: \.isWhitespace).first,
                    let value = Int64(first)
                else { return nil }
                return value
            }
            .reduce(Int64(0), +)
        guard declaredBytes <= maximumUncompressedBytes else {
            try? FileManager.default.removeItem(at: directory)
            throw PackageInspectorError.extractionFailed(
                "The package expands to more than 2 GB and cannot be inspected safely.")
        }

        let extraction = try runProcess(
            executable: "/usr/bin/unzip", arguments: ["-q", url.path, "-d", directory.path])
        // unzip reports 1 for warnings while still extracting usable files.
        guard extraction.status == 0 || extraction.status == 1 else {
            try? FileManager.default.removeItem(at: directory)
            throw PackageInspectorError.extractionFailed(
                extraction.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return Extraction(directory: directory, entries: entries)
    }

    private struct ArchiveManifest {
        var packageName: String?
        var versionName: String?
        var versionCode: String?
        var minSDK: String?
        var name: String?
        var permissions: [String]?
        var baseEntryHint: String?
    }

    private static func archiveManifest(named fileName: String, in directory: URL) -> ArchiveManifest? {
        guard let enumerator = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles])
        else { return nil }
        for case let fileURL as URL in enumerator {
            guard fileURL.lastPathComponent == fileName,
                let data = try? Data(contentsOf: fileURL),
                let object = try? JSONSerialization.jsonObject(with: data),
                let dictionary = object as? [String: Any]
            else { continue }

            func string(_ keys: [String]) -> String? {
                for key in keys {
                    if let value = dictionary[key] as? String, !value.isEmpty { return value }
                    if let value = dictionary[key] as? NSNumber { return value.stringValue }
                }
                return nil
            }

            var permissions: [String]?
            if let list = dictionary["permissions"] as? [String] {
                permissions = list
            } else if let list = dictionary["uses_permission"] as? [String] {
                permissions = list
            }

            let splitIDs = (dictionary["split_apks"] as? [String])
                ?? (dictionary["splitApks"] as? [String])
                ?? (dictionary["apks"] as? [String])
            let baseHint = splitIDs?.first?.trimmingCharacters(in: .whitespacesAndNewlines)

            return ArchiveManifest(
                packageName: string(["package_name", "packageName", "package", "pname"]),
                versionName: string(["version_name", "versionName", "version"]),
                versionCode: string(["version_code", "versionCode"]),
                minSDK: string(["min_sdk_version", "minSdkVersion", "min_sdk"]),
                name: string(["name", "label", "app_name"]),
                permissions: permissions,
                baseEntryHint: (baseHint?.isEmpty ?? true) ? nil : baseHint)
        }
        return nil
    }

    private static func badging(for apk: URL, aapt2Path: String) -> AaptBadging? {
        guard
            let result = try? runProcess(
                executable: aapt2Path, arguments: ["dump", "badging", apk.path]),
            result.status == 0
        else { return nil }
        let parsed = AaptBadgingParser.parse(result.output)
        return parsed.packageName == nil && parsed.applicationLabel == nil ? nil : parsed
    }

    @discardableResult
    private static func runProcess(
        executable: String, arguments: [String]
    ) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            throw PackageInspectorError.extractionFailed(
                "Couldn't run \(executable): \(error.localizedDescription)")
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }
}
