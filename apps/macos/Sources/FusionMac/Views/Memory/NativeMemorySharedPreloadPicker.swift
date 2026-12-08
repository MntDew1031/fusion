import SwiftUI

/// A local preload preference, deliberately scoped to a named workspace.
struct NativeMemorySharedPreloadPicker: View {
    let workspaceKeys: [String]
    @Binding var workspaceKey: String
    let includeShared: Bool?
    let isWorking: Bool
    let setIncludeShared: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Workspace", selection: $workspaceKey) {
                Text("Choose a workspace").tag("")
                ForEach(workspaceKeys, id: \.self) { Text($0).tag($0) }
            }
            .disabled(isWorking || workspaceKeys.isEmpty)
            .accessibilityIdentifier("fusion.memory.vault.preloadWorkspace")
            Toggle("Preload Shared notes", isOn: Binding(
                get: { includeShared ?? true }, set: setIncludeShared))
                .disabled(isWorking || workspaceKey.isEmpty || includeShared == nil || !workspaceKeys.contains(workspaceKey))
                .accessibilityIdentifier("fusion.memory.vault.preloadShared")
            Text(workspaceKey.isEmpty ? "Choose a workspace to change its context."
                 : "Include pinned Shared notes in this workspace’s context.")
                .font(.caption).foregroundStyle(Spectrum.secondary)
        }
    }
}
