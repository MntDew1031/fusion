import Foundation

@MainActor
extension WorkspaceStore {
    var canCompleteFocusedDocument: Bool {
        focusedCompletionTarget?.session.canCompleteCode == true
    }

    /// Routes only to the selected retained editor that already owns native
    /// completion. This command neither moves focus nor starts a language service.
    @discardableResult
    func completeFocusedDocument() -> Bool {
        guard let target = focusedCompletionTarget else { return false }
        return target.session.completeCode {
            self.focusedCompletionTarget?.matches(target) == true
        }
    }

    private var focusedCompletionTarget: CompletionTarget? {
        let paneID = layout.focusedPaneID
        guard let target = completionTarget(paneID: paneID),
              nativeCompositionIsClear(),
              completionTarget(paneID: paneID)?.matches(target) == true
        else { return nil }
        return target
    }

    /// AppKit composition probing is a synchronous callback boundary. Build the
    /// candidate on both sides so a close, confirmation, owner replacement, or
    /// selection change made by that callback cannot leave a stale target.
    private func completionTarget(paneID: UUID) -> CompletionTarget? {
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
              !Self.previewBlocksCompletion(owner.filePreview, paneID: paneID)
        else { return nil }
        return CompletionTarget(owner: owner, pane: pane, buffer: buffer, session: buffer.session)
    }

    private static func previewBlocksCompletion(_ preview: ProjectFilePreviewStore?, paneID: UUID) -> Bool {
        guard let preview, preview.ownerPaneID == paneID else { return false }
        switch preview.state {
        case .reading, .cancelling, .preview, .failed: return true
        case .idle, .awaitingConsent, .closed: return false
        }
    }

    private struct CompletionTarget {
        let owner: ProjectWindowStore
        let pane: EditorPaneStore
        let buffer: EditorBufferStore
        let session: NativeEditorSession

        func matches(_ other: Self) -> Bool {
            owner === other.owner && pane === other.pane && buffer === other.buffer && session === other.session
        }
    }
}
