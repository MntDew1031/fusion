import Foundation

@MainActor
extension WorkspaceStore {
    /// Open a user-clicked chat source in a fresh in-app browser pane.
    func openChatWebSource(_ url: URL, chat: NativeChatPaneStore, chatPaneID: UUID,
                           threadID: UUID?, selectionGeneration: UInt64) {
        guard !isClosed, !isInputFrozen, !hasPendingConfirmation, isPaneVisible(chatPaneID),
              chatStore(for: chatPaneID) === chat, chat.selectedThreadID == threadID,
              chat.selectionGeneration == selectionGeneration,
              case .success(let admitted) = LocalPreviewURLPolicy.validate(url) else { return }
        let previousIDs = Set(layout.panes.map(\.id))
        add(.browser)
        guard let pane = layout.panes.first(where: { $0.kind == .browser && !previousIDs.contains($0.id) }),
              let session = browsers.session(for: pane.id) else { return }
        session.navigate(to: admitted.absoluteString)
    }

    /// A finalized assistant message may propose a path but cannot supply a grant.
    /// Bind the click to its original chat and project before discovery starts.
    func openChatFileReference(_ reference: ChatFileReference, chat: NativeChatPaneStore,
                              chatPaneID: UUID, threadID: UUID, selectionGeneration: UInt64,
                              sourceLine: Int? = nil, isOriginCurrent: @escaping () -> Bool = { true }) {
        guard isOriginCurrent(), sourceLine.map({ $0 > 0 }) ?? true,
              chatStore(for: chatPaneID) === chat,
              chat.selectedThreadID == threadID,
              chat.selectionGeneration == selectionGeneration,
              let project = associatedProject(for: chatPaneID),
              project.key == selectedChatProject?.key,
              let owner = projects, let selection = owner.selection,
              !quickOpen.isPresented, chatFileLinkOpening == nil, !isClosed, !isInputFrozen,
              !hasPendingConfirmation, nativeCloseIsProtected() else {
            errorMessage = "Open this chat’s approved project before opening its file links."
            return
        }
        select(.code)
        let originIsCurrent = { [weak self, weak chat, weak owner] in
            guard let self, let chat, let owner else { return false }
            return isOriginCurrent() && self.chatStore(for: chatPaneID) === chat &&
                chat.selectedThreadID == threadID && chat.selectionGeneration == selectionGeneration &&
                self.associatedProject(for: chatPaneID)?.key == project.key &&
                self.selectedChatProject?.key == project.key &&
                self.projects === owner && owner.selection == selection
        }
        guard let targetPaneID = targetCodePaneID() else { return }
        let codePaneIDs = layout.panes.filter { $0.kind == .code }.map(\.id)
        chatFileLinkOpening = Task { [weak self, weak owner] in
            guard let self, let owner else { return }
            defer { self.chatFileLinkOpening = nil }
            guard originIsCurrent(), self.targetCodePaneID() == targetPaneID,
                  self.layout.panes.filter({ $0.kind == .code }).map(\.id) == codePaneIDs else { return }
            // New Code panes have an editor immediately but acquire their project
            // tree asynchronously. Join the existing owner operation before lookup.
            await owner.syncPanes(codePaneIDs)
            guard await owner.waitForPaneSetup(paneID: targetPaneID, selection: selection),
                  originIsCurrent(), self.targetCodePaneID() == targetPaneID,
                  self.layout.panes.filter({ $0.kind == .code }).map(\.id) == codePaneIDs else { return }
            self.presentQuickOpen(fileReference: reference, sourceLine: sourceLine, referenceIsCurrent: originIsCurrent)
            if !self.quickOpen.isPresented {
                self.errorMessage = "The editor is busy. Finish the current action, then open the file link again."
            }
        }
    }
}
