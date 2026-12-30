import Foundation
import FusionCore

/// Window-local composer references. They carry no file contents or access grant.
struct NativeProjectChatContext {
    static let maximumItems = 8
    static let maximumUTF8Bytes = 8_192

    enum AddResult: Equatable {
        case added, alreadyAdded, itemLimit, byteLimit

        var refusal: String? {
            switch self {
            case .added, .alreadyAdded: nil
            case .itemLimit: "Project context is limited to \(NativeProjectChatContext.maximumItems) references. Remove one from Chat to add another."
            case .byteLimit: "Project context reached its \(NativeProjectChatContext.maximumUTF8Bytes)-byte reference limit. Remove a reference from Chat or choose a shorter path."
            }
        }
    }

    struct Item: Hashable, Identifiable {
        let path: ProjectRelativePath
        let symbol: String?
        let line: Int?

        var id: Self { self }
        var label: String {
            let pathLabel = path.components.map(ProjectDisplayPath.component).joined(separator: "/")
            let location = line.map { "\(pathLabel):\($0)" } ?? pathLabel
            return symbol.map { "\($0) · \(location)" } ?? location
        }
    }

    private(set) var selection: ProjectSelectionContext?
    private(set) var items: [Item] = []

    mutating func add(_ item: Item, selection: ProjectSelectionContext) -> AddResult {
        if self.selection != selection {
            self.selection = selection
            items.removeAll()
        }
        if items.contains(item) { return .alreadyAdded }
        guard items.count < Self.maximumItems else { return .itemLimit }
        let bytes = items.reduce(item.label.utf8.count) { $0 + $1.label.utf8.count }
        guard bytes <= Self.maximumUTF8Bytes else { return .byteLimit }
        items.append(item)
        return .added
    }

    mutating func remove(_ item: Item) { items.removeAll { $0 == item } }
}

@MainActor
extension WorkspaceStore {
    struct ProjectChatContextTarget: Equatable {
        let paneID: UUID
        let threadID: UUID?
        let generation: UInt64
        let identity: ObjectIdentifier
    }

    var projectChatContextTarget: ProjectChatContextTarget? {
        let visible = layout.panes.filter { $0.kind == .chat && isPaneVisible($0.id) }
        guard visible.count == 1, let paneID = visible.first?.id,
              let chat = chatStore(for: paneID) else { return nil }
        return projectChatContextTarget(for: chat)
    }

    func projectChatContextTarget(for chat: NativeChatPaneStore) -> ProjectChatContextTarget? {
        guard canUseChatLibrary, !hasPendingConfirmation, chatStore(for: chat.paneID) === chat,
              isPaneVisible(chat.paneID), chat.state != .closed, !chat.isRunning,
              chat.unavailableComposerThreadID == nil else { return nil }
        return .init(paneID: chat.paneID, threadID: chat.selectedThreadID,
                     generation: chat.selectionGeneration, identity: ObjectIdentifier(chat))
    }

    func quoteSelectionInChat(_ text: String, target: ProjectChatContextTarget?) {
        guard let target, target == projectChatContextTarget, let chat = chatStore(for: target.paneID),
              canInteractWithWorkPanel, !quickOpen.isPresented, nativeCloseIsProtected(), nativeCompositionIsClear(),
              !terminals.hasMarkedText else {
            errorMessage = "Show a single chat composer and try again."
            return
        }
        focus(target.paneID)
        guard layout.focusedPaneID == target.paneID, target == projectChatContextTarget,
              chatStore(for: target.paneID) === chat, canInteractWithWorkPanel else {
            errorMessage = "Show a single chat composer and try again."
            return
        }
        guard let candidate = NativeChatSelectionQuote.appending(text, to: chat.draft) else {
            errorMessage = "Select a smaller amount of text or shorten the current draft."
            return
        }
        chat.draft = candidate
    }

    func addOpenFileToChat(paneID: UUID, buffer: EditorBufferStore,
                           target: ProjectChatContextTarget?) {
        guard let target, target == projectChatContextTarget,
              let chat = chatStore(for: target.paneID),
              let owner = projects, let selection = owner.selection,
              let pane = owner.editors.pane(paneID: paneID), pane.selectedBuffer === buffer,
              owner.isSourceSaveEligible(bufferID: buffer.id, paneID: paneID),
              let source = buffer.document.source, let preview = owner.filePreview,
              canChangeCodeCanvas(paneID: paneID), canInteractWithWorkPanel,
              nativeCloseIsProtected(),
              chat.projectChatContextProfileID == selection.profileID,
              chatProjectMatchesSelection(paneID: target.paneID) else {
            errorMessage = "Open a current project file beside a single Chat pane, then try again."
            return
        }
        guard !buffer.isModified else {
            errorMessage = "Save or reopen this file before adding it to Chat."
            return
        }
        let existing = chat.composerAttachments
        let generation = buffer.sourceGeneration
        let baseline = buffer.document.baseline.bytes
        let current: @MainActor @Sendable () -> Bool = { [weak self, weak owner, weak pane, weak buffer, weak chat] in
            guard let self, let owner, let pane, let buffer, let chat else { return false }
            return self.projects === owner && owner.selection == selection &&
                owner.editors.pane(paneID: paneID) === pane && pane.selectedBuffer === buffer &&
                buffer.sourceGeneration == generation && buffer.document.source == source &&
                !buffer.isModified && buffer.document.baseline.bytes == baseline &&
                owner.isSourceSaveEligible(bufferID: buffer.id, paneID: paneID) &&
                self.canChangeCodeCanvas(paneID: paneID) && self.canInteractWithWorkPanel &&
                self.nativeCloseIsProtected() &&
                self.nativeCompositionIsClear() && !self.terminals.hasMarkedText &&
                target == self.projectChatContextTarget && self.chatStore(for: target.paneID) === chat &&
                chat.projectChatContextProfileID == selection.profileID &&
                self.chatProjectMatchesSelection(paneID: target.paneID)
        }
        Task {
            do {
                let snapshot = try await preview.readAttachment(selection: selection, source: source, isCurrent: current)
                guard current(), chat.composerAttachments == existing else { return }
                guard snapshot.baseline.bytes == baseline else {
                    errorMessage = "Save or reopen this file before adding it to Chat."
                    return
                }
                guard let provider = selectedChatProviderKind(paneID: target.paneID) else {
                    errorMessage = "Choose a Chat model before adding this file."
                    return
                }
                guard current(), chat.composerAttachments == existing else { return }
                focus(target.paneID)
                guard layout.focusedPaneID == target.paneID, current(), chat.composerAttachments == existing else {
                    errorMessage = "Show the current Chat pane and try again."
                    return
                }
                if provider.isSubscription {
                    let path = source.relativePath.components.map(ProjectDisplayPath.component).joined(separator: "/")
                    quoteSelectionInChat("File: \(path)\n\(snapshot.text)", target: target)
                } else {
                    let name = source.relativePath.components.last.map(ProjectDisplayPath.component) ?? buffer.displayName
                    let attached = try NativeComposerAttachment.admittingProjectText(
                        name: name, bytes: snapshot.baseline.bytes, existing: existing)
                    guard layout.focusedPaneID == target.paneID, current(),
                          chat.composerAttachments == existing else { return }
                    chat.replaceComposerAttachments(attached, generation: target.generation)
                }
            } catch {
                if projects === owner, owner.selection == selection,
                   owner.editors.pane(paneID: paneID) === pane, pane.selectedBuffer === buffer,
                   buffer.document.source == source, target == projectChatContextTarget {
                    errorMessage = buffer.isModified || buffer.document.baseline.bytes != baseline
                        ? "Save or reopen this file before adding it to Chat."
                        : (error as? LocalizedError)?.errorDescription ??
                            "The open file changed or could not be read safely. Open it again and retry."
                }
            }
        }
    }

    func addProjectChatContext(entry: ProjectEntry, hit: ProjectRepositorySearch.Hit? = nil,
                               discovery: ProjectQuickOpenDiscovery? = nil, paneID: UUID,
                               owner: ProjectWindowStore, tree: ProjectTreeStore,
                               selection: ProjectSelectionContext, target: ProjectChatContextTarget?) -> String? {
        guard projects === owner, owner.selection == selection, owner.trees[paneID] === tree,
              owner.canChooseFolder, canChangeCodeCanvas(paneID: paneID), nativeCloseIsProtected(),
              !quickOpen.isPresented, let editor = owner.editors.pane(paneID: paneID),
              !editor.isRetired, !editor.isEditingSuspended,
              tree.context == ProjectTreeStore.Context(profileID: selection.profileID,
                  grantID: selection.grantID, grantRevision: selection.grantRevision,
                  rootIdentity: selection.rootIdentity), !tree.isResetting,
              entry.kind == .regularFile, entry.fileIdentity != nil else {
            return "This file is no longer available in the selected project."
        }
        if let hit, let discovery {
            guard hit.entry == entry, discovery.targetPaneID == paneID,
                  owner.containsRepositorySearchHit(hit, discovery: discovery) else {
                return "This search result has changed. Run the search again to add it."
            }
        } else if hit != nil || discovery != nil || !tree.containsCurrent(entry) {
            return "This file is no longer available in the selected project."
        }
        guard let target, target == projectChatContextTarget, let chat = chatStore(for: target.paneID),
              chat.projectChatContextProfileID == selection.profileID,
              chatProjectMatchesSelection(paneID: target.paneID) else {
            return "Show a single Chat pane for this project, then add the reference again."
        }
        let item = NativeProjectChatContext.Item(path: entry.id.relativePath, symbol: hit?.symbol, line: hit?.line)
        return chat.addProjectChatContext(item, selection: selection).refusal
    }

    func addMentionToChat(_ entry: ProjectEntry, discovery: ProjectQuickOpenDiscovery, target: ProjectChatContextTarget) -> String? {
        guard layout.focusedPaneID == target.paneID, let chat = chatStore(for: target.paneID),
              target == projectChatContextTarget(for: chat), !isInputFrozen, !quickOpen.isPresented, nativeCloseIsProtected(),
              nativeCompositionIsClear(), !terminals.hasMarkedText, let owner = projects, owner.canChooseFolder,
              discovery.purpose == .composerReference, discovery.targetPaneID == target.paneID,
              entry.fileIdentity != nil, owner.containsDiscoveredFile(entry, discovery: discovery),
              chat.projectChatContextProfileID == discovery.selection.profileID,
              chatProjectMatchesSelection(paneID: target.paneID) else {
            return "This file is no longer available in the selected project."
        }
        let reference = NativeProjectChatContext.Item(path: entry.id.relativePath, symbol: nil, line: nil)
        return chat.addProjectChatContext(reference, selection: discovery.selection).refusal
    }

    func changeProjectChatContext(_ operation: (NativeChatPaneStore) -> String?, selection: ProjectSelectionContext,
                                  target: ProjectChatContextTarget?) -> String? {
        guard let target, let chat = chatStore(for: target.paneID), target == projectChatContextTarget(for: chat),
              chat.projectChatContext.selection == selection, projects?.selection == selection,
              projects?.phase == .idle, !quickOpen.isPresented, nativeCloseIsProtected(),
              nativeCompositionIsClear(), !terminals.hasMarkedText,
              chatProjectMatchesSelection(paneID: target.paneID) else {
            return "The chat or project changed. Open the current Chat context and try again."
        }
        return operation(chat)
    }

    func insertProjectChatContextInPrompt(selection: ProjectSelectionContext, target: ProjectChatContextTarget?) -> String? {
        changeProjectChatContext({ chat in
            guard !chat.projectChatContext.items.isEmpty else { return nil }
            let references = chat.projectChatContext.items.map { "- " + String(reflecting: $0.label) }
            let section = "Project references\n" + references.joined(separator: "\n")
            guard !chat.draft.hasSuffix(section) else { return nil }
            let candidate = chat.draft.isEmpty ? section : chat.draft + "\n\n" + section
            chat.draft = candidate
            return chat.draft.utf8.elementsEqual(candidate.utf8) ? nil
                : "The prompt limit was reached. Shorten the draft before inserting project references."
        }, selection: selection, target: target)
    }
}
