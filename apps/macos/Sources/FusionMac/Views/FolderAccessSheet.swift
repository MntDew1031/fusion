import SwiftUI

struct FolderAccessSheet: View {
    @Bindable var workspace: WorkspaceStore
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Folder access").font(.title2)
            Text("Saved permissions are separate from chats. Forgetting access never deletes a folder or its chats.")
                .foregroundStyle(Spectrum.secondary)
            List {
                if let projects = workspace.projects {
                    ForEach(projects.remembered, id: \.id) { project in
                        HStack {
                            Label(project.displayName, systemImage: "folder")
                            Spacer()
                            Button("Forget…") { workspace.requestProjectForget(project) }
                                .disabled(!projects.canChooseFolder)
                        }
                    }
                    if projects.remembered.isEmpty { Text("No saved folder permissions.") }
                }
            }
            HStack { Spacer(); Button("Done", action: dismiss).keyboardShortcut(.cancelAction) }
        }
        .padding(24)
        .frame(width: 440, height: 360)
        .confirmationDialog("Forget saved access?", isPresented: $workspace.isConfirmingProjectForget,
                            titleVisibility: .visible, presenting: workspace.pendingProjectForget) { intent in
            Button("Forget Access", role: .destructive) { workspace.confirmProjectForget(intent.id) }
            Button("Cancel", role: .cancel) { workspace.cancelProjectForget(intent.id) }
        } message: { _ in
            Text("This removes Fusion's saved access for this project. It never deletes the folder or its files.")
        }
        .onChange(of: workspace.projects?.canChooseFolder) { _, _ in workspace.dismissUnavailableProjectForget() }
        .onChange(of: workspace.projects?.profileRecoveryGeneration) { _, _ in workspace.dismissUnavailableProjectForget() }
    }
}
