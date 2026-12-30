//
//  NativeShellView.swift
//  AndroLaunch
//
//  In-app device shell. Runs commands through the in-process adb library
//  (`AdbBridge`), never a system `adb` executable and never Terminal. The
//  native backend runs one shell command to completion at a time; there is
//  no interactive PTY, so output appears when the command finishes.
//

import SwiftUI

struct NativeShellView: View {
    let deviceID: String
    var initialCommand: String = ""
    var autoRun: Bool = false

    @State private var command: String
    @State private var output: String = ""
    @State private var statusLine: String = "Idle"
    @State private var isRunning = false
    @State private var runningOperation: AdbBridge.Operation?

    init(deviceID: String, initialCommand: String = "", autoRun: Bool = false) {
        self.deviceID = deviceID
        self.initialCommand = initialCommand
        self.autoRun = autoRun
        _command = State(initialValue: initialCommand)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Shell — \(deviceID)")
                .font(.headline)

            TextEditor(text: $command)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 54, maxHeight: 54)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.secondary.opacity(0.4)))

            HStack {
                Button(isRunning ? "Running…" : "Run") { run() }
                    .disabled(
                        isRunning
                            || command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if isRunning {
                    Button("Stop") { runningOperation?.cancel() }
                }
                Button("Clear") {
                    output = ""
                    statusLine = "Idle"
                }
                Spacer()
                Text(statusLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            TextEditor(text: $output)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 220)

            Text("Runs via the in-process adb library. Interactive terminal "
                    + "emulation isn't available — each command runs to completion.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(minWidth: 640, minHeight: 420)
        .onAppear {
            if autoRun && !command.isEmpty { run() }
        }
    }

    private func run() {
        let current = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !current.isEmpty, !isRunning else { return }
        isRunning = true
        statusLine = "Running…"
        output = "$ \(current)\n"
        let operation = AdbBridge.Operation()
        runningOperation = operation
        AdbBridge.shared.shellOutput(serial: deviceID, command: current, operation: operation) {
            result in
            DispatchQueue.main.async {
                isRunning = false
                runningOperation = nil
                switch result {
                case .success(let result):
                    let body = result.combinedText
                    output += body.isEmpty ? "" : body + "\n"
                    output += "exit \(result.status)"
                    statusLine = result.status == 0 ? "Done" : "Exited with status \(result.status)"
                case .failure(let error):
                    output += "[\(error.localizedDescription)]"
                    statusLine = "Failed"
                }
            }
        }
    }
}
