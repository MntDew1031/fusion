import Foundation
import FusionCore

extension WorkspaceStore {
    struct FileAssistanceTarget: Identifiable {
        let id: UUID
        let title: String
        let hasSelectedFile: Bool
    }

    var fileAssistanceTargets: [FileAssistanceTarget] {
        guard let projects else { return [] }
        return layout.panes.filter { $0.kind == .code }.compactMap { pane in
            guard let editor = projects.editors.pane(paneID: pane.id), !editor.isRetired else { return nil }
            return .init(id: pane.id, title: editor.selectedBuffer?.displayName ?? "Empty Editor",
                hasSelectedFile: editor.selectedBuffer != nil)
        }
    }

    func useFileInChat(chatPaneID: UUID, editorPaneID: UUID) {
        captureFileAssistance(chatPaneID: chatPaneID, editorPaneID: editorPaneID, mode: .replace)
    }

    func askForNewFile(chatPaneID: UUID, editorPaneID suppliedPaneID: UUID? = nil) {
        guard let chat = chatStore(for: chatPaneID), !chat.isRunning, !isClosed, !isInputFrozen else { return }
        let target: UUID
        if let suppliedPaneID { target = suppliedPaneID }
        else if let existing = fileAssistanceTargets.first { target = existing.id }
        else {
            guard canAddPane else {
                errorMessage = "Close a pane, then choose Ask for a New File to open an editor."
                return
            }
            add(.code)
            guard let created = layout.panes.first(where: { $0.kind == .code && $0.id == layout.focusedPaneID }) else {
                errorMessage = "Open an Editor pane, then ask for a new file."
                return
            }
            target = created.id
        }
        captureFileAssistance(chatPaneID: chatPaneID, editorPaneID: target, mode: .create)
        focus(chatPaneID)
    }

    private func captureFileAssistance(chatPaneID: UUID, editorPaneID: UUID, mode: NativeRuntimeFileMode) {
        guard !isClosed, !isInputFrozen, !hasPendingConfirmation, nativeCloseIsProtected(),
              let projects, let chat = chatStore(for: chatPaneID), !chat.isRunning,
              layout.panes.contains(where: { $0.id == editorPaneID && $0.kind == .code }) else { return }
        do {
            if chat.fileAssistance?.windowID != projects.windowID {
                try chat.bindFileAssistance(projects.makeFileAssistanceStore(paneID: chatPaneID))
            }
            guard let assistance = chat.fileAssistance else { throw NativeFileAssistanceStore.Failure.unavailable }
            let scope = chat.assistanceScope
            let capturedLayout = layout.panes
            try assistance.capture(scope: scope, editorWindow: projects.editors, editorPaneID: editorPaneID, mode: mode,
                ownerIsCurrent: { [weak self, weak projects, weak chat] in
                    guard let self, let projects, let chat else { return false }
                    return !self.isClosed && self.projects === projects && self.chatStore(for: chatPaneID) === chat &&
                        self.layout.panes == capturedLayout && chat.assistanceScope == scope &&
                        self.layout.panes.contains { $0.id == editorPaneID && $0.kind == .code }
                })
            errorMessage = nil
            focus(chatPaneID)
        } catch { errorMessage = error.localizedDescription }
    }

    func applyFileProposal(chatPaneID: UUID, reviewID: UUID) {
        guard !isClosed, !isInputFrozen, !hasPendingConfirmation, nativeCloseIsProtected(), nativeCompositionIsClear(),
              let projects, let chat = chatStore(for: chatPaneID), !chat.isRunning,
              let assistance = chat.fileAssistance else { return }
        do {
            try assistance.consumeReview(id: reviewID, scope: chat.assistanceScope) { input in
                guard self.projects === projects, input.editorWindow === projects.editors,
                      self.layout.panes.contains(where: { $0.id == input.editorPane.paneID && $0.kind == .code }) else {
                    throw NativeFileAssistanceStore.Failure.stale
                }
                if let buffer = input.buffer {
                    try buffer.session.replaceText(input.text)
                } else {
                    // Capacity is checked by the same retained draft insertion API.
                    let draft = try projects.editors.createUntitledDraft(paneID: input.editorPane.paneID, suggestedName: input.suggestedName)
                    try draft.session.replaceText(input.text)
                }
                self.focus(input.editorPane.paneID)
            }
            errorMessage = nil
        } catch { errorMessage = error.localizedDescription }
    }
}
