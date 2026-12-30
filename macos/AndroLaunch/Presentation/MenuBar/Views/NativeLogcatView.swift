//
//  NativeLogcatView.swift
//  AndroLaunch
//
//  In-app logcat. Reads the device log buffer through the in-process adb
//  library (`AdbBridge`), never a system `adb` executable and never
//  Terminal. The native backend has no streaming logcat API, so this view
//  dumps and filters the buffer on demand — press Refresh to pull newer
//  lines. Live tailing still needs a native streaming API and a real
//  device to verify against.
//

import SwiftUI

struct NativeLogcatView: View {
    let deviceID: String

    @State private var lineLimit = "500"
    @State private var buffer: Buffer = .main
    @State private var tagFilter = ""
    @State private var output = ""
    @State private var statusLine = "Idle"
    @State private var isBusy = false
    @State private var operation: AdbBridge.Operation?

    enum Buffer: String, CaseIterable, Identifiable {
        case main
        case system
        case radio
        case events
        case crash

        var id: String { rawValue }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Logcat — \(deviceID)")
                .font(.headline)

            HStack(spacing: 10) {
                Picker("Buffer", selection: $buffer) {
                    ForEach(Buffer.allCases) { option in
                        Text(option.rawValue).tag(option)
                    }
                }
                .pickerStyle(.menu)

                TextField("Lines", text: $lineLimit)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 70)

                TextField("Tag filter (optional)", text: $tagFilter)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 160)

                Spacer()

                Button("Clear buffer") { clearBuffer() }
                    .disabled(isBusy)
                Button(isBusy ? "Reading…" : "Refresh") { dump() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isBusy)
            }

            Text(statusLine)
                .font(.caption)
                .foregroundStyle(.secondary)

            TextEditor(text: $output)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 300)

            Text("Dump mode: the embedded adb library doesn't expose a streaming "
                    + "logcat. Refresh reads the current buffer — live tailing still "
                    + "needs a native streaming API and real-device verification.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(minWidth: 720, minHeight: 480)
    }

    private func dump() {
        let limit = Int(lineLimit) ?? 500
        let command = "logcat -d -t \(limit) -b \(buffer.rawValue)"
        isBusy = true
        statusLine = "Reading logcat…"
        runShell(command: command) { result in
            isBusy = false
            switch result {
            case .success(let result):
                let body = result.combinedText
                let tag = tagFilter.trimmingCharacters(in: .whitespacesAndNewlines)
                let shown: String
                if tag.isEmpty {
                    shown = body
                } else {
                    shown = body.components(separatedBy: "\n")
                        .filter { $0.contains(tag) }
                        .joined(separator: "\n")
                }
                output = shown
                statusLine = shown.isEmpty ? "No matching lines." : "Done — exit \(result.status)"
            case .failure(let error):
                statusLine = "Failed: \(error.localizedDescription)"
            }
        }
    }

    private func clearBuffer() {
        guard !isBusy else { return }
        isBusy = true
        statusLine = "Clearing buffer…"
        runShell(command: "logcat -c") { result in
            isBusy = false
            switch result {
            case .success:
                output = ""
                statusLine = "Buffer cleared."
            case .failure(let error):
                statusLine = "Failed: \(error.localizedDescription)"
            }
        }
    }

    private func runShell(
        command: String,
        completion: @escaping (Result<AdbBridge.ShellOutput, AdbBridge.BridgeError>) -> Void
    ) {
        let current = AdbBridge.Operation()
        operation = current
        AdbBridge.shared.shellOutput(serial: deviceID, command: command, operation: current) {
            result in
            DispatchQueue.main.async {
                operation = nil
                completion(result)
            }
        }
    }
}
