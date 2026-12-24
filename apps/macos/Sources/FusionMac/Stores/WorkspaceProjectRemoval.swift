import Foundation
import FusionCore

/// Removes a Project from Fusion. The folder on disk is never touched, and the
/// Project's chats are kept in Archived until the same folder is opened again.
struct ProjectRemoval: Identifiable, Equatable {
    let id = UUID()
    let project: NativeChatProjectReference
    let chatCount: Int

    var title: String { "Remove “\(project.displayName)”?" }
    func message(syncsChats: Bool) -> String {
        let kept = "This removes the Project from Fusion. The folder and its files stay where they are."
        guard chatCount > 0 else { return kept }
        let one = chatCount == 1
        return [kept, one ? "Its chat moves to Archived." : "Its \(chatCount) chats move to Archived.",
                syncsChats ? "Chat sync is on, so \(one ? "it moves" : "they move") to Archived on your other devices too." : nil,
                "Open the same folder again to bring \(one ? "it" : "them") back."].compactMap { $0 }.joined(separator: " ")
    }
}

extension WorkspaceStore {
    var canRemoveProjects: Bool {
        canUseChatLibrary && chatLibrary?.usesFolderStorage == true && chatLibrary?.canMutate == true &&
            !hasPendingConfirmation && !isSelectingChats
    }

    func activeChats(in project: NativeChatProjectReference) -> [NativeChatThreadRecord] {
        guard let library = chatLibrary else { return [] }
        return library.recentThreads.filter { $0.project?.key == project.key && !library.archivedChatIDs.contains($0.id) }
    }

    /// Why the Project has to stay for now, looking at every open window.
    func projectRemovalRefusal(_ project: NativeChatProjectReference) -> String? {
        guard let library = chatLibrary else { return "Your chats are not available yet. Try again in a moment." }
        let name = "“\(project.displayName)”"
        let chats = library.recentThreads.filter { $0.project?.key == project.key }
        if chats.contains(where: { library.hasRunningResponse(threadID: $0.id) }) {
            return "A reply is still running in \(name). Stop it or wait for it to finish, then remove the Project."
        }
        let windows = library.openWorkspaces
        if windows.contains(where: { $0.terminals.hasActiveSession(projectKey: project.key) }) {
            return "A terminal is still running in \(name). Stop it, then remove the Project."
        }
        let owners = windows.flatMap { $0.projectOwners(key: project.key) }
        if owners.contains(where: { $0.editors.hasModifiedBuffers }) {
            return "\(name) has an unsaved file. Save it or discard your changes, then remove the Project."
        }
        if owners.contains(where: { !$0.canChooseFolder }) ||
            activeChats(in: project).contains(where: { !library.canChangeListFlags(threadID: $0.id) }) {
            return "\(name) is still busy. Try again in a moment."
        }
        return nil
    }

    /// Archives the chats first, so a failure part way leaves the Project open.
    func removeProject(_ project: NativeChatProjectReference) async {
        guard let library = chatLibrary, library.sidebarOrder.beginRemoval(project.key) else { return }
        defer { library.sidebarOrder.endRemoval(project.key) }
        do {
            // A chat may be added while earlier ones are being archived.
            while let chat = activeChats(in: project).first {
                library.sidebarOrder.update { $0.noteRemoving(chat.id, from: project.key) }
                try await library.setListFlag(threadID: chat.id, revision: chat.revision, flag: .archived, value: true)
            }
        } catch {
            // Remember only the chats this removal did archive.
            library.sidebarOrder.update {
                $0.removing[project.key]?.removeAll { !library.archivedChatIDs.contains($0) }
                if $0.removing[project.key]?.isEmpty == true { $0.removing[project.key] = nil }
            }
            errorMessage = "Not every chat could be moved to Archived, so “\(project.displayName)” is still in Fusion. Try again."
            return
        }
        library.sidebarOrder.update { $0.finishRemoval(projectKey: project.key) }
        for window in library.openWorkspaces { await window.closeProject(key: project.key) }
        await projects?.forgetAccess(to: project)
        for window in library.openWorkspaces { await window.leaveChats(of: project) }
        for window in library.openWorkspaces {
            window.reconcileChatSelection()
            if window !== self { await window.projects?.loadRecents() }
        }
    }

    /// Opens a listed Project again. Without saved access the user picks its folder.
    @discardableResult
    func openListedProject(_ project: NativeChatProjectReference) -> Task<Void, Never>? {
        guard !hasPendingConfirmation, let projects, projects.canChooseFolder, selectedChatProject?.key != project.key else { return nil }
        return Task { [weak projects] in
            guard let projects else { return }
            if await projects.hasSavedAccess(to: project) { _ = await projects.restoreProject(project) }
            else { projects.chooseFolder(requiringProject: project) }
        }
    }

    /// Opening the folder again brings back the chats its removal archived.
    /// Chats the user archived earlier stay in Archived.
    func bringBackRemovedChats(projectKey key: String) {
        guard let library = chatLibrary, let ids = library.sidebarOrder.order.chatsToBringBack(projectKey: key),
              library.sidebarOrder.beginRemoval(key) else { return }
        Task { [weak self] in
            defer { library.sidebarOrder.endRemoval(key) }
            do {
                for id in ids where library.archivedChatIDs.contains(id) {
                    guard let revision = library.thread(id: id)?.revision else { continue }
                    try await library.setListFlag(threadID: id, revision: revision, flag: .archived, value: false)
                }
                library.sidebarOrder.update { $0.broughtBack(projectKey: key) }
            } catch {
                self?.errorMessage = "Some of this Project’s chats are still in Archived. Open the Project again to bring them back."
            }
        }
    }
}
