import FusionCore
import SwiftUI

struct WorkspacePaneView: View {
    @Environment(\.workspacePaneRole) private var paneRole: WorkspacePaneRole
    @Bindable var workspace: WorkspaceStore
    let pane: PaneInstance
    var keyboardFocus: FocusState<PaneKeyboardTarget?>.Binding
    var localWorker: NativeLocalWorkerTaskCoordinator? = nil

    var body: some View {
        let title = workspace.label(for: pane)
        VStack(spacing: 0) {
            if pane.kind != .chat {
                WorkspacePaneHeader(workspace: workspace, pane: pane, keyboardFocus: keyboardFocus)
            }

            WorkspacePaneContent(workspace: workspace, pane: pane, keyboardFocus: keyboardFocus, localWorker: localWorker)
        }
        .background(paneRole.background)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: "\(title) pane"))
    }
}

/// The retained work-panel shell owns chrome; this content keeps one identity.
struct WorkspacePaneContent: View {
    let workspace: WorkspaceStore
    let pane: PaneInstance
    var keyboardFocus: FocusState<PaneKeyboardTarget?>.Binding
    var localWorker: NativeLocalWorkerTaskCoordinator? = nil
    var body: some View {
            switch pane.kind {
            case .chat:
                ChatPaneView(workspace: workspace, paneID: pane.id, keyboardFocus: keyboardFocus,
                             localWorker: localWorker)
            case .code:
                LocalProjectPaneView(workspace: workspace, paneID: pane.id)
            case .terminal:
                TerminalPaneView(workspace: workspace, paneID: pane.id)
            case .browser:
                LocalPreviewPaneView(workspace: workspace, paneID: pane.id)
            case .localWorker:
                LocalWorkerPaneView(workspace: workspace, paneID: pane.id, coordinator: localWorker,
                                    historyOnly: false)
            }
    }
}
