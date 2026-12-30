//
//  BundledTools.swift
//  AndroLaunch
//
//  Resolves the device-side runtime assets shipped inside the app bundle
//  (`Contents/Resources/tools/`). The native mirror engine pushes
//  `scrcpy-server` itself; no adb/scrcpy executable is shipped or launched.

import Foundation

enum BundledTools {
    static let directoryName = "tools"
    static let manifestName = "manifest.json"

    struct Manifest: Equatable {
        var scrcpyServer: String?

        var isEmpty: Bool { scrcpyServer == nil }
    }

    static func toolsDirectory(in resourceRoot: URL?) -> URL? {
        guard let resourceRoot else { return nil }
        return resourceRoot.appendingPathComponent(directoryName, isDirectory: true)
    }

    static func scrcpyServer(in resourceRoot: URL?) -> URL? {
        guard let directory = toolsDirectory(in: resourceRoot) else { return nil }
        let url = directory.appendingPathComponent("scrcpy-server", isDirectory: false)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    static var scrcpyServerPath: String? {
        scrcpyServer(in: Bundle.main.resourceURL)?.path
    }

    static var isComplete: Bool { scrcpyServerPath != nil }

    static func manifest(in resourceRoot: URL?) -> Manifest {
        guard
            let directory = toolsDirectory(in: resourceRoot),
            let data = try? Data(
                contentsOf: directory.appendingPathComponent(manifestName, isDirectory: false)),
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return Manifest() }

        guard let value = object["scrcpyServer"] as? String, !value.isEmpty else {
            return Manifest()
        }
        return Manifest(scrcpyServer: value)
    }

    static var manifest: Manifest { manifest(in: Bundle.main.resourceURL) }
}
