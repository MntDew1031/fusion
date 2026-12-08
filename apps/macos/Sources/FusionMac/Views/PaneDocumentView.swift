import SwiftUI

/// The document has one focus owner, even though it hosts multiple editors.
struct PaneDocumentView: View {
    @Environment(\.workspacePaneRole) private var paneRole: WorkspacePaneRole
    @Bindable var workspace: WorkspaceStore
    let size: CGSize
    let localWorker: NativeLocalWorkerTaskCoordinator?
    @FocusState private var keyboardTarget: PaneKeyboardTarget?

    var body: some View {
        HSplitView {
            ForEach(workspace.layout.panes) { pane in
                WorkspacePaneView(workspace: workspace, pane: pane, keyboardFocus: $keyboardTarget, localWorker: localWorker)
                    .frame(minWidth: 280, idealWidth: 480, maxWidth: .infinity, maxHeight: .infinity)
                    .background {
                        let request = workspace.keyboardFocusRequest
                        PaneScrollAnchor(requestID: !workspace.quickOpen.isPresented && request?.paneID == pane.id ? request?.requestID : nil) {
                            guard !workspace.quickOpen.isPresented, let request, workspace.keyboardFocusRequest == request else { return }
                            keyboardTarget = pane.kind == .chat ? .composer(pane.id) : .header(pane.id)
                        }
                    }
            }
        }
        // Count changes invalidate NSSplitView's cached aggregate width. Pure
        // reorders keep each child text view rather than resetting its undo.
        .id(workspace.layout.panes.count)
        .frame(width: size.width, height: size.height)
        .foregroundStyle(Spectrum.text)
        .background(paneRole.background)
        .tint(Spectrum.accent)
        .focusedSceneValue(\.workspaceStore, workspace)
        .onChange(of: workspace.quickOpen.isPresented) { _, presented in
            if presented { keyboardTarget = nil }
        }
        .onChange(of: workspace.keyboardFocusRequest, initial: true) { _, _ in
            // Count changes recreate the split's native text views. Clear the
            // previous binding now; the target's attached, laid-out anchor
            // reapplies focus after its replacement is ready for input.
            keyboardTarget = nil
        }
        .onChange(of: keyboardTarget) { _, target in
            if let target { workspace.recordKeyboardFocus(target.paneID) }
        }
    }
}
