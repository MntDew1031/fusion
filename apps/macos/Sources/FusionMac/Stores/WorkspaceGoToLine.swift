import Foundation

@MainActor
extension WorkspaceStore {
    var canGoToLineInFocusedDocument: Bool {
        focusedGoToLineTarget?.session.canCompleteCode == true
    }

    /// Presents against the selected retained editor, then keeps routing bound
    /// to that exact owner while the native sheet temporarily owns key focus.
    @discardableResult
    func goToLineInFocusedDocument() -> Bool {
        guard let target = focusedGoToLineTarget,
              let nativeTarget = target.session.captureGoToLineTarget(),
              focusedGoToLineTarget?.matches(target) == true else { return false }
        return NativeEditorGoToLinePrompt.present(target: nativeTarget) {
            self.focusedGoToLineTarget?.matches(target) == true
        }
    }

    private var focusedGoToLineTarget: GoToLineWorkspaceTarget? {
        let paneID = layout.focusedPaneID
        guard let target = goToLineTarget(paneID: paneID),
              nativeCompositionIsClear(),
              goToLineTarget(paneID: paneID)?.matches(target) == true else { return nil }
        return target
    }

    private func goToLineTarget(paneID: UUID) -> GoToLineWorkspaceTarget? {
        guard !quickOpen.isPresented, !isClosed, !isInputFrozen, !hasPendingConfirmation,
              layout.focusedPaneID == paneID, isPaneVisible(paneID),
              layout.panes.contains(where: { $0.id == paneID && $0.kind == .code }),
              let owner = projects, owner.phase == .idle,
              !owner.editors.isEditingSuspended,
              let pane = owner.editors.pane(paneID: paneID), !pane.isRetired,
              !pane.isEditingSuspended, !pane.hasActiveCloseTransaction,
              pane.pendingClose == nil,
              let buffer = pane.selectedBuffer,
              pane.buffers.contains(where: { $0 === buffer }),
              !Self.previewBlocksGoToLine(owner.filePreview, paneID: paneID)
        else { return nil }
        return GoToLineWorkspaceTarget(owner: owner, pane: pane, buffer: buffer, session: buffer.session)
    }

    private static func previewBlocksGoToLine(_ preview: ProjectFilePreviewStore?, paneID: UUID) -> Bool {
        guard let preview, preview.ownerPaneID == paneID else { return false }
        switch preview.state {
        case .reading, .cancelling, .preview, .failed: return true
        case .idle, .awaitingConsent, .closed: return false
        }
    }

    private struct GoToLineWorkspaceTarget {
        let owner: ProjectWindowStore
        let pane: EditorPaneStore
        let buffer: EditorBufferStore
        let session: NativeEditorSession

        func matches(_ other: Self) -> Bool {
            owner === other.owner && pane === other.pane && buffer === other.buffer && session === other.session
        }
    }
}
