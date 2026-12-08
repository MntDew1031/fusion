import AppKit
import SwiftUI

struct NativeDiagnosticsSettingsView: View {
    let store: NativeClaudeWorkspaceRejectionStore
    @State private var records: [NativeClaudeWorkspaceRejectionDiagnostic.Record] = []
    @State private var cliRecords: [NativeCLIDisplayDiagnostics.Record] = []

    var body: some View {
        Form {
            Section("CLI compatibility") {
                if cliRecords.isEmpty {
                    Text("No CLI compatibility diagnostics in this app session.")
                        .foregroundStyle(.secondary)
                } else {
                    Button("Copy CLI diagnostics") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(cliRecords.map(\.summary).joined(separator: "\n"), forType: .string)
                    }
                    .accessibilityIdentifier("settings.diagnostics.cli.copy")
                    ForEach(cliRecords.indices, id: \.self) { index in
                        Text(cliRecords[index].summary).textSelection(.enabled)
                    }
                }
            }
            Section("Claude workspace rejections") {
                if records.isEmpty {
                    Text("No rejected Claude workspace frames in this app session.")
                        .foregroundStyle(.secondary)
                } else {
                    Text("Only bounded frame shape is retained. Copy the report to share a parser rejection.")
                        .foregroundStyle(.secondary)
                    Button("Copy diagnostics") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(store.copyText, forType: .string)
                    }
                    .accessibilityIdentifier("settings.diagnostics.copy")
                    ForEach(records.indices, id: \.self) { index in
                        Text(records[index].copyText)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            records = store.records
            cliRecords = NativeCLIDisplayDiagnostics.shared.records
        }
        .onReceive(NotificationCenter.default.publisher(for: NativeCLIDisplayDiagnostics.didChange)
            .receive(on: DispatchQueue.main)) { _ in
                cliRecords = NativeCLIDisplayDiagnostics.shared.records
            }
        .onReceive(NotificationCenter.default.publisher(for: NativeClaudeWorkspaceRejectionStore.didChange)) { _ in
            records = store.records
        }
    }
}
