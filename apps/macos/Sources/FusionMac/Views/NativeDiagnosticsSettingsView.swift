import AppKit
import SwiftUI

struct NativeDiagnosticsSettingsView: View {
    let store: NativeClaudeWorkspaceRejectionStore
    @State private var records: [NativeClaudeWorkspaceRejectionDiagnostic.Record] = []
    @State private var cliRecords: [NativeCLIDisplayDiagnostics.Record] = []
    @State private var invalidToolCalls: [NativeInvalidToolCallDiagnostic] = []
#if DEBUG && !FUSION_RELEASE_BUILD
    @AppStorage(NativeHomeBriefDeveloper.enabledKey) private var homeBriefEnabled = false
    @AppStorage(NativeHomeBriefDeveloper.scenarioKey) private var homeBriefScenario = HomeBriefScenario.firstStart
#endif

    var body: some View {
        Form {
#if DEBUG && !FUSION_RELEASE_BUILD
            Section("Developer") {
                Toggle("Home sample", isOn: $homeBriefEnabled)
                    .accessibilityIdentifier("homeBrief.developerEnabled")
                if homeBriefEnabled {
                    Picker("Home sample state", selection: $homeBriefScenario) {
                        ForEach(HomeBriefScenario.allCases) { state in
                            Text(state.title).tag(state)
                        }
                    }
                    .accessibilityIdentifier("homeBrief.developerScenario")
                }
            }
#endif
            NativeSettingSection("CLI compatibility", .cliDiagnostics) {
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
            NativeSettingSection("Claude workspace rejections", .workspaceRejections) {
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
            NativeSettingSection("Invalid model tool calls", .invalidToolCalls) {
                if invalidToolCalls.isEmpty {
                    Text("No invalid model tool calls in this app session.")
                        .foregroundStyle(.secondary)
                } else {
                    Text("The preview shows the argument structure with names and values masked.")
                        .foregroundStyle(.secondary)
                    Button("Copy invalid tool call diagnostics") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(invalidToolCalls.map { "\($0.reason.rawValue): \($0.preview)" }
                            .joined(separator: "\n"), forType: .string)
                    }
                    .accessibilityIdentifier("settings.diagnostics.invalidToolCalls.copy")
                    ForEach(invalidToolCalls.indices, id: \.self) { index in
                        Text("\(invalidToolCalls[index].reason.rawValue): \(invalidToolCalls[index].preview)")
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
            invalidToolCalls = NativeInvalidToolCallStore.shared.records
        }
        .onReceive(NotificationCenter.default.publisher(for: NativeCLIDisplayDiagnostics.didChange)
            .receive(on: DispatchQueue.main)) { _ in
                cliRecords = NativeCLIDisplayDiagnostics.shared.records
            }
        .onReceive(NotificationCenter.default.publisher(for: NativeClaudeWorkspaceRejectionStore.didChange)) { _ in
            records = store.records
        }
        .onReceive(NotificationCenter.default.publisher(for: NativeInvalidToolCallStore.didChange)) { _ in
            invalidToolCalls = NativeInvalidToolCallStore.shared.records
        }
    }
}
