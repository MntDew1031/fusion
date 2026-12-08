import Foundation

extension WorkspaceStore {
    /// Captured by a native menu. An old menu cannot act on a new selection,
    /// replacement owner, or a different buffer in the same pane.
    struct LanguageServiceAction {
        let projects: ProjectWindowStore
        let owner: ProjectLanguageServiceCoordinator
        let selection: ProjectSelectionContext
        let receipt: ProjectLanguageServiceCoordinator.Receipt
        let pane: EditorPaneStore?
        let buffer: EditorBufferStore?
        let sourceGeneration: UUID?
        let quitRegistrationID: UUID
    }

    func languageServiceAction(pane: EditorPaneStore? = nil) -> LanguageServiceAction? {
        guard let projects, let owner = projects.languageServices,
              let quitRegistrationID = languageServiceQuitRegistrationID,
              let selection = projects.selection else { return nil }
        let action = LanguageServiceAction(projects: projects, owner: owner,
            selection: selection, receipt: owner.receipt, pane: pane, buffer: pane?.selectedBuffer,
            sourceGeneration: pane?.selectedBuffer?.sourceGeneration, quitRegistrationID: quitRegistrationID)
        return isCurrentLanguageServiceAction(action) ? action : nil
    }

    func canEnableLanguageService(_ action: LanguageServiceAction?) -> Bool {
        guard let action, isCurrentLanguageServiceAction(action) else { return false }
        return action.owner.canEnable
    }

    func canStopLanguageService(_ action: LanguageServiceAction?) -> Bool {
        guard let action, isCurrentLanguageServiceAction(action) else { return false }
        return action.owner.phase == .starting || action.owner.phase == .ready
    }

    @discardableResult
    func enableLanguageService(_ action: LanguageServiceAction?) -> Bool {
        guard canEnableLanguageService(action), let action else { return false }
        return action.owner.enable()
    }

    @discardableResult
    func stopLanguageService(_ action: LanguageServiceAction?) -> Bool {
        guard canStopLanguageService(action), let action else { return false }
        action.owner.invalidate()
        return true
    }

    private func isCurrentLanguageServiceAction(_ action: LanguageServiceAction) -> Bool {
        guard admitsLanguageServiceAction,
              languageServiceQuitRegistrationID == action.quitRegistrationID,
              projects === action.projects, action.projects.phase == .idle,
              action.projects.selection == action.selection,
              action.projects.languageServices === action.owner,
              action.owner.receipt == action.receipt else { return false }
        if let pane = action.pane {
            if let preview = action.projects.filePreview,
               ProjectFilePreviewPresentation.showsSurface(state: preview.state,
                    ownerPaneID: preview.ownerPaneID, paneID: pane.paneID) { return false }
            guard isPaneVisible(pane.paneID), action.projects.editors.panes[pane.paneID] === pane,
                  !pane.isRetired, !pane.isEditingSuspended, pane.pendingClose == nil,
                  let buffer = action.buffer, pane.selectedBuffer === buffer,
                  buffer.sourceGeneration == action.sourceGeneration,
                  pane.isAdmittedSourceEditor(buffer.id), !buffer.session.isClosed,
                  buffer.document.source?.relativePath.components.last
                    .flatMap({ String(data: $0.bytes, encoding: .utf8) })?.hasSuffix(".swift") == true else { return false }
        }
        return true
    }
}
