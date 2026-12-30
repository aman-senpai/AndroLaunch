//
//  PackageFormat.swift
//  AndroLaunch
//
//  Pure package-container logic: format detection, APKS/XAPK split selection,
//  aapt2 discovery and turning ADB install failures into actionable copy.
//  Foundation-only so it can be tested without AppKit or a device.
//

import Foundation

// MARK: - Format

/// The package containers the Apps tab understands.
enum PackageFormat: String, CaseIterable, Equatable {
    case apk
    case apks
    case apkm
    case xapk
    case unknown

    var displayName: String {
        switch self {
        case .apk: return "APK"
        case .apks: return "APKS"
        case .apkm: return "APKM"
        case .xapk: return "XAPK"
        case .unknown: return "Package"
        }
    }

    /// Multi-APK containers that need `adb install-multiple`.
    var isBundle: Bool {
        switch self {
        case .apks, .apkm, .xapk: return true
        case .apk, .unknown: return false
        }
    }

    var extensions: [String] {
        switch self {
        case .unknown: return []
        default: return [rawValue]
        }
    }

    /// Extension detection is authoritative for supported formats.
    static func detect(fileName: String) -> PackageFormat {
        let ext = (fileName as NSString).pathExtension.lowercased()
        switch ext {
        case "apk": return .apk
        case "apks": return .apks
        case "apkm": return .apkm
        case "xapk": return .xapk
        default: return .unknown
        }
    }

    /// Falls back to the archive inventory when the extension is unhelpful
    /// (e.g. a renamed `.zip` downloaded from a browser).
    static func detect(fileName: String, archiveEntries: [String]) -> PackageFormat {
        let byExtension = detect(fileName: fileName)
        if byExtension != .unknown { return byExtension }
        let lowered = archiveEntries.map { $0.lowercased() }
        let hasBase = lowered.contains { ($0 as NSString).lastPathComponent == "base.apk" }
        guard hasBase else { return .unknown }
        if lowered.contains(where: { ($0 as NSString).lastPathComponent == "manifest.json" }) {
            return .xapk
        }
        return .apks
    }
}

// MARK: - Split selection

struct PackageSplitSelection: Equatable {
    let baseEntry: String
    let splitEntries: [String]

    var allEntries: [String] { [baseEntry] + splitEntries }
    var count: Int { splitEntries.count + 1 }
}

enum PackageSplitSelector {
    /// Picks the base APK plus its configuration splits out of an archive.
    ///
    /// `baseHint` is the value an XAPK's `manifest.json` names (usually the
    /// first `split_apks` entry), which is more reliable than the `base.apk`
    /// convention because XAPK bases are often renamed to the package id.
    static func select(from entries: [String], baseHint: String? = nil) -> PackageSplitSelection? {
        let apkEntries = entries.filter {
            $0.lowercased().hasSuffix(".apk") && !$0.hasSuffix("/")
        }
        guard !apkEntries.isEmpty else { return nil }

        if let baseHint,
            let hinted = apkEntries.first(where: { entry in
                entry == baseHint
                    || (entry as NSString).lastPathComponent == (baseHint as NSString).lastPathComponent
            })
        {
            return PackageSplitSelection(
                baseEntry: hinted,
                splitEntries: apkEntries.filter { $0 != hinted }.sorted(by: shallowFirst))
        }

        // bundletool APKS names its base `splits/base-master.apk`; APKMirror
        // uses `base.apk`. Prefer those over a split whose name starts with
        // "base", then fall back to the shallowest APK.
        let namedBases = apkEntries.filter { entry in
            let name = (entry as NSString).lastPathComponent.lowercased()
            return name == "base.apk" || name.hasPrefix("base-")
        }
        if let base = namedBases.sorted(by: baseRankThenShallow).first {
            return PackageSplitSelection(
                baseEntry: base,
                splitEntries: apkEntries.filter { $0 != base }.sorted(by: shallowFirst))
        }

        if apkEntries.count == 1 {
            return PackageSplitSelection(baseEntry: apkEntries[0], splitEntries: [])
        }

        let sorted = apkEntries.sorted(by: shallowFirst)
        return PackageSplitSelection(
            baseEntry: sorted[0],
            splitEntries: Array(sorted.dropFirst()))
    }

    /// Root-level entries first, then alphabetical, so the base APK wins over a
    /// nested copy and split order is deterministic.
    static func shallowFirst(_ lhs: String, _ rhs: String) -> Bool {
        let leftDepth = lhs.split(separator: "/").count
        let rightDepth = rhs.split(separator: "/").count
        if leftDepth != rightDepth { return leftDepth < rightDepth }
        return lhs.localizedStandardCompare(rhs) == .orderedAscending
    }

    /// `base.apk` beats `base-master.apk`, which beats any other `base-*.apk`.
    private static func baseRank(_ entry: String) -> Int {
        let name = (entry as NSString).lastPathComponent.lowercased()
        if name == "base.apk" { return 0 }
        if name.contains("master") { return 1 }
        return 2
    }

    private static func baseRankThenShallow(_ lhs: String, _ rhs: String) -> Bool {
        let leftRank = baseRank(lhs)
        let rightRank = baseRank(rhs)
        if leftRank != rightRank { return leftRank < rightRank }
        return shallowFirst(lhs, rhs)
    }
}

// MARK: - aapt2 badging

struct AaptBadging: Equatable {
    var packageName: String?
    var versionCode: String?
    var versionName: String?
    var minSDK: String?
    var targetSDK: String?
    var applicationLabel: String?
    var launchableActivity: String?
    var permissions: [String] = []
}

enum AaptBadgingParser {
    /// Parses `aapt2 dump badging` output. Lines we do not understand are
    /// ignored rather than guessed at.
    static func parse(_ output: String) -> AaptBadging {
        var badging = AaptBadging()
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("package:") {
                badging.packageName = value(of: "name", in: line)
                badging.versionCode = value(of: "versionCode", in: line)
                badging.versionName = value(of: "versionName", in: line)
            } else if line.hasPrefix("sdkVersion:") {
                badging.minSDK = value(of: "sdkVersion", in: line)
            } else if line.hasPrefix("targetSdkVersion:") {
                badging.targetSDK = value(of: "targetSdkVersion", in: line)
            } else if line.hasPrefix("application-label:") {
                badging.applicationLabel = value(of: "application-label", in: line)
            } else if line.hasPrefix("launchable-activity:") {
                badging.launchableActivity = value(of: "name", in: line)
            } else if line.hasPrefix("uses-permission:") {
                if let permission = value(of: "name", in: line), !permission.isEmpty {
                    badging.permissions.append(permission)
                }
            }
        }
        badging.permissions = Array(NSOrderedSet(array: badging.permissions)) as? [String] ?? []
        return badging
    }

    /// Extracts the first quoted value after `key='`, `key:"` (package line) or
    /// `key:'` (sdkVersion/application-label lines).
    private static func value(of key: String, in line: String) -> String? {
        let patterns = [
            (marker: "\(key)='", quote: "'"),
            (marker: "\(key)=\"", quote: "\""),
            (marker: "\(key):'", quote: "'"),
            (marker: "\(key):\"", quote: "\""),
        ]
        for pattern in patterns {
            guard let start = line.range(of: pattern.marker) else { continue }
            let remainder = line[start.upperBound...]
            guard let end = remainder.firstIndex(of: Character(pattern.quote)) else { continue }
            let value = String(remainder[..<end]).trimmingCharacters(in: .whitespaces)
            if !value.isEmpty { return value }
        }
        return nil
    }
}

// MARK: - Archive safety

enum PackageArchivePath {
    /// Rejects absolute paths, `..` escapes and control characters before an
    /// archive is extracted to a temporary directory.
    static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("~") else { return false }
        guard !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { return false }
        var depth = 0
        for component in path.split(separator: "/", omittingEmptySubsequences: false) {
            if component.isEmpty || component == "." { continue }
            if component == ".." {
                depth -= 1
                if depth < 0 { return false }
            } else {
                depth += 1
            }
        }
        return true
    }
}

// MARK: - aapt2 discovery

enum AaptLocator {
    /// Build-tools `aapt2` binaries, newest build-tools first. Includes any SDK
    /// roots the user configured plus the usual Android Studio/Homebrew homes.
    static func candidatePaths(additionalSDKRoots: [String] = []) -> [String] {
        var roots = AppConstants.candidateSDKRoots(additional: nil)
        roots.append(contentsOf: additionalSDKRoots)
        var seen = Set<String>()
        var results: [(version: [Int], path: String)] = []

        for root in roots {
            guard !root.isEmpty, seen.insert(root).inserted else { continue }
            let buildTools = (root as NSString).appendingPathComponent("build-tools")
            let versions =
                (try? FileManager.default.contentsOfDirectory(atPath: buildTools)) ?? []
            for version in versions where !version.hasPrefix(".") {
                let binary = (buildTools as NSString)
                    .appendingPathComponent(version)
                    .appending("/aapt2")
                guard FileManager.default.isExecutableFile(atPath: binary) else { continue }
                results.append((versionRank(version), binary))
            }
        }

        // A macports/homebrew standalone aapt2 is a valid last resort.
        for directory in ["/opt/homebrew/bin", "/usr/local/bin"] {
            let binary = (directory as NSString).appendingPathComponent("aapt2")
            if FileManager.default.isExecutableFile(atPath: binary) {
                results.append(([0], binary))
            }
        }

        return results
            .sorted { lhs, rhs in
                if lhs.version != rhs.version {
                    return lhs.version.lexicographicallyPrecedes(rhs.version) == false
                }
                return lhs.path < rhs.path
            }
            .map(\.path)
    }

    static func aapt2Path(additionalSDKRoots: [String] = []) -> String? {
        candidatePaths(additionalSDKRoots: additionalSDKRoots).first
    }

    /// "35.0.0" → [35, 0, 0]; unparsable names sort below every numeric version.
    static func versionRank(_ directoryName: String) -> [Int] {
        let components = directoryName.split(separator: ".")
        var numbers: [Int] = []
        for component in components {
            let digits = component.prefix { $0.isNumber }
            if digits.isEmpty { break }
            numbers.append(Int(digits) ?? 0)
        }
        return numbers.isEmpty ? [-1] : numbers
    }
}

// MARK: - Install error mapping

enum PackageInstallErrorMapper {
    /// Turns a raw `adb install(-multiple)` failure into one actionable sentence.
    /// Unknown failures keep the device's own words instead of inventing a cause.
    static func message(from rawOutput: String, deviceName: String? = nil) -> String {
        let raw = rawOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = raw.lowercased()
        let device = deviceName ?? "the phone"

        if lowered.contains("install_failed_update_incompatible")
            || lowered.contains("signatures do not match")
            || lowered.contains("signature mismatch")
        {
            return
                "This package is signed with a different key than the app already on \(device). Uninstall the existing app first, or install a build signed with the same key."
        }
        if lowered.contains("install_failed_version_downgrade") {
            return
                "\(device) already has a newer version of this app. Downgrades are blocked — uninstall the existing app first."
        }
        if lowered.contains("install_failed_insufficient_storage")
            || lowered.contains("no space left")
        {
            return "\(device) is out of storage. Free some space and try again."
        }
        if lowered.contains("install_failed_no_matching_abis")
            || lowered.contains("no matching abis")
        {
            return
                "This package does not include a build for \(device)'s CPU architecture. Download a variant that matches it."
        }
        if lowered.contains("install_failed_older_sdk") || lowered.contains("requires newer sdk") {
            return "This package requires a newer Android version than \(device) runs."
        }
        if lowered.contains("install_failed_user_restricted")
            || lowered.contains("install canceled by user")
            || lowered.contains("user_restricted")
        {
            return
                "\(device) blocked the install. On MIUI/ColorOS/vivo phones, enable “Install via USB” in Developer options and allow USB debugging (Security settings)."
        }
        if lowered.contains("install_failed_test_only") {
            return "This is a test-only build and can't be installed permanently on \(device)."
        }
        if lowered.contains("install_failed_invalid_apk")
            || lowered.contains("install_parse_failed")
            || lowered.contains("failed to parse")
        {
            return "The package is damaged or not a valid APK. Re-download it and try again."
        }
        if lowered.contains("install_failed_blocked") || lowered.contains("install_failed_aborted") {
            return "\(device) rejected the install (often a device-policy or antivirus block). Check the phone's install prompts."
        }
        if lowered.contains("no devices/emulators found") || lowered.contains("device offline") {
            return "The phone is no longer connected. Reconnect it and try again."
        }
        if lowered.contains("more than one device") {
            return "More than one device is connected and the request was ambiguous. Reconnect only the target phone."
        }
        if lowered.contains("unauthorized") {
            return "\(device) has not authorised this Mac. Accept the USB debugging prompt on the phone."
        }
        if lowered.contains("performing streamed install") && lowered.contains("success") {
            return "Installed."
        }
        if raw.isEmpty {
            return "The install failed without a reason from adb."
        }
        return raw
    }

    /// `true` when adb reported success (some builds print warnings on stderr).
    static func succeeded(output: String) -> Bool {
        let lowered = output.lowercased()
        return lowered.contains("success") && !lowered.contains("failure")
    }
}
