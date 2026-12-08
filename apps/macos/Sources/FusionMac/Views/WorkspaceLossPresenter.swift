import SwiftUI

/// Each decision retains the exact reviewed intent. A sheet must detach before
/// a Save panel or a native window-close retry can begin.
struct WorkspaceLossPresenter: View {
    let workspace: WorkspaceStore
    @State private var confirmedWindowChange: (owner: WorkspaceStore, id: UUID)?
    private var intent: Binding<WorkspaceStore.PendingPaneChange?> {
        Binding(get: {
            guard let change = workspace.pendingChange else { return nil }
            if let confirmedWindowChange, confirmedWindowChange.owner === workspace,
               confirmedWindowChange.id == change.id { return nil }
            return change
        }, set: { _ in })
    }
    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .sheet(item: intent) { captured in
                let preservesDrafts = if case .window = captured.action { true } else { false }
                let hasEditorChanges = captured.snapshot.editors?.hasModifiedBuffers == true
                VStack(alignment: .leading, spacing: 18) {
                    Label(hasEditorChanges ? "Save changes before closing?" :
                            (captured.snapshot.terminals.hasSessions ? "Close terminal sessions?" :
                            (preservesDrafts ? "Close this workspace?" : "Discard unsaved work?")), systemImage: "exclamationmark.triangle")
                        .font(.title2.weight(.semibold)).foregroundStyle(Spectrum.warning)
                    if captured.snapshot.terminals.hasSessions {
                        Text("This stops the terminal shells and their attached jobs. If cleanup cannot finish, Fusion keeps this work open.")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if hasEditorChanges {
                        Text("Save writes your edited files before closing. New files and detached copies need a new destination. Don't Save discards the unsaved editor changes.")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if captured.snapshot.hasUnsavedChanges {
                        Text(preservesDrafts
                             ? "Composer drafts must finish saving before this window closes."
                             : "Unsent chat drafts in the closed panes will be discarded.")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text("Choose Cancel to keep working.")
                        .font(.callout).foregroundStyle(Spectrum.secondary)
                    Divider()
                    HStack {
                        Spacer()
                        Button("Cancel") { workspace.cancelPendingChange(id: captured.id) }
                            .keyboardShortcut(.cancelAction)
                        Button(hasEditorChanges ? "Don't Save" :
                                (captured.snapshot.terminals.hasSessions ? "Stop and Continue" :
                                (preservesDrafts ? "Close and Continue" : "Discard and Continue")), role: .destructive) {
                            guard workspace.pendingChange?.id == captured.id else { return }
                            if preservesDrafts { dismissThenContinue(captured.id, saving: false) }
                            else { workspace.confirmPendingChange(id: captured.id) }
                        }
                        if hasEditorChanges {
                            Button("Save") { dismissThenContinue(captured.id, saving: true) }
                                .keyboardShortcut(.defaultAction)
                                .accessibilityLabel("Save")
                        }
                    }
                }
                .padding(24).frame(width: 440).interactiveDismissDisabled()
            }
            .onChange(of: workspace.pendingChange?.id) { _, currentID in
                if let confirmedWindowChange, confirmedWindowChange.owner === workspace,
                   confirmedWindowChange.id != currentID { self.confirmedWindowChange = nil }
            }
            .onChange(of: ObjectIdentifier(workspace)) { _, _ in cancelWindowConfirmation() }
            .onDisappear(perform: cancelWindowConfirmation)
    }

    private func dismissThenContinue(_ id: UUID, saving: Bool) {
        if workspace.armNativeWindowCloseConfirmation(id: id, saving: saving) {
            confirmedWindowChange = (workspace, id)
        }
    }

    private func cancelWindowConfirmation() {
        guard let confirmed = confirmedWindowChange else { return }
        confirmedWindowChange = nil
        confirmed.owner.cancelPendingChange(id: confirmed.id)
    }
}
