import Foundation

@MainActor
extension WorkspaceStore {
    var canFindFocusedDocument: Bool {
        focusedFindTerminal?.canShowFind == true ||
        focusedFindSession?.canShowFind == true ||
        focusedFindBrowser?.canShowFind == true
    }

    @discardableResult
    func findFocusedDocument() -> Bool {
        if let terminal = focusedFindTerminal { return terminal.showFind() }
        if let session = focusedFindSession { return session.showFind() }
        guard let browser = focusedFindBrowser else { return false }
        return findActiveBrowser()
    }

    private var focusedFindTerminal: NativeTerminalRendererBinding? {
        guard !quickOpen.isPresented, !isClosed, !isInputFrozen, !hasPendingConfirmation, nativeCompositionIsClear(),
              isPaneVisible(layout.focusedPaneID),
              layout.panes.contains(where: { $0.id == layout.focusedPaneID && $0.kind == .terminal }) else { return nil }
        return terminals.renderers[layout.focusedPaneID]
    }

    private var focusedFindSession: NativeEditorSession? {
        guard !quickOpen.isPresented, !isClosed, !isInputFrozen, !hasPendingConfirmation, isPaneVisible(layout.focusedPaneID),
              let owner = projects, owner.phase == .idle,
              layout.panes.contains(where: { $0.id == layout.focusedPaneID && $0.kind == .code }),
              let pane = owner.editors.pane(paneID: layout.focusedPaneID), !pane.isRetired,
              let buffer = pane.selectedBuffer else { return nil }
        return buffer.session
    }

    private var focusedFindBrowser: LocalPreviewSession? {
        guard !quickOpen.isPresented, !isClosed, !isInputFrozen, !hasPendingConfirmation,
              isPaneVisible(layout.focusedPaneID),
              layout.panes.contains(where: { $0.id == layout.focusedPaneID && $0.kind == .browser }),
              let session = browsers.session(for: layout.focusedPaneID),
              !session.isTornDown else { return nil }
        return session
    }
}
