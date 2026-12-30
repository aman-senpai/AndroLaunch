import Foundation

private func makeResourceRoot(_ label: String, withToolsDirectory: Bool = true) -> URL {
    let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("androlaunch-bundled-\(label)-\(UUID().uuidString)", isDirectory: true)
    if withToolsDirectory {
        try? FileManager.default.createDirectory(
            at: root.appendingPathComponent(BundledTools.directoryName, isDirectory: true),
            withIntermediateDirectories: true)
    }
    return root
}

private func toolsURLB(in root: URL) -> URL {
    root.appendingPathComponent(BundledTools.directoryName, isDirectory: true)
}

private func writeServer(in root: URL, executable: Bool = false) -> URL {
    let url = toolsURLB(in: root).appendingPathComponent("scrcpy-server", isDirectory: false)
    FileManager.default.createFile(atPath: url.path, contents: Data("PKfake-server".utf8))
    try? FileManager.default.setAttributes(
        [.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: url.path)
    return url
}

private func writeManifestB(_ json: String, in root: URL) {
    let url = toolsURLB(in: root).appendingPathComponent(BundledTools.manifestName)
    try? Data(json.utf8).write(to: url)
}

private func repositoryRootB() -> URL {
    let path = #filePath
    let source = path.hasPrefix("/")
        ? URL(fileURLWithPath: path)
        : URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(path)
    return source
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
}

func runBundledToolsTests() {
    suite("BundledTools server resolution") {
        expect(BundledTools.toolsDirectory(in: nil) == nil, "no resource root means no tools directory")
        expect(BundledTools.scrcpyServer(in: nil) == nil, "no resource root means no server")

        let withoutTools = makeResourceRoot("no-tools", withToolsDirectory: false)
        expect(BundledTools.scrcpyServer(in: withoutTools) == nil, "a resource root without a tools directory resolves nothing")

        let empty = makeResourceRoot("empty")
        expect(BundledTools.scrcpyServer(in: empty) == nil, "an empty tools directory has no server")

        let root = makeResourceRoot("complete")
        let server = writeServer(in: root)
        expect(BundledTools.scrcpyServer(in: root)?.path == server.path, "scrcpy-server exists and does not need the execute bit")

        let executableRoot = makeResourceRoot("executable")
        let executableServer = writeServer(in: executableRoot, executable: true)
        expect(BundledTools.scrcpyServer(in: executableRoot)?.path == executableServer.path, "executable permission does not affect server resolution")
    }

    suite("BundledTools runtime manifest") {
        let root = makeResourceRoot("manifest")
        writeManifestB(#"{"scrcpyServer":"5.0.1"}"#, in: root)
        let manifest = BundledTools.manifest(in: root)
        expect(manifest.scrcpyServer == "5.0.1", "manifest names the server version")
        expect(!manifest.isEmpty, "a complete runtime manifest is not empty")

        let blank = makeResourceRoot("manifest-blank")
        writeManifestB(#"{"scrcpyServer":""}"#, in: blank)
        expect(BundledTools.manifest(in: blank).isEmpty, "an empty version string is reported as unknown")

        let malformed = makeResourceRoot("manifest-malformed")
        writeManifestB("not json at all", in: malformed)
        expect(BundledTools.manifest(in: malformed).isEmpty, "malformed JSON yields empty metadata")

        let absent = makeResourceRoot("manifest-absent")
        expect(BundledTools.manifest(in: absent).isEmpty, "a missing manifest yields empty metadata")
        expect(BundledTools.manifest(in: nil).isEmpty, "no resource root yields empty metadata")

        let extraKeys = makeResourceRoot("manifest-extra")
        writeManifestB(#"{"scrcpyServer":"5.0.1","notes":"ignored","count":3}"#, in: extraKeys)
        expect(BundledTools.manifest(in: extraKeys).scrcpyServer == "5.0.1", "unknown keys do not disturb the server version")
    }

    let stagedRoot = repositoryRootB().appendingPathComponent(".build-cache/bundled-tools", isDirectory: true)
    let stagedTools = stagedRoot.appendingPathComponent(BundledTools.directoryName, isDirectory: true)
    if FileManager.default.fileExists(atPath: stagedTools.path) {
        suite("BundledTools staged runtime") {
            expect(BundledTools.scrcpyServer(in: stagedRoot) != nil, "staged mirror server exists")
            expect(!BundledTools.manifest(in: stagedRoot).isEmpty, "staged runtime manifest parses")
        }
    } else {
        print("\nBundledTools staged runtime\n  skip  .build-cache/bundled-tools is not populated")
    }
}
