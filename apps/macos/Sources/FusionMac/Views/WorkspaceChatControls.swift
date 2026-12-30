import SwiftUI

struct WorkspaceChatActions<ExtraActions: View, Title: View>: View {
    @Environment(NativeChatLibraryService.self) private var chats
    @Environment(NativeChatModelSelectionStore.self) private var chatModels
    let workspace: WorkspaceStore
    let paneID: UUID?
    let chat: NativeChatPaneStore?
    let localWorker: NativeLocalWorkerTaskCoordinator?
    let chatFirst: Bool
    @ViewBuilder let extraActions: () -> ExtraActions
    @ViewBuilder let title: () -> Title
    @State private var showingExecutionHistory = false
    @State private var previousCodingTasksPaneID: UUID?
    @State private var memoryWorkspaceKeys: [String] = []
    @State private var memoryWorkspaceVaultID: UUID?
    @State private var memoryDestinationOptions: NativeChatMemoryDestinationOptions?
    @State private var memoryDestinationError: String?

    private struct MemoryMenuKey: Equatable {
        let threadID: UUID?
        let generation: UInt64?
        let enabled: Bool
        let running: Bool
        let grantRevision: UInt64
        let contentRevision: UInt64
        let workspaceKey: String?
    }

    private var memoryMenuKey: MemoryMenuKey {
        let access = chat?.composerMemoryVaultAccess
        return .init(threadID: chat?.selectedThreadID, generation: chat?.selectionGeneration,
            enabled: chat?.memoryToolsEnabled == true,
            running: chat?.isRunning == true,
            grantRevision: access?.bookmarks.revisions[chats.ownerID] ?? 0,
            contentRevision: access?.bookmarks.contentRevisions[chats.ownerID] ?? 0,
            workspaceKey: chat?.memoryWorkspace(vaultID: access?.grant(chats.ownerID)?.id))
    }

    init(workspace: WorkspaceStore, paneID: UUID?, chat: NativeChatPaneStore?,
         localWorker: NativeLocalWorkerTaskCoordinator?, chatFirst: Bool = false,
         @ViewBuilder extraActions: @escaping () -> ExtraActions,
         @ViewBuilder title: @escaping () -> Title) {
        self.workspace = workspace
        self.paneID = paneID
        self.chat = chat
        self.localWorker = localWorker
        self.chatFirst = chatFirst
        self.extraActions = extraActions
        self.title = title
    }

    var body: some View {
        Menu {
            if chatFirst {
                Section("Chat") {
                    Button("New Work Tab", systemImage: "plus") { workspace.requestNewWorkTab() }
                        .disabled(workspace.destination.paneKind == nil || workspace.maximizedPaneID != nil
                            || !workspace.canInteractWithWorkPanel)
                        .accessibilityIdentifier("workspace.titlebar.newWorkTab")
                    if let chat, let paneID { chatActions(chat, paneID: paneID) }
                }
                extraActions()
            } else {
                extraActions()
                if let chat, let paneID { chatActions(chat, paneID: paneID) }
            }
        } label: {
            title()
        }
        .sheet(isPresented: Binding(
            get: { previousCodingTasksPaneID != nil },
            set: { if !$0 { previousCodingTasksPaneID = nil } }
        )) {
            if let paneID = previousCodingTasksPaneID {
                LocalWorkerPaneView(workspace: workspace, paneID: paneID, coordinator: localWorker, historyOnly: true)
                    .frame(minWidth: 680, minHeight: 480)
            }
        }
        .sheet(isPresented: $showingExecutionHistory) {
            NativeAgentRunHistoryView(library: chats, threadID: chat?.selectedThreadID)
        }
        .task(id: memoryMenuKey) { await refreshMemoryWorkspaces() }
    }

    @ViewBuilder private func chatActions(_ chat: NativeChatPaneStore, paneID: UUID) -> some View {
        Button("Focus Chat") { workspace.focus(paneID) }
        if let threadID = chat.selectedThreadID {
            if let thread = chats.thread(id: threadID),
               let lineage = ChatLineagePresentation(thread: thread,
                   parent: thread.lineage.flatMap { chats.thread(id: $0.parentThreadID) }) {
                if let parentID = thread.lineage?.parentThreadID, chats.thread(id: parentID) != nil {
                    Button(lineage.text, systemImage: lineage.systemImage) {
                        requestWorkspaceChatParent(workspace: workspace, paneID: paneID, chat: chat,
                            library: chats, branchID: threadID, parentID: parentID)
                    }
                    .accessibilityIdentifier("chat.branchNotice.parent")
                } else {
                    Text(lineage.text)
                }
                Text(ChatBranchAccessibility.provenanceNotice)
                Divider()
            }
            if !chatFirst && chat.isRetryLastResponseAvailable {
                Button(ChatBranchAccessibility.retryLastResponse) {
                    requestWorkspaceChatRetry(workspace: workspace, paneID: paneID, chat: chat)
                }
                    .disabled(workspace.isInputFrozen || !chats.canMutate || !chat.canRetryLastResponse)
                Divider()
            }
            if !workspace.isSelectingChats {
                Button("Rename…") { workspace.requestChatRename(threadID: threadID) }
                    .disabled(workspace.isInputFrozen || !chats.canMutate)
            }
            Button("Delete…", role: .destructive) {
                workspace.requestChatDelete(threadID: threadID)
            }
            .disabled(workspace.isInputFrozen || !chats.canMutate || workspace.chatDeletionProgress != nil)
            Divider()
        }
        Button("Execution history…") { showingExecutionHistory = true }
            .accessibilityIdentifier("chat.executionHistory")
        Button("Previous coding tasks…") { previousCodingTasksPaneID = paneID }
        Divider()
        Button(chat.memoryToolsEnabled ? "Disable memory tools for this chat" : "Enable memory tools for this chat") {
            chat.setMemoryToolsEnabled(!chat.memoryToolsEnabled)
        }
        .disabled(chat.selectedThreadID == nil || chat.isRunning || !chat.composerMemoryVaultAccess.available(chats.ownerID))
        .accessibilityIdentifier("chat.memoryToolsToggle")
        let key = chat.selectedThreadID.map { NativeChatModelSelectionKey(ownerID: chats.ownerID, threadID: $0) }
        if chats.usesFolderStorage || !chatModels.provider(for: key).isSubscription {
            Button("Compact now") { chat.compactNow() }
                .disabled(chat.selectedThreadID == nil || chat.isRunning || workspace.isInputFrozen || !chats.canMutate)
                .accessibilityIdentifier("chat.compactNow")
        }
        if chat.memoryToolsEnabled {
            if let vaultID = memoryWorkspaceVaultID,
               vaultID == chat.composerMemoryVaultAccess.grant(chats.ownerID)?.id,
               !memoryWorkspaceKeys.isEmpty {
                Menu("Memory workspace") {
                    Picker("Memory workspace", selection: Binding(
                        get: { chat.memoryWorkspace(vaultID: vaultID) },
                        set: { chat.setMemoryWorkspace($0, vaultID: vaultID) })) {
                        Text("Vault default").tag(String?.none)
                        ForEach(memoryWorkspaceKeys, id: \.self) { key in
                            Text(key).tag(String?.some(key))
                        }
                    }
                }.disabled(chat.isRunning)
            }
            Menu("Memory write destination") {
                if let options = memoryDestinationOptions,
                   (try? options.requireCurrent(chat: chat, owner: chats.ownerID)) != nil {
                    Button("Vault default") { selectMemoryDestination(nil, chat: chat, options: options) }
                    Button("Shared") { selectMemoryDestination("shared", chat: chat, options: options) }
                    Button("Handoffs") { selectMemoryDestination("handoffs", chat: chat, options: options) }
                    let nested = options.folders.filter { $0 != "shared" && $0 != "handoffs" }
                    if !nested.isEmpty { Divider() }
                    ForEach(nested, id: \.self) { path in
                        Button(path) { selectMemoryDestination(path, chat: chat, options: options) }
                    }
                } else if let memoryDestinationError {
                    Text(memoryDestinationError)
                    Button("Retry loading folders") { Task { await refreshMemoryWorkspaces() } }
                } else { Text("Reading vault folders…") }
            }
            .disabled(chat.isRunning || workspace.isInputFrozen)
            .accessibilityIdentifier("chat.memoryDestination")
        }
    }

    @MainActor private func refreshMemoryWorkspaces() async {
        memoryWorkspaceKeys = []
        memoryWorkspaceVaultID = nil
        memoryDestinationOptions = nil
        memoryDestinationError = nil
        guard let chat, chat.memoryToolsEnabled, !chat.isRunning else { return }
        let access = chat.composerMemoryVaultAccess
        guard let grant = access.grant(chats.ownerID) else {
            memoryDestinationError = "Choose a Memory Vault to load its folders."
            return
        }
        do {
            let options = try await NativeChatMemoryDestinationOptions.capture(chat: chat, owner: chats.ownerID)
            let vault = try await access.vault(chats.ownerID, matching: grant)
            let keys = try await vault.workspaceKeys()
            try options.requireCurrent(chat: chat, owner: chats.ownerID)
            try Task.checkCancellation()
            memoryWorkspaceKeys = keys
            memoryWorkspaceVaultID = grant.id
            memoryDestinationOptions = options
            memoryDestinationError = nil
        } catch {
            if !Task.isCancelled { memoryDestinationError = "Vault folders are unavailable." }
        }
    }

    private func selectMemoryDestination(_ path: String?, chat: NativeChatPaneStore,
                                         options: NativeChatMemoryDestinationOptions) {
        guard !workspace.isInputFrozen else { return }
        Task {
            do {
                guard !workspace.isInputFrozen else { return }
                try await options.select(path, chat: chat, owner: chats.ownerID) {
                    !workspace.isInputFrozen && paneID.flatMap { workspace.chatStore(for: $0) } === chat
                }
                memoryDestinationError = nil
            } catch {
                memoryDestinationError = "Memory destinations changed. Choose a current folder again."
                await refreshMemoryWorkspaces()
            }
        }
    }
}

@MainActor
func requestWorkspaceChatParent(workspace: WorkspaceStore, paneID: UUID, chat: NativeChatPaneStore,
                                library: NativeChatLibraryService, branchID: UUID, parentID: UUID) {
    guard workspace.chatStore(for: paneID) === chat, chat.selectedThreadID == branchID,
          library.thread(id: branchID)?.lineage?.parentThreadID == parentID,
          library.thread(id: parentID) != nil else { return }
    workspace.focus(paneID)
    guard workspace.layout.focusedPaneID == paneID, workspace.chatStore(for: paneID) === chat else { return }
    workspace.selectChat(threadID: parentID)
}

struct WorkspaceChatModelPicker: View {
    @Environment(NativeChatLibraryService.self) private var chats
    @Environment(\.composerRowIsNarrow) private var composerRowIsNarrow
    let workspace: WorkspaceStore
    let paneID: UUID
    let chat: NativeChatPaneStore

    var body: some View {
        let request = workspace.chatModelChooserRequest?.paneID == paneID
            ? workspace.chatModelChooserRequest : nil
        return ChatModelPicker(disabled: workspace.isInputFrozen || chat.state == .closed,
            isResponding: chat.isRunning, hasProjectReadAccess: workspace.hasChatProjectReadAccess(paneID: paneID),
            chatKey: chat.selectedThreadID.map { .init(ownerID: chats.ownerID, threadID: $0) },
            settingsRouter: workspace.modelSettingsRouter, settingsWorkspace: workspace,
            chooserPaneID: paneID, chooserChat: chat,
            keyboardOpenRequest: request,
            keyboardOpenAdmitted: request.map {
                workspace.admitsChatModelChooserRequest($0, paneID: paneID, chat: chat)
            } ?? false,
            retireKeyboardOpenRequest: { workspace.retireChatModelChooserRequest($0) })
            // Otherwise the approval button is offered room for words that cannot fit in a narrow row anyway.
            .layoutPriority(composerRowIsNarrow ? 1 : 0)
    }
}

@MainActor
func requestWorkspaceChatRetry(workspace: WorkspaceStore, paneID: UUID, chat: NativeChatPaneStore) {
    guard !workspace.isInputFrozen, workspace.isPaneVisible(paneID),
          workspace.chatStore(for: paneID) === chat else { return }
    workspace.recordKeyboardFocus(paneID)
    guard workspace.layout.focusedPaneID == paneID else { return }
    chat.requestRetry()
}
