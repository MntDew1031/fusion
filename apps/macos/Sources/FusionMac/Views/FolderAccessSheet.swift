import FusionCore
import SwiftUI

/// The Settings page and the existing sheet share rows and confirmation copy.
struct FolderAccessContent: View {
    @Bindable var workspace: WorkspaceStore
    let addFolder: (() -> Void)?
    let remove: (ProjectGrantRecord) -> Void
    let confirmRemove: (UUID) -> Void
    let cancelRemove: (UUID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Saved permissions are separate from chats. Removing access never deletes a folder or its chats.")
                .foregroundStyle(Spectrum.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let projects = workspace.projects {
                if projects.remembered.isEmpty {
                    Text("No saved folder permissions.")
                        .foregroundStyle(Spectrum.secondary)
                } else {
                    ForEach(projects.remembered, id: \.id) { project in
                        HStack(spacing: 12) {
                            Label(project.displayName, systemImage: "folder")
                                .lineLimit(nil)
                            Spacer(minLength: 8)
                            Button("Remove") { remove(project) }
                                .disabled(!projects.canChooseFolder)
                        }
                        .accessibilityElement(children: .contain)
                    }
                }
            }
            if let addFolder {
                Button("Add folder") { addFolder() }
                    .disabled(workspace.projects?.canChooseFolder != true || workspace.hasPendingConfirmation)
            }
        }
        .confirmationDialog("Remove saved access?", isPresented: $workspace.isConfirmingProjectForget,
                            titleVisibility: .visible, presenting: workspace.pendingProjectForget) { intent in
            Button("Remove Access", role: .destructive) { confirmRemove(intent.id) }
            Button("Cancel", role: .cancel) { cancelRemove(intent.id) }
        } message: { _ in
            Text("This removes Fusion's saved access for this project. It never deletes the folder or its files.")
        }
        .onChange(of: workspace.projects?.canChooseFolder) { _, _ in workspace.dismissUnavailableProjectForget() }
        .onChange(of: workspace.projects?.profileRecoveryGeneration) { _, _ in workspace.dismissUnavailableProjectForget() }
        .onDisappear {
            if let intent = workspace.pendingProjectForget { cancelRemove(intent.id) }
        }
    }
}

struct FolderAccessSheet: View {
    @Bindable var workspace: WorkspaceStore
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Folder access").font(.title2)
            ScrollView {
                FolderAccessContent(workspace: workspace, addFolder: nil,
                    remove: { workspace.requestProjectForget($0) },
                    confirmRemove: { _ = workspace.confirmProjectForget($0) },
                    cancelRemove: { workspace.cancelProjectForget($0) })
            }
            HStack { Spacer(); Button("Done", action: dismiss).keyboardShortcut(.cancelAction) }
        }
        .padding(24)
        .frame(width: 440, height: 360)
    }
}
