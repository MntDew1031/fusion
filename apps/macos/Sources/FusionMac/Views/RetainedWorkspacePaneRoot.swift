import AppKit
import FusionCore
import Observation
import SwiftUI

@MainActor @Observable final class RetainedPanePresentation {
    var isVisible = false
    var isPrimary = false
    var showsHeader = false
    var chats: NativeChatLibraryService?
    var models: NativeModelConnectionStore?
    var chatModels: NativeChatModelSelectionStore?
    var codex: NativeCodexSubscriptionStore?
    var claude: NativeClaudeSubscriptionStore?
    var localWorker: NativeLocalWorkerTaskCoordinator?
}

/// Constructed once per live pane ID. Visibility changes never replace this root.
struct RetainedWorkspacePaneRoot: View {
    let workspace: WorkspaceStore
    let pane: PaneInstance
    let presentation: RetainedPanePresentation
    var usesChatToolbar = false
    @FocusState private var keyboardTarget: PaneKeyboardTarget?
    private var role: WorkspacePaneRole { presentation.isPrimary ? .primary : .contextual }

    var body: some View {
        VStack(spacing: 0) {
            WorkspacePaneHeader(workspace: workspace, pane: pane, keyboardFocus: $keyboardTarget)
                .frame(height: presentation.showsHeader && pane.kind != .chat ? WorkspacePaneHeader.height : 0)
                .clipped()
                .disabled(!presentation.showsHeader || !presentation.isVisible || pane.kind == .chat)
                .accessibilityHidden(!presentation.showsHeader || pane.kind == .chat)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .foregroundStyle(Spectrum.text)
        .background(role.background)
        .environment(\.workspacePaneRole, role)
        .environment(\.workspaceUsesChatToolbar, usesChatToolbar && workspace.layout.poppedPanes[pane.id] == nil)
        .tint(Spectrum.accent)
        .focusedSceneValue(\.workspaceStore, workspace)
        .background {
            let request = workspace.keyboardFocusRequest
            RetainedPaneFocusAnchor(requestID: !workspace.quickOpen.isPresented && presentation.isVisible && request?.paneID == pane.id ? request?.requestID : nil) {
                guard !workspace.quickOpen.isPresented, presentation.isVisible, workspace.isPaneVisible(pane.id),
                      let request, workspace.keyboardFocusRequest == request else { return }
                // Code focus is admitted by its retained native editor mount.
                if pane.kind == .chat { keyboardTarget = .composer(pane.id) }
                else if presentation.showsHeader && workspace.projects?.editors.pane(paneID: pane.id)?.selectedBuffer == nil {
                    keyboardTarget = .header(pane.id)
                }
            }
        }
        .onChange(of: workspace.quickOpen.isPresented) { _, presented in
            if presented { keyboardTarget = nil }
        }
        .onChange(of: presentation.isVisible) { _, visible in
            if !visible { keyboardTarget = nil }
        }
        .onChange(of: keyboardTarget) { _, target in
            guard presentation.isVisible, let target else { return }
            workspace.recordKeyboardFocus(target.paneID)
        }
    }

    @ViewBuilder private var content: some View {
        if pane.kind == .chat {
            if let chats = presentation.chats, let models = presentation.models,
               let chatModels = presentation.chatModels, let codex = presentation.codex, let claude = presentation.claude {
                WorkspacePaneContent(workspace: workspace, pane: pane, keyboardFocus: $keyboardTarget, localWorker: presentation.localWorker)
                    .environment(chats).environment(models)
                    .environment(chatModels).environment(codex).environment(claude)
            } else {
                ProgressView("Preparing chat…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if let models = presentation.models {
            WorkspacePaneContent(workspace: workspace, pane: pane, keyboardFocus: $keyboardTarget, localWorker: presentation.localWorker)
                .environment(models)
        } else {
            WorkspacePaneContent(workspace: workspace, pane: pane, keyboardFocus: $keyboardTarget, localWorker: presentation.localWorker)
        }
    }
}

/// Waits for the exact retained root to be visible. Never flushes parent layout.
private struct RetainedPaneFocusAnchor: NSViewRepresentable {
    let requestID: UUID?
    let onReady: () -> Void
    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) { view.update(requestID, action: onReady) }
    final class Anchor: NSView {
        private var requestID: UUID?
        private var deliveredID: UUID?
        private var action: (() -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        func update(_ id: UUID?, action: @escaping () -> Void) {
            requestID = id; self.action = action
            schedule()
        }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); schedule() }
        override func layout() { super.layout(); schedule() }
        private func schedule() {
            guard let id = requestID, id != deliveredID else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.requestID == id, self.deliveredID != id,
                      self.window != nil, !self.isHiddenOrHasHiddenAncestor,
                      self.bounds.width > 0 else { return }
                self.deliveredID = id
                self.action?()
            }
        }
    }
}

extension EnvironmentValues {
    @Entry var workspaceUsesChatToolbar = false
}
