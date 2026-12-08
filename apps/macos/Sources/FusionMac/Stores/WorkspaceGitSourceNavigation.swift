import Foundation
import FusionCore

/// Git supplies a path hint only. Quick Open and the project's existing file
/// admission decide whether the current regular file can enter the editor.
@MainActor
extension WorkspaceStore {
    func canOpenSelectedGitPreviewFile(paneID: UUID) -> Bool {
        !quickOpen.isPresented && canChangeCodeCanvas(paneID: paneID) &&
            canPresentQuickOpen(in: paneID) &&
            selectedGitSource(paneID: paneID) != nil
    }

    func openSelectedGitPreviewFile(paneID: UUID) {
        guard canOpenSelectedGitPreviewFile(paneID: paneID),
              let source = selectedGitSource(paneID: paneID) else { return }
        let anchor = source.anchor, preview = source.preview, reference = source.reference
        let originIsCurrent = { [weak self, weak owner = source.owner, weak session = source.session] in
            guard let self, let owner, let session,
                  self.projects === owner, self.git.sessions[paneID] === session,
                  self.targetCodePaneID() == paneID,
                  let current = self.selectedGitSource(paneID: paneID) else { return false }
            return current.owner === owner && current.session === session &&
                current.anchor == anchor && current.preview == preview &&
                current.reference == reference
        }
        focus(paneID)
        guard targetCodePaneID() == paneID, canPresentQuickOpen, originIsCurrent() else { return }
        presentQuickOpen(fileReference: reference, referenceIsCurrent: originIsCurrent)
        if !quickOpen.isPresented {
            errorMessage = "The editor is busy. Finish the current action, then open the file again."
        }
    }

    private func selectedGitSource(paneID: UUID) -> GitPreviewSource? {
        guard let owner = projects, let selection = owner.selection,
              let session = git.sessions[paneID], session.isCurrent, session.isSettled,
              session.phase == .ready, session.selection == selection, session.paneID == paneID,
              let status = session.receipt, status.selection == selection,
              let anchor = session.previewSelection, let preview = session.preview,
              session.previewPhase == .ready, preview.selection == selection,
              preview.generation == session.generation, preview.anchor == anchor,
              anchor.project == selection, anchor.paneID == paneID, anchor.sessionID == session.id,
              anchor.statusOperationID == status.operationID, anchor.statusGeneration == status.generation,
              anchor.head == status.status.head, anchor.branch == status.status.branch,
              status.status.entries.filter({ $0.path.bytes == anchor.entry.path.bytes }) == [anchor.entry],
              !status.recognizedRecoveryPaths.contains(anchor.entry.path.bytes),
              anchor.entry.modes.allSatisfy({ ["000000", "100644", "100755"].contains($0) }),
              case .text = preview.payload,
              let reference = ChatFileReference.fromGitPath(anchor.entry.path.bytes) else { return nil }

        switch (anchor.scope, anchor.entry.kind) {
        case (.staged, .ordinary), (.workingTree, .ordinary), (.workingTree, .unmerged):
            // The current worktree file must be regular. A deletion, symlink, or
            // submodule can still have a textual Git diff but no editor source.
            guard anchor.entry.indexStatus != 68, anchor.entry.worktreeStatus != 68,
                  anchor.entry.modes.last == "100644" || anchor.entry.modes.last == "100755" else { return nil }
        case (.untracked, .untracked): break
        default: return nil
        }
        return GitPreviewSource(owner: owner, session: session, anchor: anchor,
                                preview: preview, reference: reference)
    }
}

private struct GitPreviewSource {
    let owner: ProjectWindowStore
    let session: NativeGitSession
    let anchor: NativeGitPreviewSelection
    let preview: NativeGitReadOperation.PreviewReceipt
    let reference: ChatFileReference
}
