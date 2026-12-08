import SwiftUI

/// Read failures and explicit preview requests remain inspectable beside the
/// Explorer. Normal editor activation transfers through the same consent broker.
struct ProjectEditorPreviewCanvas: View {
    let workspace: WorkspaceStore
    let paneID: UUID
    let preview: ProjectFilePreviewStore

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ProjectFileOriginLabel(.thisMac).padding(.horizontal, 12).padding(.top, 6)
            ProjectFilePreviewView(preview: preview, onFocus: { workspace.recordKeyboardFocus(paneID) },
            canEditCopy: !workspace.hasPendingConfirmation && workspace.nativeCloseIsProtected(),
            onEditCopy: { previewID, documentID in
                workspace.editPreviewCopy(paneID: paneID, previewID: previewID, documentID: documentID)
            },
            canOpenInEditor: !workspace.hasPendingConfirmation && !workspace.isInputFrozen &&
                workspace.nativeCloseIsProtected() && workspace.projects?.canOpenPreviewInEditor(paneID: paneID) == true,
            onOpenInEditor: { previewID, documentID in
                workspace.openPreviewInEditor(paneID: paneID, previewID: previewID, documentID: documentID)
            })
        }
    }
}
