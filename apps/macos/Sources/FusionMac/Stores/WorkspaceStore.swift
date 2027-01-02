#if FUSION_OFFLINE_QA_PROFILE
import OSLog
#endif
import AppKit
import Combine
import Foundation
import FusionCore
import Observation
import SwiftUI

struct PreparedShellSnippet: Equatable, Identifiable, Sendable {
    let id: UUID
    let payload: String
    let projectPath: String
    let targetName: String?

    init(id: UUID, payload: String, projectPath: String, targetName: String? = nil) {
        self.id = id; self.payload = payload; self.projectPath = projectPath; self.targetName = targetName
    }
}

/// A fresh instance is owned by each WindowGroup root. No credentials or file
/// contents are passed to chats by the native foundation.
@MainActor
@Observable
final class WorkspaceStore {
    private struct ClaudeConnectionUnavailable: LocalizedError {
        var errorDescription: String? {
            "Reconnect Claude Code in Models to use this chat's saved connection."
        }
    }

    struct CodeEditorRevealRequest: Equatable {
        let paneID: UUID
        let id = UUID()
    }

    private let isLinkedPhoneWorkspace: Bool
    var linkedPhoneHost: NativeDeviceLinkHost?

    private(set) var layout = WorkspaceLayout() {
        didSet { if layout != oldValue {
            projectToolsFocusRevision = UUID()
            chatModelChooserRequest = nil
            if let owner = chatModelChooserPresentation {
                let stillPresented = owner.modelKey?.isVolatile == true
                    ? isPanelSideChatPresented : layout.focusedPaneID == owner.paneID && isPaneVisible(owner.paneID)
                if !stillPresented { retireChatModelChooserPresentation(owner.id) }
            }
            pendingFullAccessConfirmation = nil
            fullAccessFolderHandoff = nil
            revokeHiddenBrowserAccess()
            schedulePresentationUpdate()
        } }
    }
    @ObservationIgnored private var projectToolsFocusRevision = UUID()
    @ObservationIgnored private var projectToolsOwnerRevision = UUID()
    @ObservationIgnored private let presentationSession: WorkspacePresentationSession?
    @ObservationIgnored private var presentationUpdateTask: Task<Void, Never>?
    @ObservationIgnored private var initialChatSelections: [UUID: NativeChatInitialSelection] = [:]
    @ObservationIgnored private var presentationBindingReady = false
    private struct ComposerTarget: Equatable {
        let ownerID: LocalProfileID
        let threadID: UUID?
    }
    @ObservationIgnored private var composerTargets: [UUID: ComposerTarget] = [:]
    @ObservationIgnored private var composerDrafts: [WorkspaceComposerDraft] = []
    @ObservationIgnored private var composerAttachmentsByThread: [UUID: [NativeComposerAttachment]] = [:]
    @ObservationIgnored private var pendingAttachmentSnapshots: [UUID: Data] = [:]
    @ObservationIgnored private var creatingChatPanes: Set<UUID> = []
    var hasPendingChatCreation: Bool { !creatingChatPanes.isEmpty }
    @ObservationIgnored private var ownedNewEmptyChatIDs: Set<UUID> = []
    private var retainedEditorDrafts: [WorkspaceRetainedEditorDraft] = []
    private var openedEditorDrafts: Set<UUID> = []
    var hasKeptEditorDrafts: Bool { retainedEditorDrafts.contains { !openedEditorDrafts.contains($0.id) } }
    @ObservationIgnored private var restoredComposerThreads: [UUID: UUID] = [:]
    @ObservationIgnored private var unrecordedComposerPanes: Set<UUID> = []
    @ObservationIgnored private var presentationCloseTask: Task<Void, Never>?
    @ObservationIgnored private var presentationCloseApproval: LossSnapshot?
    var presentationNotice: String? { presentationSession?.notice }
    var savedDraftWindowOffer: WorkspaceSavedDraftWindowOffer? { presentationSession?.savedDraftWindowOffer }
    var savedDraftWindowID: UUID? { savedDraftWindowOffer?.sceneID }
    var isDiscardingSavedDraft: Bool { presentationSession?.isDiscardingSavedDraft == true }
    var canDiscardSavedDraftWindow: Bool {
        !isClosed && !isInputFrozen && !isDiscardingSavedDraft &&
            savedDraftWindowID != nil && presentationSession?.canRetireKeptCopies == true
    }
    func dismissSavedDraftWindow(_ displayedOffer: WorkspaceSavedDraftWindowOffer) {
        guard !isClosed, !isInputFrozen else { return }
        presentationSession?.dismissSavedDraftWindow(displayedOffer)
    }
    func makeSavedDraftDiscardConfirmation(_ displayedOffer: WorkspaceSavedDraftWindowOffer) -> WorkspaceSavedDraftDiscardConfirmation? {
        guard canDiscardSavedDraftWindow else { return nil }
        return presentationSession?.makeSavedDraftDiscardConfirmation(displayedOffer)
    }
    func discardSavedDraftWindow(_ confirmation: WorkspaceSavedDraftDiscardConfirmation) async {
        guard !isClosed, !isInputFrozen, let presentationSession else { return }
        if !(await presentationSession.discardSavedDraftWindow(confirmation)), presentationSession.notice == nil {
            errorMessage = "The saved drafts changed or their window is open. Open the saved window to review them."
        }
    }

    var canRetryPresentationSave: Bool { presentationSession?.canRetrySave == true }
    var presentationSavingDisabled: Bool { presentationSession?.isSavingDisabled == true }
    var canContinueWithoutSavingPresentation: Bool { presentationSession?.canContinueWithoutSaving == true }
    @ObservationIgnored let commandDeck = WorkspaceCommandDeck()
    struct DeckProjectRequest: Equatable {
        enum Action: Equatable { case newFolder, searchContents, searchSymbols }
        let id = UUID()
        let paneID: UUID
        let selection: ProjectSelectionContext
        let action: Action
    }

    private(set) var deckProjectRequest: DeckProjectRequest?
    struct EditorProblemsRevealRequest: Equatable {
        let id = UUID()
        let paneID: UUID
        let bufferID: UUID
    }
    private(set) var editorProblemsRevealRequest: EditorProblemsRevealRequest?
    private(set) var deckChatExport: ChatPortabilityView.Request?
    private(set) var isFocusFieldActive = false
    @ObservationIgnored var applyFocusFieldVisibility: ((Bool) -> Void)?

    var canUseDeckProjectActions: Bool {
        projects?.selection != nil && projects?.canChooseFolder == true && canOpenGitChangesFromNewTab
    }

    func requestDeckProjectAction(_ action: DeckProjectRequest.Action) {
        guard canUseDeckProjectActions, let selection = projects?.selection else { return }
        if !canChangeCodeCanvas(paneID: layout.focusedPaneID) {
            if let pane = layout.panes.first(where: { $0.kind == .code }) { focus(pane.id) }
            else { add(.code) }
        }
        let paneID = layout.focusedPaneID
        guard projects?.selection == selection, canChangeCodeCanvas(paneID: paneID) else { return }
        deckProjectRequest = .init(paneID: paneID, selection: selection, action: action)
    }

    func consumeDeckProjectRequest(_ request: DeckProjectRequest) {
        if deckProjectRequest == request { deckProjectRequest = nil }
    }

    var canShowFocusedProblems: Bool {
        let paneID = layout.focusedPaneID
        return canChangeCodeCanvas(paneID: paneID) &&
            projects?.editors.pane(paneID: paneID)?.selectedBuffer != nil
    }

    func showFocusedProblems() {
        guard canShowFocusedProblems,
              let bufferID = projects?.editors.pane(paneID: layout.focusedPaneID)?.selectedBufferID else { return }
        let paneID = layout.focusedPaneID
        requestCodeEditorReveal(paneID: paneID)
        guard canShowFocusedProblems,
              projects?.editors.pane(paneID: paneID)?.selectedBufferID == bufferID else { return }
        editorProblemsRevealRequest = .init(paneID: paneID, bufferID: bufferID)
    }

    var canExportFocusedChat: Bool {
        canUseChatLibrary && !hasPendingConfirmation && focusedChatThreadID != nil
    }

    func exportFocusedChat() {
        guard canExportFocusedChat, let threadID = focusedChatThreadID else { return }
        deckChatExport = .export(threadID)
    }

    func dismissDeckChatExport() { deckChatExport = nil }

    var focusFieldActionTitle: String { isFocusFieldActive ? "Leave Focus Field" : "Enter Focus Field" }

    func setFocusFieldActive(_ active: Bool) {
        guard isFocusFieldActive != active else { return }
        isFocusFieldActive = active
        applyFocusFieldVisibility?(active)
    }

    func toggleFocusField() {
        guard canInteractWithWorkPanel else { return }
        setFocusFieldActive(!isFocusFieldActive)
    }
    private(set) var isRunLedgerPresented = false
    var canShowRunLedger: Bool {
        canUseChatLibrary && !hasPendingConfirmation && !quickOpen.isPresented
    }

    func requestRunLedger() {
        guard canShowRunLedger else { return }
        isRunLedgerPresented = true
    }

    func dismissRunLedger() { isRunLedgerPresented = false }

    var canPresentCommandDeck: Bool {
        !quickOpen.isPresented && commandDeck.panel == nil && canInteractWithWorkPanel
    }

    func presentCommandDeck(actions: [WorkspaceDeckAction]) {
        guard canPresentCommandDeck, let window = NSApp.keyWindow,
              window === sourceSaveWindow || poppedPaneWindows.values.contains(where: { $0.window === window }) else { return }
        commandDeck.present(in: window, actions: actions)
    }

    private final class PoppedPaneWindow {
        weak var window: NSWindow?
        init(_ window: NSWindow) { self.window = window }
    }

    @ObservationIgnored private var poppedPaneWindows: [UUID: PoppedPaneWindow] = [:]

    func registerPoppedPaneWindow(_ window: NSWindow, paneID: UUID) {
        guard !isClosed, layout.poppedPanes[paneID] != nil else { return }
        poppedPaneWindows[paneID] = PoppedPaneWindow(window)
    }

    func unregisterPoppedPaneWindow(_ window: NSWindow, paneID: UUID) {
        guard poppedPaneWindows[paneID]?.window === window else { return }
        poppedPaneWindows.removeValue(forKey: paneID)
    }

    private var nativeInputIsClear: Bool {
        nativeCompositionIsClear() && poppedPaneWindows.values.allSatisfy { attachment in
            guard let window = attachment.window else { return true }
            return window.attachedSheet == nil &&
                (window.firstResponder as? any NSTextInputClient)?.hasMarkedText() != true
        }
    }
    private(set) var maximizedPaneID: UUID?
    private(set) var workbenchResizeRequest: (id: UUID, direction: Int)?
    private(set) var workPanelCompactMode = false {
        didSet { if workPanelCompactMode != oldValue {
            chatModelChooserRequest = nil
            projectToolsFocusRevision = UUID()
        } }
    }
    private(set) var codeEditorRevealRequest: CodeEditorRevealRequest?
    private(set) var gitChangesRevealRequest: CodeEditorRevealRequest?
    struct AgentGitCommitOffer: Equatable {
        let reviewID: UUID
        let selection: ProjectSelectionContext
        let paneID: UUID
        let sessionID: UUID?
        let message: String
    }
    private(set) var agentGitCommitOffer: AgentGitCommitOffer?
    private(set) var newWorkTabRequest: UUID?
    private(set) var isNewTabPagePresented = false
    private(set) var isPanelGalaxyPresented = false
    private(set) var isPanelSideChatPresented = false
    private var sideChatHiddenWithWorkPanel = false
    private(set) var isSummaryPanelCollapsed = false
    private var gitChangesVisiblePaneIDs: Set<UUID> = []
    func requestNewWorkTab() {
        guard canInteractWithWorkPanel else { return }
        newWorkTabRequest = UUID()
    }

    func setGitChangesVisible(paneID: UUID, visible: Bool) {
        if visible, layout.panes.contains(where: { $0.id == paneID && $0.kind == .code }) {
            gitChangesVisiblePaneIDs.insert(paneID)
        } else {
            gitChangesVisiblePaneIDs.remove(paneID)
        }
    }

    func workPanelLabel(for pane: PaneInstance) -> String {
        if gitChangesVisiblePaneIDs.contains(pane.id) { return "Git Changes" }
        if pane.kind == .code, let buffer = projects?.editors.pane(paneID: pane.id)?.selectedBuffer {
            return buffer.displayName
        }
        return label(for: pane)
    }
    func setNewTabPagePresented(_ presented: Bool) {
        isNewTabPagePresented = presented
        revokeHiddenBrowserAccess()
    }
    func setPanelGalaxyPresented(_ presented: Bool) {
        isPanelGalaxyPresented = presented
        revokeHiddenBrowserAccess()
    }
    func setPanelSideChatPresented(_ presented: Bool) {
        if presented { sideChatHiddenWithWorkPanel = false }
        guard isPanelSideChatPresented != presented else { return }
        isPanelSideChatPresented = presented
        sideChatFocusRequestID = presented && sideChat != nil ? UUID() : nil
        revokeHiddenBrowserAccess()
    }
    func setSummaryPanelCollapsed(_ collapsed: Bool) { isSummaryPanelCollapsed = collapsed }
    let chatAccess: WorkspaceChatAccess
    let chatApprovalPreferences: NativeChatApprovalPreferences
    @ObservationIgnored private var agentFolderRequest: (id: UUID, key: NativeChatModelSelectionKey, paneID: UUID,
        selectionGeneration: UInt64, regrant: LostChatProjectAccess?)?
    /// Window review UI keeps the exact pending owner even if focus changes.
    var agentAccess: NativeAgentWorkspaceAccessStore {
        chatAccess.reviewOwner ?? agentAccess(for: layout.focusedPaneID)
    }
    func agentAccess(for paneID: UUID) -> NativeAgentWorkspaceAccessStore {
        guard let chat = chatStoreStorage[paneID] else { return chatAccess.access(for: nil) }
        return agentAccess(for: chat)
    }

    private func agentAccess(for chat: NativeChatPaneStore) -> NativeAgentWorkspaceAccessStore {
        chatAccess.access(for: chatAccessKey(for: chat), fallback: concurrentChatProject(for: chat)?.reads)
    }

    func agentAccessError(for paneID: UUID) -> String? {
        chatAccess.choiceError(for: chatAccessKey(for: paneID))
    }
    private func chatAccessKey(for paneID: UUID) -> NativeChatModelSelectionKey? {
        chatStoreStorage[paneID].flatMap { chatAccessKey(for: $0) }
    }

    private func chatAccessKey(for chat: NativeChatPaneStore) -> NativeChatModelSelectionKey? {
        guard let library = chatLibrary, let threadID = chat.selectedThreadID,
              library.thread(id: threadID) != nil else { return nil }
        return .init(ownerID: library.ownerID, threadID: threadID)
    }

    var notificationOwnerID: LocalProfileID? { chatLibrary?.ownerID }

    func canOpenNotificationChat(ownerID: LocalProfileID, threadID: UUID) -> Bool {
        !isClosed && chatLibrary?.ownerID == ownerID &&
            chatLibrary?.state == .ready && chatLibrary?.thread(id: threadID) != nil
    }

    func isShowingNotificationChat(_ threadID: UUID) -> Bool {
        chatStoreStorage.contains { paneID, chat in
            chat.selectedThreadID == threadID && isPaneVisible(paneID)
        }
    }

    var notificationSelectedChatIDs: Set<UUID> {
        Set(chatStoreStorage.values.compactMap(\.selectedThreadID))
    }

    @ObservationIgnored weak var modelSettingsRouter: NativeSettingsWorkspaceRouter?

    func ownsModelLimitsKey(_ key: NativeChatModelSelectionKey) -> Bool {
        guard !isClosed, notificationOwnerID == key.ownerID else { return false }
        if key.isVolatile { return sideChat?.modelKey == key && sideChat?.pane.state != .closed }
        return chatStoreStorage.contains { paneID, chat in
            isPaneVisible(paneID) && chat.state != .closed && chat.selectedThreadID == key.threadID
        }
    }

    private(set) var pendingFullAccessConfirmation: FullAccessConfirmationRequest?
    private var fullAccessFolderHandoff: (request: FullAccessConfirmationRequest, project: ProjectSelectionContext)?
    private var sessionFullAccessFolders: [NativeChatModelSelectionKey: ProjectSelectionContext] = [:]

    struct FullAccessConfirmationRequest: Identifiable, Equatable {
        let id = UUID()
        let paneID: UUID
        let threadID: UUID
        let selectionGeneration: UInt64
        let key: NativeChatModelSelectionKey
    }

    func chatApprovalMode(for paneID: UUID) -> NativeAgentApprovalMode {
        chatApprovalMode(for: chatAccessKey(for: paneID))
    }

    private func chatApprovalMode(for key: NativeChatModelSelectionKey?) -> NativeAgentApprovalMode {
        let saved = key.flatMap { chatApprovalPreferences.selection(for: $0) }
        if let saved { return saved }
        let projectDefault = chatAccess.projectReads.approvalSettings.mode
        return projectDefault == .fullAccess ? .approveForMe : projectDefault
    }

    func chooseChatApprovalMode(_ mode: NativeAgentApprovalMode, paneID: UUID, threadID: UUID?,
                                selectionGeneration: UInt64) {
        guard !isClosed, !isInputFrozen, isPaneVisible(paneID),
              let chat = chatStoreStorage[paneID], chat.selectedThreadID == threadID,
              let threadID,
              chat.selectionGeneration == selectionGeneration, let key = chatAccessKey(for: paneID) else { return }
        fullAccessFolderHandoff = nil
        if mode == .fullAccess, !chatApprovalPreferences.hasConfirmedFullAccess(for: key) {
            pendingFullAccessConfirmation = FullAccessConfirmationRequest(
                paneID: paneID, threadID: threadID, selectionGeneration: selectionGeneration, key: key
            )
            return
        }
        pendingFullAccessConfirmation = nil
        applyChatApprovalMode(mode, for: key)
        restoreRememberedProjectAccess(paneID: paneID, authorizesFullAccess: mode == .fullAccess)
    }

    func confirmFullAccess(_ request: FullAccessConfirmationRequest) {
        guard pendingFullAccessConfirmation?.id == request.id else { return }
        pendingFullAccessConfirmation = nil
        guard !isClosed, !isInputFrozen, isPaneVisible(request.paneID),
              let chat = chatStoreStorage[request.paneID], chat.selectedThreadID == request.threadID,
              chat.selectionGeneration == request.selectionGeneration,
              chatAccessKey(for: request.paneID) == request.key else { return }
        chatApprovalPreferences.confirmFullAccess(for: request.key)
        if let project = chatAgentProject(for: request.paneID)?.selection {
            fullAccessFolderHandoff = (request, project)
        }
    }

    func branchFullAccessNeedsConfirmation(paneID: UUID) -> Bool {
        guard let key = chatAccessKey(for: paneID) else { return false }
        return chatApprovalPreferences.branchedFromFullAccess(for: key) &&
            !chatApprovalPreferences.hasConfirmedFullAccess(for: key) &&
            chatApprovalMode(for: paneID) == .approveForMe
    }

    /// Activate the scoped grant after the Full access warning closes.
    func fullAccessWarningDidDismiss(paneID: UUID) {
        guard let handoff = fullAccessFolderHandoff, handoff.request.paneID == paneID else { return }
        fullAccessFolderHandoff = nil
        let request = handoff.request
        guard chatAgentProject(for: paneID)?.selection == handoff.project, chatAccessKey(for: paneID) == request.key,
              chatApprovalMode(for: paneID) == .fullAccess else { return }
        restoreRememberedProjectAccess(paneID: request.paneID, authorizesFullAccess: true)
    }

    func cancelFullAccessConfirmation() {
        pendingFullAccessConfirmation = nil
    }

    private func applyChatApprovalMode(_ mode: NativeAgentApprovalMode, for key: NativeChatModelSelectionKey) {
        if mode != .fullAccess { sessionFullAccessFolders.removeValue(forKey: key) }
        chatApprovalPreferences.select(mode, for: key)
        if chatAccess.access(for: key) !== chatAccess.projectReads {
            chatAccess.access(for: key).selectChatApprovalMode(mode)
        }
    }

    private func restoreRememberedProjectAccess(paneID: UUID, authorizesFullAccess: Bool = false) {
        guard !isClosed, !isInputFrozen, let owner = chatAgentProject(for: paneID),
              let selection = owner.selection, let url = owner.workingFolderURL(for: selection),
              let chat = chatStoreStorage[paneID], !chat.isRunning, !chat.isPublishingBranchSelection,
              let key = chatAccessKey(for: paneID),
              key.ownerID == selection.profileID, let reference = associatedProject(for: paneID),
              NativeChatProjectReference.forFolder(url, displayName: selection.displayName)?.key == reference.key,
              !chatApprovalPreferences.isProjectDisconnected(for: key),
              let access = chatAccess.restorationSession(for: key) else { return }
        let mode = chatApprovalMode(for: key)
        let generation = chat.selectionGeneration
        let current: @MainActor () -> Bool = { [weak self, weak owner, weak chat] in
            guard let self, let owner, let chat else { return false }
            return !self.isClosed && !self.isInputFrozen && self.chatAgentProject(for: paneID) === owner &&
                owner.phase == .idle && owner.selection == selection && self.chatStoreStorage[paneID] === chat &&
                self.chatAccessKey(for: paneID) == key && chat.selectionGeneration == generation &&
                self.associatedProject(for: paneID) == reference && self.chatApprovalMode(for: key) == mode &&
                owner.workingFolderURL(for: selection) == url
        }
        let confirmedHere = sessionFullAccessFolders[key] == selection
        if mode != .fullAccess || authorizesFullAccess || confirmedHere {
            // Opening a project grants work inside the selected root. Full access
            // still requires the conversation's own acknowledgement and binding.
            if mode == .fullAccess && authorizesFullAccess {
                guard chatApprovalPreferences.hasConfirmedFullAccess(for: key) else { return }
                access.disconnect()
            }
            access.adoptSelectedFolder(url: url, selection: selection,
                chatMode: chatApprovalPreferences.selection(for: key), capabilities: .readWriteCommands,
                commitGrant: { [weak self, weak owner] in
                    guard let self, let owner, current() else { return false }
                    guard mode == .fullAccess && authorizesFullAccess else { return true }
                    guard await self.rememberGrantedProject(for: key, paneID: paneID,
                        selection: selection, owner: owner, mode: mode, capabilities: .readWriteCommands,
                        isCurrent: current), current() else { return false }
                    self.sessionFullAccessFolders[key] = selection
                    return true
                }, isCurrent: current)
            return
        }
        let offerReviewedAccess: @MainActor () -> Void = {
            guard current() else { return }
            access.adoptSelectedFolder(url: url, selection: selection, chatMode: .askForApproval,
                                       capabilities: .readWriteCommands, isCurrent: current)
        }
        guard chatApprovalPreferences.hasGrantedFullAccess(for: key, project: reference) else {
            offerReviewedAccess()
            return
        }
        // Reselecting a chat may encounter its scoped fallback on a newly
        // authorized folder. Only an explicit mode choice can elevate it.
        guard !access.isEnabled(for: selection) else { return }
        access.restoreProjectAccess(selection: selection, mode: mode, capabilities: .readWriteCommands,
            resolve: { [weak self, weak owner] in
                guard let self, let owner, let project = await owner.rememberedAgentProject(for: selection),
                      current(), project.projectKey == reference.key,
                      self.chatApprovalPreferences.restoreFullAccessProject(project, for: key) else { return nil }
                return project
            }, authorizationIsCurrent: { [weak self] project in
                self?.chatApprovalPreferences.restoreFullAccessProject(project, for: key) == true
            }, isCurrent: current, onUnavailable: offerReviewedAccess)
    }

    private func rememberGrantedProject(for key: NativeChatModelSelectionKey, paneID: UUID,
                                        selection: ProjectSelectionContext, owner: ProjectWindowStore,
                                        mode: NativeAgentApprovalMode, capabilities: NativeChatProjectGrantCapabilities,
                                        isCurrent: @MainActor () -> Bool) async -> Bool {
        guard selection.persistence.isRemembered, let reference = associatedProject(for: paneID) else { return isCurrent() }
        guard key.ownerID == selection.profileID, chatAgentProject(for: paneID) === owner,
              let project = await owner.rememberedAgentProject(for: selection), isCurrent(),
              associatedProject(for: paneID) == reference, project.projectKey == reference.key else { return false }
        return chatApprovalPreferences.rememberProjectGrant(project, for: key, mode: mode, capabilities: capabilities)
    }

    var hasScheduledAgentReview: Bool { chatAccess.reviewOwner != nil || browserTransferReviews.pending != nil }

    func configureAgentLeases(projectServices: NativeProjectServices) {
        let acquireMutationLease: @MainActor (ProjectSelectionContext, NativeAgentMutationReview) throws -> NativeAgentEditorMutationLease = { [weak projectServices] selection, review in
            guard let projectServices else { throw NativeAgentEditorMutationError.busy }
            return try projectServices.acquireAgentMutation(selection: selection, review: review)
        }
        let acquireCommandLease: @MainActor (ProjectSelectionContext) throws -> NativeAgentEditorMutationLease = { [weak projectServices] selection in
            guard let projectServices else { throw NativeAgentEditorMutationError.busy }
            return try projectServices.acquireAgentCommand(selection: selection)
        }
        let commandEditors = NativeAgentCommandEditorControls(
            blockers: { [weak projectServices] selection, scope in
                guard let projectServices else { throw NativeAgentEditorMutationError.busy }
                return try projectServices.agentCommandTabBlockers(selection: selection, scope: scope)
            },
            closeTabs: { [weak projectServices] selection, scope, tabs, isCurrent in
                guard let projectServices else { throw NativeAgentEditorMutationError.busy }
                try await projectServices.closeAgentCommandTabs(selection: selection, scope: scope,
                    expected: tabs, isCurrent: isCurrent)
            },
            acquire: { [weak projectServices] selection, scope in
                guard let projectServices else { throw NativeAgentEditorMutationError.busy }
                return try projectServices.acquireChatAgentCommand(selection: selection, scope: scope)
            })
        configureAgentLeases(mutation: acquireMutationLease, command: acquireCommandLease, commandEditors: commandEditors)
    }

    func configureAgentLeases(
        mutation: @escaping @MainActor (ProjectSelectionContext, NativeAgentMutationReview) throws -> NativeAgentEditorMutationLease,
        command: @escaping @MainActor (ProjectSelectionContext) throws -> NativeAgentEditorMutationLease,
        commandEditors: NativeAgentCommandEditorControls? = nil
    ) {
        chatAccess.configure = { [weak self] store in
            store.inputBlockWillBegin = { [weak self] in self?.clearBrowserInputFocusRequests() }
            store.acquireMutationLease = mutation
            store.acquireCommandLease = command
            store.commandEditorControls = commandEditors
            store.openGitCommitReview = { [weak self] reviewID, selection, message in
                guard let self, !self.isLinkedPhoneWorkspace else { return false }
                return self.offerAgentGitCommit(reviewID: reviewID, selection: selection, message: message)
            }
            store.outsideEditWindow = { [weak self] in self?.sourceSaveWindow }
            store.checkpointStore = self?.projectCheckpoints
            store.mutationDidSettle = { NativeGitSession.workingTreeChanged(root: $0) }
        }
        for store in chatAccess.all { chatAccess.configure(store) }
    }
#if FUSION_QA_PROFILE
    let projectCheckpoints = NativeProjectCheckpointStore(
        rootURL: NativeQAProfile.configuration.root.appendingPathComponent("project-checkpoints"))
#else
    let projectCheckpoints = NativeProjectCheckpointStore.shared
#endif
    let quickOpen = WorkspaceQuickOpenStore()
    let terminals: WorkspaceTerminalStore
    let git = WorkspaceGitStore()
    let browsers: WorkspaceBrowserStore
    let browserTransferReviews = NativeBrowserTransferReviewStore()
    var isRavenSelected = false
    private(set) var isPairedRavenSelected = false
    var destination: NavigationDestination = .chat {
        didSet { if destination != oldValue {
            chatModelChooserRequest = nil
            pendingFullAccessConfirmation = nil
            fullAccessFolderHandoff = nil
            projectToolsFocusRevision = UUID()
            revokeHiddenBrowserAccess()
        } }
    }
    private struct ConcurrentChatProject {
        let owner: ProjectWindowStore
        let reads: NativeAgentWorkspaceAccessStore
    }
    private var concurrentChatProjects: [String: ConcurrentChatProject] = [:]
    private var concurrentProjectRestorations: [String: Task<Void, Never>] = [:]

    private func concurrentChatProject(for chat: NativeChatPaneStore) -> ConcurrentChatProject? {
        guard let key = chat.threadProject?.key, key != selectedChatProject?.key else { return nil }
        return concurrentChatProjects[key]
    }

    func chatAgentProject(for paneID: UUID) -> ProjectWindowStore? {
        guard let chat = chatStoreStorage[paneID] else { return nil }
        return chatAgentProject(for: chat)
    }

    private func chatAgentProject(for chat: NativeChatPaneStore) -> ProjectWindowStore? {
        chatAgentProject(for: chat.threadProject)
    }

    private func chatAgentProject(for project: NativeChatProjectReference?) -> ProjectWindowStore? {
        if let project, project.key != selectedChatProject?.key {
            return concurrentChatProjects[project.key]?.owner
        }
        return projects
    }

    var focusedConcurrentChatProject: ProjectWindowStore? {
        chatStoreStorage[layout.focusedPaneID].flatMap { concurrentChatProject(for: $0)?.owner }
    }

    var projects: ProjectWindowStore? {
        willSet { if newValue !== projects { clearBrowserInputFocusRequests() } }
        didSet {
            if oldValue !== projects {
                closeSideChat()
                projectToolsOwnerRevision = UUID()
                for chat in chatStoreStorage.values { chat.clearProjectChatContext() }
                let retired = takeConcurrentChatProjects()
                if !retired.isEmpty {
                    Task { for owner in retired { _ = await owner.close() } }
                }
            }
            quickOpen.reset()
            chatSelectionIntentID = nil
            chatSelectionTask?.cancel()
            chatSelectionTask = nil
            if oldValue !== projects, let retired = oldValue?.languageServices {
                retireLanguageService(retired)
            }
            if isClosed || isInputFrozen { projects?.languageServices?.close() }
            git.retire(paneIDs: Set(git.sessions.keys))
            oldValue?.quickOpenInvalidated = { _ in }
            oldValue?.agentAccessInvalidated = {}
            oldValue?.inputBlockWillBegin = {}
            oldValue?.agentReadAccessRequested = { _, _, _ in }
            oldValue?.projectOpened = { _, _ in }
            oldValue?.ownerProjectOpened = { _ in }
            ownerOpenProjectTarget = nil
            oldValue?.projectSelectionInvalidated = {}
            oldValue?.projectSelectionRolledBack = { _ in }
            oldValue?.keepAndCloseAgentCommandTabs = nil
            chatAccess.disconnectAll()
            terminalQuitRegistration = nil
            clearSelectedChatProject()
            settledChatProject = nil
            projects?.keepAndCloseAgentCommandTabs = { [weak self, weak owner = projects] tabs, isCurrent in
                guard let self, let owner, self.projects === owner else {
                    throw NativeAgentEditorMutationError.commandTabsChanged
                }
                try await self.keepAndCloseAgentCommandTabs(tabs, from: owner, isCurrent: isCurrent)
            }
            projects?.quickOpenInvalidated = { [weak self, weak selectedOwner = projects] paneIDs in
                guard let self, let selectedOwner, self.projects === selectedOwner else { return }
                if paneIDs == nil || self.quickOpen.targetPaneID.map({ paneIDs!.contains($0) }) == true {
                    self.quickOpen.reset()
                }
            }
            projects?.inputBlockWillBegin = { [weak self, weak selectedOwner = projects] in
                guard let self, let selectedOwner, self.projects === selectedOwner else { return }
                self.clearBrowserInputFocusRequests()
            }
            projects?.agentAccessInvalidated = { [weak self, weak selectedOwner = projects] in
                guard let self, let selectedOwner, self.projects === selectedOwner else { return }
                self.chatAccess.disconnect(windowID: selectedOwner.windowID)
                self.quickOpen.reset()
            }
            projects?.projectSelectionInvalidated = { [weak self] in
                guard let self else { return }
                self.closeSideChat()
                self.clearSelectedChatProject()
                self.quickOpen.reset()
                for chat in self.chatStoreStorage.values { chat.clearProjectChatContext() }
            }
            projects?.projectSelectionRolledBack = { [weak self, weak selectedOwner = projects] selection in
                self?.quickOpen.reset()
                guard let self, let selectedOwner, self.projects === selectedOwner,
                      selectedOwner.phase == .idle, selectedOwner.selection == selection,
                      !self.isClosed, !self.isInputFrozen else { return }
                self.selectedChatProject = selection != nil && self.settledChatProject?.selection == selection
                    ? self.settledChatProject?.reference : nil
                // Only a separately confirmed, exact bookmark may be reopened.
                // A stale or revoked bookmark still fails closed during validation.
                for paneID in self.chatStoreStorage.keys { self.restoreRememberedProjectAccess(paneID: paneID) }
            }
            projects?.projectOpened = { [weak self, weak selectedOwner = projects] url, selection in
                self?.quickOpen.reset()
                guard let self, let selectedOwner, self.projects === selectedOwner,
                      selectedOwner.phase == .idle, selectedOwner.selection == selection,
                      !self.isClosed, !self.isInputFrozen else { return }
                self.setSelectedChatProject(url: url, selection: selection)
            }
            projects?.ownerProjectOpened = { [weak self, weak selectedOwner = projects] selection in
                guard let self, let selectedOwner, self.projects === selectedOwner,
                      selectedOwner.selection == selection, !self.isClosed, !self.isInputFrozen,
                      let target = self.ownerOpenProjectTarget, target.request == selection.requestID else { return }
                self.ownerOpenProjectTarget = nil
                self.isRavenSelected = false
                if let code = target.codePaneID,
                   self.layout.panes.contains(where: { $0.id == code && $0.kind == .code }) {
                    self.focus(code)
                } else {
                    self.select(.code)
                }
            }
            projects?.agentReadAccessRequested = { [weak self, weak selectedOwner = projects] url, selection, current in
                guard let self, let selectedOwner, self.projects === selectedOwner else { return }
                self.adoptAgentProject(url, selection: selection, owner: selectedOwner, current: current)
            }
            oldValue?.editors.documentAdmission = { false }
            projects?.editors.documentAdmission = { [weak self, weak selectedOwner = projects] in
                guard let self, let selectedOwner else { return false }
                return self.projects === selectedOwner && !self.isClosed
            }
            ensureEditorPanes()
            if let sourceSaveWindow { projects?.sourceSaves?.picker.attach(window: sourceSaveWindow) }
            restoreSelectedChatProjectIfNeeded()
        }
    }
    private func isCurrentChatProjectOwner(_ owner: ProjectWindowStore) -> Bool {
        projects === owner || concurrentChatProjects.values.contains { $0.owner === owner }
    }

    private func beginConcurrentChatProject(_ reference: NativeChatProjectReference) {
        guard concurrentChatProjects[reference.key] == nil,
              let owner = projects?.makeChatProjectWindow() else { return }
        let reads = NativeAgentWorkspaceAccessStore(approvalSettings: chatAccess.projectReads.approvalSettings)
        chatAccess.configure(reads)
        concurrentChatProjects[reference.key] = .init(owner: owner, reads: reads)
        owner.agentAccessInvalidated = { [weak self, weak owner, weak reads] in
            guard let self, let owner, self.isCurrentChatProjectOwner(owner) else { return }
            reads?.disconnect()
            self.chatAccess.disconnect(windowID: owner.windowID)
        }
        owner.agentReadAccessRequested = { [weak self, weak owner] url, selection, current in
            guard let self, let owner, self.isCurrentChatProjectOwner(owner) else { return }
            self.adoptAgentProject(url, selection: selection, owner: owner, current: current)
        }
        owner.projectSelectionRolledBack = { [weak self, weak owner] _ in
            guard let self, let owner, self.isCurrentChatProjectOwner(owner) else { return }
            for paneID in self.chatStoreStorage.keys where self.chatAgentProject(for: paneID) === owner {
                self.restoreRememberedProjectAccess(paneID: paneID)
            }
        }
        let task = Task { [weak self, weak owner] in
            guard let self, let owner, self.concurrentChatProjects[reference.key]?.owner === owner else { return }
            while owner.agentMutationHold, !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { break }
            }
            if !Task.isCancelled, self.isCurrentChatProjectOwner(owner), !self.isInputFrozen {
                _ = await owner.restoreProject(reference)
            }
            if self.concurrentChatProjects[reference.key]?.owner === owner {
                self.concurrentProjectRestorations.removeValue(forKey: reference.key)
            }
        }
        concurrentProjectRestorations[reference.key] = task
    }

    private func takeConcurrentChatProjects() -> [ProjectWindowStore] {
        concurrentProjectRestorations.values.forEach { $0.cancel() }
        concurrentProjectRestorations.removeAll()
        let retired = Array(concurrentChatProjects.values)
        for project in retired {
            project.reads.disconnect()
            project.owner.prepareForWindowClose()
        }
        concurrentChatProjects.removeAll()
        return retired.map(\.owner)
    }

    private func adoptAgentProject(_ url: URL, selection: ProjectSelectionContext, owner selectedOwner: ProjectWindowStore,
                                   current: @escaping @MainActor () -> Bool) {
        var explicitlyOpenedPane: UUID?
        let pending = agentFolderRequest.flatMap { $0.id == selection.requestID ? $0 : nil }
        if pending != nil { agentFolderRequest = nil }
        if let pending, chatAccessKey(for: pending.paneID) == pending.key,
           chatStoreStorage[pending.paneID]?.selectionGeneration == pending.selectionGeneration,
           chatAgentProject(for: pending.paneID) === selectedOwner,
           pending.regrant.map({ loss in
               loss.mode == self.chatApprovalMode(for: pending.paneID) &&
               loss.project == self.associatedProject(for: pending.paneID) &&
               loss.project.key == NativeChatProjectReference.forFolder(url, displayName: selection.displayName)?.key
           }) ?? true {
            let mode = self.chatApprovalMode(for: pending.paneID)
            let access = self.chatAccess.reconnect(pending.key)
            self.chatApprovalPreferences.setProjectDisconnected(false, for: pending.key)
            self.chatApprovalPreferences.select(mode, for: pending.key)
            let agentCurrent: @MainActor () -> Bool = { [weak self, weak selectedOwner] in
                guard let self, let selectedOwner else { return false }
                return !self.isClosed && !self.isInputFrozen && self.chatAgentProject(for: pending.paneID) === selectedOwner && current() &&
                    self.chatAccessKey(for: pending.paneID) == pending.key &&
                    self.chatStoreStorage[pending.paneID]?.selectionGeneration == pending.selectionGeneration &&
                    self.chatApprovalMode(for: pending.paneID) == mode
            }
            let capabilities = NativeChatProjectGrantCapabilities.readWriteCommands
            access.adoptSelectedFolder(url: url, selection: selection, chatMode: mode, capabilities: capabilities,
                commitGrant: { [weak self, weak selectedOwner] in
                    guard let self, let selectedOwner else { return false }
                    guard mode == .fullAccess else { return agentCurrent() }
                    guard self.chatApprovalPreferences.hasConfirmedFullAccess(for: pending.key),
                          await self.rememberGrantedProject(
                        for: pending.key, paneID: pending.paneID, selection: selection, owner: selectedOwner,
                        mode: mode, capabilities: capabilities, isCurrent: agentCurrent), agentCurrent() else { return false }
                    self.sessionFullAccessFolders[pending.key] = selection
                    return true
                }, isCurrent: agentCurrent)
            explicitlyOpenedPane = pending.paneID
        }
        for paneID in chatStoreStorage.keys where paneID != explicitlyOpenedPane && chatAgentProject(for: paneID) === selectedOwner {
            restoreRememberedProjectAccess(paneID: paneID)
        }
    }

    @ObservationIgnored private weak var sourceSaveWindow: NSWindow?
    @ObservationIgnored private var quickOpenTransientInput: QuickOpenTransientInputView?
    func attachSourceSaveWindow(_ window: NSWindow) {
        guard !isClosed else { return }
        if let existing = sourceSaveWindow, existing !== window {
            projectToolsOwnerRevision = UUID()
            quickOpenTransientInput?.removeFromSuperview()
            quickOpenTransientInput?.unbind()
            quickOpenTransientInput = nil
        }
        sourceSaveWindow = window
        projects?.sourceSaves?.picker.attach(window: window)
        ensureTransientInputAttached(to: window)
    }

    private func ensureTransientInputAttached(to window: NSWindow) {
        guard !isClosed else { return }
        if quickOpenTransientInput == nil {
            quickOpenTransientInput = QuickOpenTransientInputView()
        }
        if let input = quickOpenTransientInput, input.window !== window {
            input.removeFromSuperview()
            window.contentView?.addSubview(input)
        }
    }
    private var draftStorage: [UUID: String] = [:]
    private(set) var pendingLocalWorkerDraftLaunch: LocalWorkerDraftLaunch?
    @ObservationIgnored private let makeChatRuntime: @MainActor @Sendable () -> any NativeChatRuntime
    @ObservationIgnored private let chatProvider: NativeLocalModelProvider
    private var chatConfigurationRevision = UUID()
    @ObservationIgnored private var chatConfiguration: (@MainActor () throws -> NativeModelConfiguration)?
    @ObservationIgnored private var chatConfigurationForThread: (@MainActor (UUID?) throws -> NativeModelConfiguration)?
    @ObservationIgnored private var invalidateChatContextProof: @MainActor (NativeModelConfiguration) async throws -> Bool = { _ in false }
    @ObservationIgnored private var chatDiscoveryIsLoading: (@MainActor (UUID?) -> Bool)?
    private struct SubscriptionReadiness {
        let owner: ObjectIdentifier
        let generation: UUID
        let isPending: Bool
        let isReady: Bool
    }
    @ObservationIgnored private var chatSubscriptionReadiness: (@MainActor (UUID?) -> SubscriptionReadiness?)?
    @ObservationIgnored private weak var chatModelChoices: NativeChatModelSelectionStore?
    @ObservationIgnored private weak var boundLocalModelConnections: NativeModelConnectionStore?

    /// Connects a chat pane to the quiet server-limit read of the named connection in use.
    func attachQuietNamedServerLimitRefresh(to chat: NativeChatPaneStore) {
        chat.saveOllamaReadback = { [weak self] readback, request in
            self?.boundLocalModelConnections?.rememberOllamaReadback(readback, request: request)
        }
        chat.quietNamedServerLimitRefresh = { [weak self] connectionID, modelID in
            guard let store = self?.boundLocalModelConnections else { return nil }
            return await store.refreshNamedServerLimitQuietly(connectionID: connectionID, modelID: modelID)
        }
    }

    private func attachQuietNamedServerLimitRefreshToOpenChats() {
        for chat in chatStoreStorage.values { attachQuietNamedServerLimitRefresh(to: chat) }
        if let side = sideChat?.pane { attachQuietNamedServerLimitRefresh(to: side) }
    }
    private struct ProjectToolMetadata: Equatable {
        let bindingRevision: UUID
        let revision: UUID
        let provider: NativeLocalProviderKind
        let localRouteID: UUID?
        let routeAvailable: Bool
        let codexConnection: NativeCodexConnectionReference?
        let subscriptionAdmissionID: String?
        let presentation: NativeChatProjectToolPresentation
    }
    private let composerMemoryVaultAccess: NativeMemoryVaultAccess?
    @ObservationIgnored private var subscriptionSupportsImages: (@MainActor (NativeChatModelSelectionKey?, NativeLocalProviderKind) -> Bool)?
    @ObservationIgnored private var chatProjectToolMetadata: (@MainActor (NativeChatModelSelectionKey?) -> ProjectToolMetadata?)?
    private var chatStoreStorage: [UUID: NativeChatPaneStore] = [:]
    private final class QueuedChatSend {
        let id = UUID()
        let invalidation = NativeWorkspaceRunCancellationIntent()
        weak var chat: NativeChatPaneStore?
        let precedingExecutionID: String?
        var task: Task<Void, Never>?
        init(chat: NativeChatPaneStore, precedingExecutionID: String? = nil) {
            self.chat = chat
            self.precedingExecutionID = precedingExecutionID
        }
    }
    private var queuedChatSends: [ObjectIdentifier: QueuedChatSend] = [:]

    @ObservationIgnored private(set) var chatLibrary: NativeChatLibraryService?
    struct SideChat {
        let parentPaneID: UUID
        let parentThreadID: UUID?
        let selectionGeneration: UInt64
        let revision: UInt64?
        let boundary: UUID?
        let modelKey: NativeChatModelSelectionKey
        let pane: NativeChatPaneStore
    }

    private(set) var isStoppingAgentRuns = false
    var hasActiveAgentRuns: Bool {
        !queuedChatSends.isEmpty || !chatDraftStarts.isEmpty || sideChatOpenID != nil || sideChat?.pane.isRunning == true ||
            chatStoreStorage.values.contains(where: \.isRunning) || chatLibrary?.hasActiveAgentRuns == true
    }
    @ObservationIgnored private var stoppedPendingSends: [Task<Void, Never>] = []
    @ObservationIgnored private var stoppedSideChatOpening: Task<Void, Never>?

    func beginAgentRunStop() {
        guard !isStoppingAgentRuns else { return }
        isStoppingAgentRuns = true
        stoppedPendingSends = Array(chatDraftStartTasks.values) + queuedChatSends.values.compactMap(\.task)
        for intent in queuedChatSends.values {
            intent.invalidation.cancel()
            intent.task?.cancel()
            intent.chat?.queuedSendMessage = "Queued Send canceled by Stop All. Your draft is kept."
        }
        queuedChatSends.removeAll()
        stoppedPendingSends.forEach { $0.cancel() }
        stoppedSideChatOpening = sideChatOpening
        sideChatOpening?.cancel()
        sideChat?.pane.cancel()
        chatStoreStorage.values.forEach { $0.cancel() }
        chatLibrary?.beginAgentRunStop()
    }

    func drainAgentRunStop() async -> Bool {
        for task in stoppedPendingSends { await task.value }
        await stoppedSideChatOpening?.value
        let sideStopped = await drainSideChatForClose()
        let chatsStopped = await chatLibrary?.drainAgentRunStop() ?? true
        return sideStopped && chatsStopped
    }

    func endAgentRunStop() {
        stoppedPendingSends = []
        stoppedSideChatOpening = nil
        chatLibrary?.endAgentRunStop()
        isStoppingAgentRuns = false
    }

    private struct SideChatOwnerScope {
        let library: ObjectIdentifier
        let projectOwnerRevision: UUID
        let projectSelection: ProjectSelectionContext?
    }
    private(set) var sideChat: SideChat?
    private var sideChatOwnerScope: SideChatOwnerScope?
    private var lastClosedSideChat: (side: SideChat, scope: SideChatOwnerScope)?
    private var failedSideChatKeepPaneID: UUID?
    private(set) var sideChatFocusRequestID: UUID?
    private var sideChatOpenID: UUID?
    private(set) var sideChatKeeping = false
    @ObservationIgnored private var sideChatOpening: Task<Void, Never>?
    @ObservationIgnored private var sideChatDrain: (id: UUID, task: Task<Void, Never>)?
    private var retiredSideChatRun: NativeStandaloneRuntimeRun?
    @ObservationIgnored private(set) weak var sideChatChatGPT: NativeChatGPTConnectionStore?
    @ObservationIgnored private var sideChatRouteNotice: (@MainActor (NativeChatModelSelectionKey, NativeLocalProviderKind) -> String?)?
    @ObservationIgnored var subscriptionSideChatRoute: (@MainActor (NativeChatModelSelectionKey) throws
        -> (NativeModelConfiguration, any NativeChatRuntime))?

    @ObservationIgnored private var sideChatConfigurationForThread: (@MainActor (NativeChatModelSelectionKey) throws -> NativeModelConfiguration)?
    @ObservationIgnored var chatFileLinkOpening: Task<Void, Never>?
    @ObservationIgnored private var chatMutationTasks: [UUID: Task<Void, Never>] = [:]
    /// A first-message send may need to create its durable chat before the
    /// runtime can begin. Keep that small operation owned by its pane so a
    /// second Return cannot create a duplicate empty chat.
    @ObservationIgnored private var chatDraftStartTasks: [UUID: Task<Void, Never>] = [:]
    private var chatDraftStarts: [UUID: (id: UUID, generation: UInt64)] = [:]
    @ObservationIgnored private var chatSelectionTask: Task<Void, Never>?
    @ObservationIgnored private var chatSelectionIntentID: UUID?
    var chatSearchQuery = "" {
        didSet {
            if chatSearchQuery != oldValue {
                archivedChatSearchMatches = []
                archivedChatSearchError = nil
            }
        }
    }
    var showsArchivedChats = false {
        didSet {
            if oldValue != showsArchivedChats { reconcileChatSelection() }
        }
    }
    private(set) var archivedChatSearchMatches: Set<UUID> = []
    private(set) var isSearchingArchivedChats = false
    private(set) var archivedChatSearchError: String?
    var archivedChatSearchIssue: String? {
        guard !chatSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return archivedChatSearchError
    }
    struct ArchivedChatSearchKey: Equatable {
        let library: ObjectIdentifier
        let generation: UInt64
        let source: UUID
        let canReadArchives: Bool
        let archivedChats: Bool
        let query: String
    }
    var archivedChatSearchKey: ArchivedChatSearchKey? {
        guard let chatLibrary, chatLibrary.isReady else { return nil }
        return ArchivedChatSearchKey(library: ObjectIdentifier(chatLibrary),
                                     generation: chatLibrary.generation,
                                     source: chatLibrary.archiveHistoryReadRevision,
                                     canReadArchives: chatLibrary.supportsReadOnlyArchivePaging,
                                     archivedChats: showsArchivedChats,
                                     query: chatSearchQuery)
    }
    private(set) var selectedChatProject: NativeChatProjectReference?
    var sshReviewedProject: NativeSSHReviewedProject?
    private(set) var terminalStartDirectory: URL?
    private var terminalQuitRegistration: (windowID: UUID, registrationID: UUID)?
    private var terminalActionTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var pendingShellSnippet: PendingShellSnippet?
    @ObservationIgnored private var pendingSSHShellSnippet: PendingSSHShellSnippet?
    @ObservationIgnored private var shellSnippetReviewGeneration = UUID()
    private struct PendingShellSnippet {
        enum Source {
            case chat(NativeChatPaneStore, threadID: UUID)
            case preview(NativePreviewScriptCatalog.Script)
        }
        let review: PreparedShellSnippet
        let sourcePaneID: UUID
        let source: Source
        let selection: ProjectSelectionContext
        let directory: URL
        let project: NativeChatProjectReference?
        let registrationID: UUID
    }
    private struct PendingSSHShellSnippet {
        let review: PreparedShellSnippet
        let sourcePaneID: UUID
        let chat: NativeChatPaneStore
        let threadID: UUID
        let project: NativeSSHReviewedProject
        let root: NativeSSHPTYRoot
        let registrationID: UUID
        let windowID: UUID
    }
    @ObservationIgnored private var sshCheckTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var sceneProjectSelection: WorkspaceProjectSelection?
    @ObservationIgnored private var projectedProjectLayout: WorkspaceLayout?
    @ObservationIgnored private var didAttemptSceneProjectRestore = false
    private var settledChatProject: (selection: ProjectSelectionContext, reference: NativeChatProjectReference)?

    func setSelectedChatProject(url: URL, selection: ProjectSelectionContext) {
        guard projects?.selection == selection else { return }
        sshReviewedProject = nil
        selectedChatProject = NativeChatProjectReference.forFolder(url, displayName: selection.displayName)
        terminalStartDirectory = url
        settledChatProject = selectedChatProject.map { (selection, $0) }
        if let project = selectedChatProject {
            chatLibrary?.sidebarOrder.update { $0.admit(project) }
            bringBackRemovedChats(projectKey: project.key)
        }
        guard let session = presentationSession, session.ownerID == selection.profileID else { return }
        if selection.persistence.isRemembered, let reference = selectedChatProject {
            let priorGrantID: ProjectGrantID?
            if case let .remembered(grantID, _) = sceneProjectSelection { priorGrantID = grantID }
            else { priorGrantID = nil }
            sceneProjectSelection = .remembered(grantID: selection.grantID, reference: reference)
            if priorGrantID != selection.grantID {
                projectedProjectLayout = nil
                if let saved = session.projectLayout(selection.grantID) {
                    if admitWorkPanelChange(), !quickOpen.isPresented {
                        do {
                            layout = try layout.restoringProjectArrangement(saved)
                            maximizedPaneID = nil
                            ensureEditorPanes()
                            ensureChatPanes()
                            ensureBrowserPanes()
                            focus(layout.focusedPaneID)
                        } catch {
                            errorMessage = "The saved layout could not fit while keeping the current panes open."
                        }
                    }
                    // A projected or deferred layout cannot replace the saved
                    // project arrangement until the user actually rearranges it.
                    projectedProjectLayout = layout.projectArrangement
                }
            }
        } else {
            sceneProjectSelection = .sessionOnly
            projectedProjectLayout = nil
        }
        didAttemptSceneProjectRestore = true
        schedulePresentationUpdate()
    }

    func clearSelectedChatProject() { selectedChatProject = nil; terminalStartDirectory = nil }

    /// Called only after this native window has joined the app's quit barrier.
    /// Project history and restored layout never supply launch authority.
    func setTerminalQuitRegistration(_ registrationID: UUID?, windowID: UUID) {
        guard projects?.windowID == windowID, !isClosed else { return }
        terminalQuitRegistration = registrationID.map { (windowID, $0) }
    }

    var admitsLanguageServiceAction: Bool {
        !isClosed && !isInputFrozen && !isCommittingLoss && !hasPendingConfirmation &&
        sourceSaveLossDrainTask == nil && nativeCloseIsProtected() &&
        terminalQuitRegistration != nil && terminalQuitRegistration?.windowID == projects?.windowID
    }

    var languageServiceQuitRegistrationID: UUID? { terminalQuitRegistration?.registrationID }

    private func admitsTerminalAction(paneID: UUID) -> Bool {
        !isClosed && !isInputFrozen && !isCommittingLoss && !hasPendingConfirmation &&
        sourceSaveLossDrainTask == nil && !terminals.isInputFrozen && compositionIsClear() &&
        nativeCloseIsProtected() && layout.panes.contains { $0.id == paneID && $0.kind == .terminal }
    }

    func prepareShellSnippet(_ snippet: ShellSnippet, sourcePaneID: UUID) -> PreparedShellSnippet? {
        shellSnippetReviewGeneration = UUID()
        pendingShellSnippet = nil
        pendingSSHShellSnippet = nil
        guard canAddPane, terminals.occupiedCount < WorkspaceTerminalRegistry.maximumOccupiedSessions,
              let projects, projects.phase == .idle, let selection = projects.selection,
              let directory = terminalStartDirectory, let registration = terminalQuitRegistration,
              registration.windowID == projects.windowID,
              layout.panes.contains(where: { $0.id == sourcePaneID && $0.kind == .chat }),
              isPaneVisible(sourcePaneID), chatProjectMatchesSelection(paneID: sourcePaneID),
              let chat = chatStoreStorage[sourcePaneID],
              chat.state != .closed, let threadID = chat.selectedThreadID else { return nil }
        let review = PreparedShellSnippet(id: UUID(), payload: snippet.payload, projectPath: directory.path)
        pendingShellSnippet = PendingShellSnippet(review: review, sourcePaneID: sourcePaneID,
            source: .chat(chat, threadID: threadID), selection: selection, directory: directory,
            project: selectedChatProject, registrationID: registration.registrationID)
        return review
    }

    var previewScriptSelection: ProjectSelectionContext? {
        guard projects?.phase == .idle, terminalStartDirectory != nil else { return nil }
        return projects?.selection
    }

    func discoverPreviewScripts(paneID: UUID) throws -> [NativePreviewScriptCatalog.Script] {
        guard let selection = previewScriptSelection, let directory = terminalStartDirectory,
              layout.panes.contains(where: { $0.id == paneID && $0.kind == .browser }), isPaneVisible(paneID) else { return [] }
        return try NativePreviewScriptCatalog.read(directory: directory, selection: selection)
    }

    func preparePreviewScript(_ script: NativePreviewScriptCatalog.Script, paneID: UUID) -> PreparedShellSnippet? {
        guard canAddPane, terminals.occupiedCount < WorkspaceTerminalRegistry.maximumOccupiedSessions,
              let selection = previewScriptSelection, let directory = terminalStartDirectory,
              let registration = terminalQuitRegistration, registration.windowID == projects?.windowID,
              (try? discoverPreviewScripts(paneID: paneID).contains(script)) == true,
              let snippet = ShellSnippet(code: script.command, language: "sh") else { return nil }
        shellSnippetReviewGeneration = UUID()
        pendingSSHShellSnippet = nil
        let review = PreparedShellSnippet(id: UUID(), payload: snippet.payload, projectPath: directory.path)
        pendingShellSnippet = PendingShellSnippet(review: review, sourcePaneID: paneID,
            source: .preview(script), selection: selection, directory: directory,
            project: selectedChatProject, registrationID: registration.registrationID)
        return review
    }

    private func shellSnippetSourceIsCurrent(_ pending: PendingShellSnippet) -> Bool {
        guard isPaneVisible(pending.sourcePaneID) else { return false }
        switch pending.source {
        case let .chat(chat, threadID):
            return chatStoreStorage[pending.sourcePaneID] === chat &&
                chatProjectMatchesSelection(paneID: pending.sourcePaneID) &&
                chat.state != .closed && chat.selectedThreadID == threadID
        case let .preview(script):
            return (try? discoverPreviewScripts(paneID: pending.sourcePaneID).contains(script)) == true
        }
    }

    /// A reviewed snippet owns a new local pane. Existing terminal input may
    /// belong to a foreground job, so it is never a destination here.
    func runPreparedShellSnippet(_ review: PreparedShellSnippet) async -> Bool {
        if let pending = pendingSSHShellSnippet, pending.review == review {
            pendingSSHShellSnippet = nil
            return await runPreparedSSHShellSnippet(pending)
        }
        guard let pending = pendingShellSnippet, pending.review == review else { return false }
        pendingShellSnippet = nil // One explicit confirmation admits at most one send.
        guard !Task.isCancelled, canAddPane,
              terminals.occupiedCount < WorkspaceTerminalRegistry.maximumOccupiedSessions,
              let projects, projects.phase == .idle, projects.selection == pending.selection,
              terminalStartDirectory == pending.directory, selectedChatProject == pending.project,
              terminalQuitRegistration?.registrationID == pending.registrationID,
              terminalQuitRegistration?.windowID == projects.windowID,
              shellSnippetSourceIsCurrent(pending) else { return false }
        let pane: PaneInstance
        do { pane = try layout.add(.terminal) }
        catch { errorMessage = error.localizedDescription; return false }
        // Startup scripts can change the reviewed working directory before input arrives.
        let setup = NativeTerminalShellSetup.isolated
        let project = WorkspaceTerminalRegistry.InitialProject(project: pending.project,
            grantID: pending.selection.grantID, directory: pending.directory,
            expectedRootIdentity: pending.selection.rootIdentity)
        defer { terminals.releaseSnippetInput(paneID: pane.id) }
        guard await terminals.start(paneID: pane.id, project: project, shellSetup: setup,
                                    reserveInputForSnippet: true),
              let binding = terminals.renderers[pane.id], !binding.isRemote else {
            errorMessage = terminals.issue ?? "Terminal could not start. The snippet was not sent."
            return false
        }
        NativeTerminalShellSettings.shared.record(setup, for: pane.id)
        for _ in 0..<250 {
            guard !Task.isCancelled, !isClosed, !isInputFrozen, !terminals.isInputFrozen,
                  projects.selection == pending.selection,
                  terminalStartDirectory == pending.directory,
                  terminalQuitRegistration?.registrationID == pending.registrationID,
                  terminals.renderers[pane.id] === binding,
                  layout.panes.contains(where: { $0.id == pane.id && $0.kind == .terminal }) else {
                errorMessage = "The project or terminal changed. The snippet was not sent."
                return false
            }
            let state = await binding.session.snapshot()
            if state.state == .running {
                guard !Task.isCancelled, !isClosed, !isInputFrozen, !terminals.isInputFrozen,
                      projects.selection == pending.selection,
                      terminalStartDirectory == pending.directory,
                      terminalQuitRegistration?.registrationID == pending.registrationID,
                      terminals.renderers[pane.id] === binding else {
                    errorMessage = "The project or terminal changed. The snippet was not sent."
                    return false
                }
                guard state.pendingInputBytes == 0, binding.pendingInputBytes == 0 else {
                    errorMessage = "Terminal input is busy. The snippet was not sent."
                    return false
                }
                do {
                    let currentRoot = try AgentWorkspaceRoot(url: pending.directory)
                    guard try ProjectDescriptorIdentity.read(currentRoot.descriptor.value).fileIdentity == pending.selection.rootIdentity else {
                        throw ProjectAccessError.staleSelection
                    }
                    try currentRoot.validateIdentity()
                    if case let .preview(script) = pending.source {
                        guard try NativePreviewScriptCatalog.read(directory: pending.directory, selection: pending.selection).contains(script) else {
                            throw ProjectAccessError.staleSelection
                        }
                    }
                } catch {
                    errorMessage = "The project folder changed. The snippet was not sent."
                    return false
                }
                do {
                    try await binding.session.write(Data(review.payload.utf8), identity: binding.identity)
                    focus(pane.id)
                    return true
                } catch {
                    errorMessage = "Terminal input could not be delivered. The snippet was not sent."
                    return false
                }
            }
            if state.state != .starting {
                errorMessage = "Terminal stopped before the snippet could be sent."
                return false
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        errorMessage = "Terminal did not become ready. The snippet was not sent."
        return false
    }

    func prepareSSHShellSnippet(_ snippet: ShellSnippet, sourcePaneID: UUID,
                                project: NativeSSHReviewedProject) async -> PreparedShellSnippet? {
        let generation = UUID()
        shellSnippetReviewGeneration = generation
        pendingShellSnippet = nil
        pendingSSHShellSnippet = nil
        guard !Task.isCancelled, canAddPane,
              terminals.occupiedCount < WorkspaceTerminalRegistry.maximumOccupiedSessions,
              let projects, let registration = terminalQuitRegistration,
              registration.windowID == projects.windowID,
              currentSSHReviewedProject == project,
              layout.panes.contains(where: { $0.id == sourcePaneID && $0.kind == .chat }),
              isPaneVisible(sourcePaneID),
              let chat = chatStoreStorage[sourcePaneID], chat.state != .closed,
              let threadID = chat.selectedThreadID else { return nil }
        let root: NativeSSHPTYRoot
        do {
            root = try await NativeSSHPTYRoot.inspect(host: project.host,
                agentSocket: project.client.agentSocket, pin: project.pin, path: project.root)
        } catch {
            errorMessage = "The remote project root could not be verified. No command was sent."
            return nil
        }
        guard !Task.isCancelled, generation == shellSnippetReviewGeneration,
              canAddPane, currentSSHReviewedProject == project,
              terminalQuitRegistration?.registrationID == registration.registrationID,
              terminalQuitRegistration?.windowID == projects.windowID,
              chatStoreStorage[sourcePaneID] === chat, chat.selectedThreadID == threadID,
              chat.state != .closed, isPaneVisible(sourcePaneID) else { return nil }
        let review = PreparedShellSnippet(id: UUID(), payload: snippet.payload, projectPath: project.root,
            targetName: "\(project.host.name) (\(project.host.user)@\(project.host.hostname))")
        pendingSSHShellSnippet = .init(review: review, sourcePaneID: sourcePaneID,
            chat: chat, threadID: threadID, project: project, root: root,
            registrationID: registration.registrationID, windowID: projects.windowID)
        return review
    }

    private func runPreparedSSHShellSnippet(_ pending: PendingSSHShellSnippet) async -> Bool {
        guard !Task.isCancelled, canAddPane,
              terminals.occupiedCount < WorkspaceTerminalRegistry.maximumOccupiedSessions,
              let projects, projects.windowID == pending.windowID,
              currentSSHReviewedProject == pending.project,
              terminalQuitRegistration?.registrationID == pending.registrationID,
              chatStoreStorage[pending.sourcePaneID] === pending.chat,
              pending.chat.state != .closed, pending.chat.selectedThreadID == pending.threadID,
              isPaneVisible(pending.sourcePaneID) else { return false }
        let pane: PaneInstance
        do { pane = try layout.add(.terminal) }
        catch { errorMessage = error.localizedDescription; return false }
        defer { terminals.releaseSnippetInput(paneID: pane.id) }
        do {
            var launch = try NativeSSHTransport.prepareLaunch(host: pending.project.host,
                agentSocket: pending.project.client.agentSocket)
            launch.persistent = try NativeSSHPTYPlan(host: pending.project.host,
                agentSocket: pending.project.client.agentSocket, pin: pending.project.pin,
                paneID: pane.id, reviewedRoot: pending.root)
            guard await terminals.startSSH(paneID: pane.id, launch: launch, reserveInputForSnippet: true),
                  let binding = terminals.renderers[pane.id], binding.isRemote else {
                errorMessage = terminals.issue ?? "SSH terminal could not start. The snippet was not sent."
                return false
            }
            for _ in 0..<250 {
                guard !Task.isCancelled, !isClosed, !isInputFrozen, !terminals.isInputFrozen,
                      currentSSHReviewedProject == pending.project,
                      terminalQuitRegistration?.registrationID == pending.registrationID,
                      terminals.renderers[pane.id] === binding,
                      layout.panes.contains(where: { $0.id == pane.id && $0.kind == .terminal }) else {
                    errorMessage = "The remote project or terminal changed. The snippet was not sent."
                    return false
                }
                let state = await binding.session.snapshot()
                if state.remoteStatus == .attached && state.state == .running {
                    guard state.pendingInputBytes == 0, binding.pendingInputBytes == 0 else {
                        errorMessage = "Terminal input is busy. The snippet was not sent."
                        return false
                    }
                    try await binding.session.write(Data(pending.review.payload.utf8), identity: binding.identity)
                    focus(pane.id)
                    return true
                }
                if state.remoteStatus == .disconnected || state.remoteStatus == .ended || state.state == .exited {
                    errorMessage = state.failure ?? "The remote terminal disconnected. The snippet was not sent."
                    return false
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
            errorMessage = "SSH terminal did not become ready. The snippet was not sent."
        } catch {
            errorMessage = "SSH terminal input could not be delivered. The snippet was not sent."
        }
        return false
    }

    func canStartTerminal(paneID: UUID) -> Bool {
        admitsTerminalAction(paneID: paneID) && terminalActionTasks[paneID] == nil &&
        terminalQuitRegistration?.windowID == projects?.windowID && terminalQuitRegistration != nil &&
        projects?.phase == .idle && projects?.selection != nil && terminalStartDirectory != nil &&
        terminals.canStart(paneID: paneID)
    }

    func startTerminal(paneID: UUID) {
        guard canStartTerminal(paneID: paneID), let directory = terminalStartDirectory,
              let projects, let selection = projects.selection,
              let registration = terminalQuitRegistration else { return }
        let initial = WorkspaceTerminalRegistry.InitialProject(project: selectedChatProject,
            grantID: selection.grantID, directory: directory)
        let settings = NativeTerminalShellSettings.shared
        let setup = settings.recordedMode(for: paneID) ?? settings.choice
        terminalActionTasks[paneID] = Task { [self, weak projects] in
            defer { terminalActionTasks.removeValue(forKey: paneID) }
            guard admitsTerminalAction(paneID: paneID), let projects, self.projects === projects,
                  projects.phase == .idle, projects.selection == selection,
                  terminalStartDirectory == directory,
                  terminalQuitRegistration?.registrationID == registration.registrationID else { return }
            if await terminals.start(paneID: paneID, project: initial, shellSetup: setup) {
                settings.record(setup, for: paneID)
            }
        }
    }

    /// A transient connection check owns its child until physical settlement,
    /// even if its sheet has been dismissed or a close has requested cancellation.
    func beginSSHCheck(paneID: UUID, operation: @escaping @MainActor () async -> Void) -> Task<Void, Never>? {
        guard admitsTerminalAction(paneID: paneID), sshCheckTasks[paneID] == nil else { return nil }
        let task = Task { [self] in
            defer { sshCheckTasks.removeValue(forKey: paneID) }
            await operation()
        }
        sshCheckTasks[paneID] = task
        return task
    }

    func canStartSSHTerminal(paneID: UUID) -> Bool {
        admitsTerminalAction(paneID: paneID) && terminalActionTasks[paneID] == nil &&
            terminalQuitRegistration != nil && terminalQuitRegistration?.windowID == projects?.windowID &&
            terminals.canStartSSH(paneID: paneID)
    }

    func startSSHTerminal(paneID: UUID, launch: NativeSSHLaunch) -> Bool {
        guard canStartSSHTerminal(paneID: paneID), let registration = terminalQuitRegistration else { return false }
        terminalActionTasks[paneID] = Task { [self] in
            defer { terminalActionTasks.removeValue(forKey: paneID) }
            guard !Task.isCancelled, admitsTerminalAction(paneID: paneID),
                  terminalQuitRegistration?.registrationID == registration.registrationID else { return }
            _ = await terminals.startSSH(paneID: paneID, launch: launch)
        }
        return true
    }

    func canStopTerminal(paneID: UUID) -> Bool {
        admitsTerminalAction(paneID: paneID) && terminalActionTasks[paneID] == nil &&
        terminals.hasSession(paneID: paneID) && terminals.renderers[paneID]?.state != .exited
    }
    func stopTerminal(paneID: UUID) {
        guard canStopTerminal(paneID: paneID) else { return }
        terminalActionTasks[paneID] = Task { [self] in
            defer { terminalActionTasks.removeValue(forKey: paneID) }
            guard admitsTerminalAction(paneID: paneID) else { return }
            await terminals.stop(paneID: paneID)
        }
    }
    func canInterruptTerminal(paneID: UUID) -> Bool {
        admitsTerminalAction(paneID: paneID) && terminalActionTasks[paneID] == nil &&
        terminals.renderers[paneID]?.state == .running
    }
    func interruptTerminal(paneID: UUID) {
        guard canInterruptTerminal(paneID: paneID) else { return }
        terminalActionTasks[paneID] = Task { [self] in
            defer { terminalActionTasks.removeValue(forKey: paneID) }
            guard admitsTerminalAction(paneID: paneID) else { return }
            await terminals.interrupt(paneID: paneID)
        }
    }
    func waitForTerminalAction(paneID: UUID) async { await terminalActionTasks[paneID]?.value }

    @ObservationIgnored private var linkedGitPrimaryPanel: NSOpenPanel?

    func chooseLinkedGitPrimary(paneID: UUID) {
        guard canReadGitChanges(paneID: paneID), let projects, let selection = projects.selection,
              let session = git.sessions[paneID], session.failure == .linkedWorktreeGitfile,
              let attachment = nativeWindowCloseAttachment, attachment.isCurrent(),
              let window = attachment.currentWindow(), window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "Allow Shared Git Metadata"
        panel.message = "Choose this worktree’s primary checkout to allow shared Git metadata access."
        panel.prompt = "Allow Git Access"
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.allowsMultipleSelection = false; panel.canCreateDirectories = false
        panel.resolvesAliases = false; panel.treatsFilePackagesAsDirectories = false
        linkedGitPrimaryPanel = panel
        panel.beginSheetModal(for: window) { [weak self, weak projects, weak panel] response in
            MainActor.assumeIsolated {
                guard let self, let panel, self.linkedGitPrimaryPanel === panel else { return }
                self.linkedGitPrimaryPanel = nil
                guard response == .OK, panel.urls.count == 1, let url = panel.urls.first,
                      let projects, self.projects === projects, projects.selection == selection,
                      self.nativeWindowCloseAttachment?.ownerLeaseID == attachment.ownerLeaseID, attachment.isCurrent(),
                      self.git.sessions[paneID] === session, self.canReadGitChanges(paneID: paneID),
                      projects.authorizeLinkedGitPrimary(url, selection: selection) else { return }
                self.readGitChanges(paneID: paneID)
            }
        }
    }

    private func admitsGitAction(paneID: UUID) -> Bool {
        linkedGitPrimaryPanel == nil && !isClosed && !isInputFrozen && !isCommittingLoss && !hasPendingConfirmation &&
        sourceSaveLossDrainTask == nil && !git.isInputFrozen && compositionIsClear() &&
        nativeCloseIsProtected() && terminalQuitRegistration?.windowID == projects?.windowID &&
        terminalQuitRegistration != nil && projects?.phase == .idle && projects?.selection != nil &&
        layout.panes.contains { $0.id == paneID && $0.kind == .code }
    }
    func canReadGitChanges(paneID: UUID) -> Bool { admitsGitAction(paneID: paneID) && git.canRead }
    func canUseGitRecovery(paneID: UUID) -> Bool {
        admitsGitAction(paneID: paneID) && projects?.canLocateGitRecovery == true && git.canRecover
    }
    @discardableResult
    func recoverGit(paneID: UUID, request: NativeGitRecoveryOperation.Request,
                    onFolderLocated: ((URL) -> Void)? = nil) -> Bool {
        guard canUseGitRecovery(paneID: paneID), let projects else { return false }
        let selection = projects.selection
        return git.recover(request: request, onFolderLocated: { [weak self] folder in
            guard let self, self.projects?.selection == selection,
                  self.canUseGitRecovery(paneID: paneID) else { return }
            onFolderLocated?(folder)
        }) { projects.makeGitRecoveryOperation(request: request) }
    }
    func canRefreshGitChanges(paneID: UUID) -> Bool {
        admitsGitAction(paneID: paneID) && git.canRefresh(paneID: paneID)
    }
    func readGitRepositoryDetails(paneID: UUID, request: NativeGitReadRequest) {
        guard admitsGitAction(paneID: paneID) else { return }
        git.sessions[paneID]?.readRepositoryDetails(request)
    }
    func canMutateGitRepository(paneID: UUID) -> Bool {
        guard admitsGitAction(paneID: paneID), let projects, let selection = projects.selection,
              projects.linkedGitPrimaryURL(for: selection) == nil else { return false }
        return git.sessions[paneID]?.canMutateRepository == true
    }
    func gitRepositoryHasClearEditors() -> Bool { projects?.gitDiscardHasClearEditor() == true }
    func mutateGitBranch(paneID: UUID, action: NativeGitBranchMutationRequest.Action, name: String,
                         targetOID: String? = nil) {
        guard canMutateGitRepository(paneID: paneID),
              action != .switchTo || gitRepositoryHasClearEditors() else { return }
        git.sessions[paneID]?.mutateBranch(action, name: name, targetOID: targetOID)
    }
    func openGitWorktreeFolder(paneID: UUID, picked: NativeGitWorktreeDestinationSelection) {
        guard admitsGitAction(paneID: paneID), let projects, let request = projects.chooseFolder() else { return }
        projects.pickerCompleted(.success([picked.url]), request: request)
    }
    func mutateGitWorktree(paneID: UUID, picked: NativeGitWorktreeDestinationSelection,
                           branch: String?, entry: NativeGitWorktreeSnapshot.Entry?) -> Bool {
        guard canMutateGitRepository(paneID: paneID), let projects, let session = git.sessions[paneID] else { return false }
        if let entry {
            guard entry.isRemovalCandidate, entry.folderURL == picked.url,
                  session.worktrees?.entries.contains(entry) == true else { return false }
        } else {
            guard let branch, NativeGitCommitOperation.validBranch(branch) else { return false }
        }
        guard let grant = try? projects.makeGitWorktreeDestination(picked) else { return false }
        let request = NativeGitWorktreeRequest(action: entry == nil ? .create : .remove, branch: branch,
            entry: entry, destinationGrantID: grant.id)
        return session.mutateWorktree(request, grant: grant)
    }
    func canMutateGitIndex(paneID: UUID, selection: NativeGitSession.MutationSelection?) -> Bool {
        guard admitsGitAction(paneID: paneID) else { return false }
        if selection?.rowID.group == .conflicts || selection?.discardPreview != nil {
            guard let path = selection?.rowID.path,
                  projects?.gitDiscardHasClearEditor(path: path) == true else { return false }
        }
        return git.canMutate(paneID: paneID, selection: selection)
    }
    @discardableResult
    func mutateGitIndex(paneID: UUID, selection: NativeGitSession.MutationSelection?) -> Bool {
        guard canMutateGitIndex(paneID: paneID, selection: selection) else { return false }
        return git.mutate(paneID: paneID, selection: selection)
    }
    func canStageAllGitChanges(paneID: UUID) -> Bool {
        admitsGitAction(paneID: paneID) && git.canStageAll(paneID: paneID)
    }

    @discardableResult
    func stageAllGitChanges(paneID: UUID) -> Bool {
        guard canStageAllGitChanges(paneID: paneID) else { return false }
        return git.stageAll(paneID: paneID)
    }

    func canCommitAllGitChanges(paneID: UUID, message: String) -> Bool {
        admitsGitAction(paneID: paneID) && git.canCommitAll(paneID: paneID, message: message)
    }
    @discardableResult
    func commitAllGitChanges(paneID: UUID, message: String) -> Bool {
        guard canCommitAllGitChanges(paneID: paneID, message: message) else { return false }
        return git.commitAll(paneID: paneID, message: message)
    }
    func canSelectGitPreview(paneID: UUID) -> Bool {
        admitsGitAction(paneID: paneID) && git.canSelectPreview(paneID: paneID)
    }
    func selectGitPreview(paneID: UUID, rowID: NativeGitChangesPresentation.Row.ID) {
        guard canSelectGitPreview(paneID: paneID) else { return }
        let presentationID = quickOpen.presentationID
        _ = git.selectPreview(paneID: paneID, rowID: rowID)
        quickOpen.dismissIfStale(workspace: self, presentationID: presentationID)
    }
    func canChangeCodeCanvas(paneID: UUID) -> Bool {
        !isClosed && !isInputFrozen && !isCommittingLoss && !hasConfirmationBlockingProjectRead &&
        sourceSaveLossDrainTask == nil && canChangeWorkPanelPresentation && compositionIsClear() && isPaneVisible(paneID) &&
        layout.panes.contains { $0.id == paneID && $0.kind == .code }
    }
    func requestCodeEditorReveal(paneID: UUID) {
        guard canRevealCodeEditor(paneID: paneID) else { return }
        codeEditorRevealRequest = CodeEditorRevealRequest(paneID: paneID)
    }
    var canOpenGitChangesFromNewTab: Bool {
        canInteractWithWorkPanel && (layout.panes.contains { $0.kind == .code } || canAddPane)
    }
    func openGitChangesFromNewTab() {
        guard canOpenGitChangesFromNewTab else { return }
        if let pane = layout.panes.first(where: { $0.kind == .code }) { focus(pane.id) }
        else { add(.code) }
        guard let pane = layout.panes.first(where: { $0.id == layout.focusedPaneID && $0.kind == .code }),
              canChangeCodeCanvas(paneID: pane.id) else { return }
        gitChangesRevealRequest = CodeEditorRevealRequest(paneID: pane.id)
    }
    @discardableResult
    func offerAgentGitCommit(reviewID: UUID, selection: ProjectSelectionContext, message: String) -> Bool {
        guard projects?.selection == selection, !message.isEmpty, canOpenGitChangesFromNewTab else { return false }
        openGitChangesFromNewTab()
        guard let pane = layout.panes.first(where: { $0.id == layout.focusedPaneID && $0.kind == .code }) else {
            return false
        }
        if canReadGitChanges(paneID: pane.id) { readGitChanges(paneID: pane.id) }
        let session = git.sessions[pane.id]
        guard session == nil || session?.selection == selection else { return false }
        agentGitCommitOffer = .init(reviewID: reviewID, selection: selection, paneID: pane.id,
            sessionID: session?.id, message: message)
        return true
    }
    func agentGitCommitOffer(for paneID: UUID) -> AgentGitCommitOffer? {
        guard let offer = agentGitCommitOffer, offer.paneID == paneID,
              projects?.selection == offer.selection else { return nil }
        if let session = git.sessions[paneID] {
            guard session.selection == offer.selection,
                  offer.sessionID == nil || offer.sessionID == session.id else { return nil }
        } else if offer.sessionID != nil { return nil }
        return offer
    }
    @discardableResult
    func takeAgentGitCommitOffer(_ offer: AgentGitCommitOffer) -> String? {
        guard agentGitCommitOffer(for: offer.paneID) == offer,
              git.sessions[offer.paneID]?.isCurrent == true else { return nil }
        agentGitCommitOffer = nil
        return offer.message
    }
    func canRevealCodeEditor(paneID: UUID) -> Bool {
        guard canChangeCodeCanvas(paneID: paneID) else { return false }
        if projects?.editors.pane(paneID: paneID)?.selectedBuffer != nil { return true }
        guard let preview = projects?.filePreview else { return false }
        return ProjectFilePreviewPresentation.showsSurface(
            state: preview.state, ownerPaneID: preview.ownerPaneID, paneID: paneID)
    }
    func readGitChanges(paneID: UUID) {
        guard canReadGitChanges(paneID: paneID), let projects else { return }
        _ = git.read(paneID: paneID) { projects.makeGitSession(paneID: paneID) }
    }
    func refreshGitChanges(paneID: UUID) {
        guard canRefreshGitChanges(paneID: paneID) else { return }
        let presentationID = quickOpen.presentationID
        git.refresh(paneID: paneID)
        quickOpen.dismissIfStale(workspace: self, presentationID: presentationID)
    }

    func refreshVisibleGitChanges(paneID: UUID) {
        guard gitChangesVisiblePaneIDs.contains(paneID), isPaneVisible(paneID),
              let selection = projects?.selection else { return }
        if let session = git.sessions[paneID], session.selection == selection, session.isCurrent {
            refreshGitChanges(paneID: paneID)
        } else if canReadGitChanges(paneID: paneID) {
            readGitChanges(paneID: paneID)
        }
    }

    /// Chat selection alone does not grant Git access. Reuse only the current
    /// project owner's already-authorized read for visible Git panes.
    private func refreshGitAfterSameProjectChatSelection(paneID: UUID) {
        guard let selection = projects?.selection,
              settledChatProject?.selection == selection,
              associatedProject(for: paneID)?.key == selectedChatProject?.key,
              selectedChatProject != nil else { return }
        for gitPaneID in gitChangesVisiblePaneIDs where isPaneVisible(gitPaneID) {
            refreshVisibleGitChanges(paneID: gitPaneID)
        }
    }

    /// A key-window notification carries no authority. Only the exact attached
    /// project window may trigger this pane's existing authorized Git read.
    func refreshGitChangesForForegroundWindow(paneID: UUID, window: NSWindow) {
        guard let attachment = nativeWindowCloseAttachment, attachment.isCurrent(),
              attachment.currentWindow() === window else { return }
        refreshVisibleGitChanges(paneID: paneID)
    }

    func associatedProject(for paneID: UUID) -> NativeChatProjectReference? {
        guard let id = chatStoreStorage[paneID]?.selectedThreadID else { return nil }
        return chatLibrary?.thread(id: id)?.project
    }
    struct LostChatProjectAccess: Equatable {
        let project: NativeChatProjectReference
        let mode: NativeAgentApprovalMode
        let capabilities: NativeChatProjectGrantCapabilities

        var message: String {
            "Folder unavailable. Reconnect \(project.displayName) to continue."
        }
    }

    /// The menu describes the current tool grant. The saved mode separately
    /// records what to restore after new folder consent.
    func effectiveProjectApprovalMode(for chat: NativeChatPaneStore) -> NativeAgentApprovalMode? {
        guard let library = chatLibrary, let threadID = chat.selectedThreadID else { return nil }
        let key = NativeChatModelSelectionKey(ownerID: library.ownerID, threadID: threadID)
        let access = chatAccess.access(for: key, fallback: concurrentChatProject(for: chat)?.reads)
        let owner = chatAgentProject(for: chat)
        if chat.threadProject == nil, owner?.selection == nil { return chatApprovalMode(for: key) }
        guard owner?.phase == .idle, access.isEnabled(for: owner?.selection) else { return nil }
        if access.requiresApprovalForSession { return .askForApproval }
        let mode = access.approvalMode
        if mode == .fullAccess {
            let route = chatProjectToolMetadata?(key)?.presentation ?? .local
            guard route.offersMutationPermissions, access.allowsEditing,
                  !route.offersCommandPermissions || access.allowsCommands,
                  access.hasCurrentRootIdentity(for: owner?.selection) else { return nil }
        }
        return mode
    }

    func lostChatProjectAccess(for chat: NativeChatPaneStore) -> LostChatProjectAccess? {
        guard let library = chatLibrary, let threadID = chat.selectedThreadID, let project = chat.threadProject else { return nil }
        let key = NativeChatModelSelectionKey(ownerID: library.ownerID, threadID: threadID)
        guard !chatApprovalPreferences.isProjectDisconnected(for: key),
              concurrentProjectRestorations[project.key] == nil else { return nil }
        let mode = chatApprovalMode(for: key)
        let access = agentAccess(for: chat)
        let owner = chatAgentProject(for: chat)
        if access.isPreparingProjectAccess || (owner != nil && owner?.phase != .idle) { return nil }
        if owner?.phase == .idle, access.hasCurrentRootIdentity(for: owner?.selection),
           access.allowsEditing, access.allowsCommands {
            return nil
        }
        return .init(project: project, mode: mode, capabilities: .readWriteCommands)
    }

    func chatProjectMatchesSelection(paneID: UUID) -> Bool {
        guard let associated = associatedProject(for: paneID) else { return true }
        return associated.key == selectedChatProject?.key
    }
    private(set) var pendingChatRename: PendingChatRename? {
        willSet { if newValue != nil { clearBrowserInputFocusRequests() } }
    }
    var isRenamingChat = false
    var chatRenameDraft = ""
    private(set) var pendingChatDelete: NativeChatDeleteConfirmation? {
        willSet { if newValue != nil { clearBrowserInputFocusRequests() } }
    }
    var isConfirmingChatDelete = false
    struct PendingBulkChatDelete: Identifiable, Equatable {
        struct Selection: Equatable {
            let threadID: UUID
            let threadRevision: UInt64
            let title: String
        }

        let id = UUID()
        let selections: [Selection]

        var count: Int { selections.count }
    }
    private(set) var pendingBulkChatDelete: PendingBulkChatDelete? {
        willSet { if newValue != nil { clearBrowserInputFocusRequests() } }
    }
    var isConfirmingBulkChatDelete = false
    private(set) var isSelectingChats = false
    private(set) var selectedChatIDs: Set<UUID> = []
    var drafts: [UUID: String] {
        get { draftStorage }
        set {
            guard !isCommittingLoss, !isInputFrozen, !isClosed else { return }
            var accepted = newValue
            for (paneID, chat) in chatStoreStorage {
                let value = newValue[paneID] ?? ""
                if !chat.draft.utf8.elementsEqual(value.utf8) { chat.draft = value }
                if chat.draft.isEmpty { accepted.removeValue(forKey: paneID) }
                else { accepted[paneID] = chat.draft }
            }
            replaceDraftStorage(accepted)
        }
    }
    private struct ChatActionScope: Equatable {
        let library: ObjectIdentifier
        let paneID: UUID
        let threadID: UUID?
        let selectionGeneration: UInt64
    }

    private var chatActionNotice: (scope: ChatActionScope, message: String)?
    private var workspaceErrorMessage: String?

    var errorMessage: String? {
        get {
            if let notice = chatActionNotice, notice.scope == chatActionScope { return notice.message }
            return workspaceErrorMessage
        }
        set {
            workspaceErrorMessage = newValue
            chatActionNotice = nil
        }
    }

    private var chatActionScope: ChatActionScope? {
        guard let library = chatLibrary,
              let chat = chatStoreStorage[layout.focusedPaneID] ?? chatStoreStorage[layout.workPanel.primaryPaneID]
        else { return nil }
        return .init(library: ObjectIdentifier(library), paneID: chat.paneID, threadID: chat.selectedThreadID,
                     selectionGeneration: chat.selectionGeneration)
    }

    private func reportChatActionError(_ message: String, scope: ChatActionScope?) {
        guard let scope, scope == chatActionScope, !isClosed else { return }
        workspaceErrorMessage = nil
        chatActionNotice = (scope, message)
    }

    private func clearChatActionError(scope: ChatActionScope?) {
        if chatActionNotice?.scope == scope { chatActionNotice = nil }
    }

    struct ChatDeletionProgress: Equatable {
        let id: UUID
        let title: String
        let completedCount: Int
        let totalCount: Int

        init(id: UUID, title: String) {
            self.id = id
            self.title = title
            completedCount = 0
            totalCount = 1
        }

        init(id: UUID, completedCount: Int, totalCount: Int) {
            self.id = id
            title = ""
            self.completedCount = completedCount
            self.totalCount = totalCount
        }

        var isBulk: Bool { totalCount > 1 }
        var statusText: String {
            guard isBulk else { return "Deleting \(title)…" }
            return "Deleting chats (\(min(completedCount + 1, totalCount)) of \(totalCount))…"
        }
    }
    private(set) var chatDeletionProgress: ChatDeletionProgress?
    private(set) var chatDeletionError: String?

    func dismissChatDeletionError() { chatDeletionError = nil }
    private(set) var isSavingUnsavedEditors = false
    @ObservationIgnored private var unsavedEditorSaveTask: Task<Void, Never>?
    private(set) var pendingChange: PendingPaneChange? {
        willSet {
            nativeWindowSheetConfirmation = nil
            if newValue != nil { clearBrowserInputFocusRequests() }
        }
    }
    // Presentation dismissal can precede the dialog action. Do not derive this
    // binding from pendingChange or clear the action in its binding setter.
    var isConfirmingChange = false
    private(set) var pendingProjectForget: PendingProjectForget? {
        willSet { if newValue != nil { clearBrowserInputFocusRequests() } }
    }
    var isConfirmingProjectForget = false
    private(set) var pendingProjectRemoval: ProjectRemoval? {
        willSet { if newValue != nil { clearBrowserInputFocusRequests() } }
    }
    var isConfirmingProjectRemoval = false
    private(set) var keyboardFocusRequest: PaneFocusRequest?
    private(set) var browserAddressFocusRequest: PaneFocusRequest?
    private(set) var browserFindFocusRequest: PaneFocusRequest?
    private(set) var chatModelChooserRequest: ChatModelChooserRequest?
    private(set) var chatModelChooserPresentation: ChatModelChooserPresentationOwner?
    private(set) var isInputFrozen = false {
        willSet { if newValue { clearBrowserInputFocusRequests() } }
        didSet {
            if isInputFrozen {
                clearBrowserInputFocusRequests()
            }
        }
    }
    private(set) var isClosed = false {
        didSet {
            if isClosed {
                chatModelChooserPresentation = nil
                nativeWindowSheetConfirmation = nil
                nativeWindowSheetObservation = nil
                nativeWindowSheetWindow = nil
                nativeWindowCloseAttachment = nil
                retryNativeClose = nil
                clearBrowserInputFocusRequests()
                chatAccess.disconnectAll()
            }
        }
    }
    var nativeCloseIsProtected: @MainActor () -> Bool = { false }
    var nativeCompositionIsClear: @MainActor () -> Bool = { true }
    @ObservationIgnored private var nativeWindowCloseAttachment: NativeWindowCloseAttachment?
    private var nativeWindowSheetRevision = UUID()
    @ObservationIgnored private weak var nativeWindowSheetWindow: NSWindow?
    @ObservationIgnored private var nativeWindowSheetObservation: (lease: UUID, generation: UUID, token: AnyCancellable?)?
    @ObservationIgnored private var nativeWindowSheetConfirmation: (id: UUID, lease: UUID, saving: Bool, token: AnyCancellable)?

    func bindNativeWindowCloseAttachment(_ attachment: NativeWindowCloseAttachment) {
        guard !isClosed, attachment.ownerID == ObjectIdentifier(self), attachment.isCurrent() else { return }
        let cancelledID = nativeWindowSheetConfirmation.flatMap { $0.lease != attachment.ownerLeaseID ? $0.id : nil }
        nativeWindowCloseAttachment = attachment
        bindNativeWindowSheetObservation(attachment)
        // Read the current slot, including during reentrant observable setters.
        nativeCloseIsProtected = { [weak self] in self?.nativeWindowCloseAttachment?.isCurrent() == true }
        nativeCompositionIsClear = { [weak self] in self?.nativeWindowCloseAttachment?.compositionIsClear() == true }
        if let cancelledID { cancelPendingChange(id: cancelledID) }
    }

    private func bindNativeWindowSheetObservation(_ attachment: NativeWindowCloseAttachment) {
        let window = attachment.currentWindow()
        if let binding = nativeWindowSheetObservation, binding.lease == attachment.ownerLeaseID,
           nativeWindowSheetWindow === window { return }
        nativeWindowSheetObservation = nil
        nativeWindowSheetWindow = window
        let lease = attachment.ownerLeaseID, generation = UUID()
        guard let window else {
            nativeWindowSheetObservation = (lease, generation, nil)
            nativeWindowSheetRevision = UUID()
            return
        }
        let token = NotificationCenter.default.publisher(for: NSWindow.willBeginSheetNotification, object: nil)
            .merge(with: NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification, object: nil))
            .filter { [weak window] notification in
                guard let window else { return false }
                return notification.object as? NSWindow === window
            }
            .sink { [weak self, weak window] _ in
                // Re-read AppKit after its notification stack. This publishes only
                // invalidation; attachedSheet remains the admission authority.
                Task { @MainActor [weak self, weak window] in
                    guard let self, !self.isClosed, let window,
                          let binding = self.nativeWindowSheetObservation,
                          binding.generation == generation, binding.lease == lease,
                          self.nativeWindowSheetWindow === window,
                          let current = self.nativeWindowCloseAttachment,
                          current.ownerLeaseID == lease, current.isCurrent(),
                          current.currentWindow() === window else { return }
                    self.nativeWindowSheetRevision = UUID()
                }
            }
        nativeWindowSheetObservation = (lease, generation, token)
        nativeWindowSheetRevision = UUID()
    }

    private func nativeWindowCloseContinuation(fallback: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
        guard let attachment = nativeWindowCloseAttachment else {
            // Direct non-native callers have no attachment to transfer. An
            // attachment acquired later cannot inherit that unbound request.
            return { [weak self] in
                guard let self, !self.isClosed, self.nativeWindowCloseAttachment == nil else { return }
                fallback()
            }
        }
        let lease = attachment.ownerLeaseID
        return { [weak self] in
            guard let self, !self.isClosed, let current = self.nativeWindowCloseAttachment,
                  current.ownerLeaseID == lease, current.isCurrent() else { return }
            current.retry()
        }
    }
    private func compositionIsClear() -> Bool { nativeInputIsClear && !terminals.hasMarkedText }
    @ObservationIgnored private var draftRevisions: [UUID: UUID] = [:]
    @ObservationIgnored private var quitReviewID: UUID? {
        willSet { if newValue != nil { clearBrowserInputFocusRequests() } }
    }
    @ObservationIgnored private var approvedNativeClose: LossSnapshot?
    @ObservationIgnored private var retryNativeClose: (@MainActor () -> Void)?
    @ObservationIgnored private var sourceSaveLossDrainTask: Task<Void, Never>?
    @ObservationIgnored private var nativeCloseTask: Task<ProjectProfileDrainOutcome, Never>?
    @ObservationIgnored private var nativeProjectCleanupWarning = false
    @ObservationIgnored private var retiredLanguageServices: [ProjectLanguageServiceCoordinator] = []
    @ObservationIgnored private var languageRetirementEpoch = UUID()
    @ObservationIgnored private var isCommittingLoss = false {
        willSet { if newValue { clearBrowserInputFocusRequests() } }
    }
    @ObservationIgnored private var terminalLossTask: Task<Void, Never>?

    init(
        makeChatRuntime: @escaping @MainActor @Sendable () -> any NativeChatRuntime = {
#if FUSION_QA_PROFILE && FUSION_QA_DEVICE_LINK
            NativeDeviceLinkQAEngine()
#elseif FUSION_CUSTOM_CATALOG_QA_PROFILE
            NativeCustomCatalogQA.DeniedRuntime()
#elseif FUSION_CHATSTORE_69E_QA_PROFILE
            NativeChatStore69EQA(endpoint: NativeQAProfile.configuration.endpoint,
                interruption: NativeQAProfile.chatstoreInterruption)
#elseif FUSION_RENDER328_QA_PROFILE
            NativeRender328QA(root: NativeQAProfile.configuration.root, endpoint: NativeQAProfile.configuration.endpoint)
#elseif FUSION_OFFLINE_QA_PROFILE
            NativeRuntimeProcessSupervisor(locator: BundledNativeRuntimeExecutableLocator())
#else
            NativeRuntimeProcessSupervisor(locator: BundledNativeRuntimeExecutableLocator(), localNetworkProbe: .init())
#endif
        },
        chatProvider: NativeLocalModelProvider = .developerDefault,
        chatConfiguration: (@MainActor () throws -> NativeModelConfiguration)? = nil,
        agentApprovalSettings: NativeAgentApprovalSettings? = nil,
        chatApprovalPreferences: NativeChatApprovalPreferences? = nil,
        terminals: WorkspaceTerminalStore? = nil,
        presentationSession: WorkspacePresentationSession? = nil,
        composerMemoryVaultAccess: NativeMemoryVaultAccess? = nil,
        isLinkedPhoneWorkspace: Bool = false
    ) {
        self.isLinkedPhoneWorkspace = isLinkedPhoneWorkspace
        self.presentationSession = presentationSession
        self.composerMemoryVaultAccess = composerMemoryVaultAccess
        browsers = WorkspaceBrowserStore(profileID: presentationSession?.ownerID.rawValue.uuidString.lowercased() ?? "default")
        if let restored = presentationSession?.initialPresentation {
            layout = restored.layout.restoringLegacyTaskPanesAsChats()
            composerDrafts = restored.composerDrafts
            retainedEditorDrafts = restored.retainedEditorDrafts
            sceneProjectSelection = restored.projectSelection
            restoredComposerThreads = Dictionary(uniqueKeysWithValues: restored.chatSelections.compactMap {
                selection in selection.threadID.map { (selection.paneID, $0) }
            })
            initialChatSelections = Dictionary(uniqueKeysWithValues: restored.chatSelections.map {
                ($0.paneID, NativeChatInitialSelection.restored($0.threadID))
            })
        }
        self.terminals = terminals ?? WorkspaceTerminalStore(resolveHelper: { try BundledTerminalHelperLocator().locate() })
        self.makeChatRuntime = makeChatRuntime
        self.chatProvider = chatProvider
        self.chatConfiguration = chatConfiguration
        let approvalPreferences = chatApprovalPreferences ?? NativeChatApprovalPreferences()
        self.chatApprovalPreferences = approvalPreferences
        chatAccess = WorkspaceChatAccess(approvalSettings: agentApprovalSettings, approvalPreferences: approvalPreferences)
        chatAccess.configure = { [weak self] store in
            store.inputBlockWillBegin = { [weak self] in self?.clearBrowserInputFocusRequests() }
        }
        chatAccess.configure(chatAccess.projectReads)
        chatAccess.projectReads.approvalSettings.observe(owner: self) { [weak self] in
            guard let self else { return }
            for chat in self.chatRunPresentations {
                let key = self.chatLibrary.flatMap { library in
                    chat.selectedThreadID.map { NativeChatModelSelectionKey(ownerID: library.ownerID, threadID: $0) }
                }
                if self.chatAccess.access(for: key).chatApprovalMode == nil { chat.cancelWorkspaceRun() }
            }
        }
        if isLinkedPhoneWorkspace {
            // Headless linked-phone workspaces have no NSWindow close button to guard.
            nativeCloseIsProtected = { [weak self] in self?.isClosed == false }
        }
        for (paneID, owner) in layout.agentBrowserOwners {
            browsers.markAgentOpened(paneID, owner: .init(paneID: owner.chatPaneID,
                threadID: owner.threadID, selection: 0, sideChatID: owner.sideChatID))
        }
        ensureChatPanes()
        ensureBrowserPanes()
    }

    func bindModelConnections(_ connections: NativeModelConnectionStore) {
        guard !isClosed else { return }
        boundLocalModelConnections = connections
        attachQuietNamedServerLimitRefreshToOpenChats()
        chatConfigurationRevision = UUID()
        chatConfiguration = { try connections.chatConfiguration() }
        invalidateChatContextProof = { try await connections.invalidateContextProof(for: $0) }
    }

    private var chatRunPresentations: [NativeChatPaneStore] {
        let retained = chatLibrary?.activeRunPresentations.filter { chatStoreStorage[$0.paneID] != nil } ?? []
        var seen = Set<ObjectIdentifier>()
        return (Array(chatStoreStorage.values) + retained).filter { seen.insert(ObjectIdentifier($0)).inserted }
    }

    @ObservationIgnored private var pinnedInlineMutationReview: (id: UUID, paneID: UUID,
        threadID: UUID, generation: UInt64)?

    func pinInlineAgentMutationReview(id: UUID, paneID: UUID) {
        guard let owner = inlineAgentMutationReviewOwner(for: paneID),
              owner.pendingReview?.id == id, let chat = chatStoreStorage[paneID],
              let threadID = chat.selectedThreadID else { return }
        pinnedInlineMutationReview = (id, paneID, threadID, chat.selectionGeneration)
    }

    private func hasPinnedInlineMutationReview(for owner: NativeAgentWorkspaceAccessStore) -> Bool {
        guard let pin = pinnedInlineMutationReview else { return false }
        guard owner.pendingReview?.id == pin.id,
              let chat = chatStoreStorage[pin.paneID],
              chat.selectedThreadID == pin.threadID,
              chat.selectionGeneration == pin.generation,
              layout.panes.contains(where: { $0.id == pin.paneID && $0.kind == .chat }),
              agentAccess(for: pin.paneID) === owner else {
            pinnedInlineMutationReview = nil
            return false
        }
        return !isRavenSelected || layout.poppedPanes[pin.paneID] != nil
    }

    func inlineAgentMutationReviewOwner(for paneID: UUID) -> NativeAgentWorkspaceAccessStore? {
        guard !isRavenSelected || layout.poppedPanes[paneID] != nil,
              isPaneVisible(paneID), let chat = chatStoreStorage[paneID],
              chat.selectedThreadID != nil, let owner = chatAccess.reviewOwner,
              owner.pendingReview != nil, agentAccess(for: paneID) === owner else { return nil }
        return owner
    }

    func hasVisibleInlineMutationReview(for owner: NativeAgentWorkspaceAccessStore) -> Bool {
        owner.pendingReview != nil && chatStoreStorage.keys.contains {
            inlineAgentMutationReviewOwner(for: $0) === owner
        }
    }

    func hasReachableInlineMutationReview(for owner: NativeAgentWorkspaceAccessStore,
                                          mainCanvasCovered: Bool = false) -> Bool {
        if mainCanvasCovered {
            return owner.pendingReview != nil && layout.poppedPanes.keys.contains {
                inlineAgentMutationReviewOwner(for: $0) === owner
            }
        }
        return hasVisibleInlineMutationReview(for: owner) || hasPinnedInlineMutationReview(for: owner)
    }

    func stopAgentReview(id: UUID) {
        guard let owner = chatAccess.all.first(where: {
            $0.pendingReview?.id == id || $0.pendingCommandReview?.id == id || $0.pendingExternalActionReview?.id == id
        }) else { return }
        owner.stopReview(id: id) { fence in
            for chat in chatRunPresentations {
                if chat.cancelWorkspaceRun(publicationFence: fence) { return true }
            }
            return false
        }
    }

    @ObservationIgnored private var linkedPhoneModelCatalog: NativeDeviceLinkModelCatalogSource?
    @ObservationIgnored private var linkedPhoneModelOverride: (threadID: UUID, modelID: String)?
    @ObservationIgnored private var selectedCodexAccount: ((NativeChatModelSelectionKey?) -> NativeCodexSubscriptionStore?)?
    @ObservationIgnored private var subscriptionRuntime: ((NativeLocalProviderKind, String?) -> (any NativeChatRuntime)?)?
    func bindChatModels(_ models: NativeChatModelSelectionStore, local: NativeModelConnectionStore,
                        codex: NativeCodexSubscriptionStore, claude: NativeClaudeSubscriptionStore,
                        chatGPT: NativeChatGPTConnectionStore? = nil) {
        guard !isClosed else { return }
        boundLocalModelConnections = local
        attachQuietNamedServerLimitRefreshToOpenChats()
        chatConfigurationRevision = UUID()
        invalidateChatContextProof = { try await local.invalidateContextProof(for: $0) }
        let mergedRegistration: (@MainActor () -> UUID?)?
        if let chatGPT {
            mergedRegistration = { [weak chatGPT] in
                guard let owner = chatGPT, let id = owner.activeMergedRegistrationID,
                      owner.legacyMigrationRegistrationID == id else { return nil }
                return id
            }
        } else { mergedRegistration = nil }
        models.bindChatGPTConnections(registered: { [weak chatGPT] in chatGPT?.isRegistered($0) == true },
                                      generation: { [weak chatGPT] in chatGPT?.catalogGeneration(for: $0) },
                                      mergedRegistration: mergedRegistration)
        func selectedCodex(_ key: NativeChatModelSelectionKey?) -> NativeCodexSubscriptionStore? {
            switch models.effectiveCodexConnection(for: key) {
            case nil: return nil
            case .managedCodex: return chatGPT == nil ? codex : nil
            case .chatGPTRegistration(let id): return chatGPT?.connection(for: id)
            }
        }
        subscriptionSupportsImages = { key, provider in
            guard let id = models.modelID(for: provider, local: local, chat: key) else { return false }
            switch provider {
            case .codex:
                return selectedCodex(key)?.models.first { $0.id.utf8.elementsEqual(id.utf8) }?.supportsImageInput == true
            case .claude:
                return claude.models.first { $0.id.utf8.elementsEqual(id.utf8) }?.supportsImageInput == true
            default:
                return false
            }
        }
        self.sideChatChatGPT = chatGPT
        sideChatRouteNotice = { key, kind in
            switch kind {
            case .codex:
                guard selectedCodex(key)?.isConnected == true else { return "Connect Codex in Settings." }
                guard case .chatGPTRegistration = models.effectiveCodexConnection(for: key) else {
                    return "Side chat requires the ChatGPT connection for Codex."
                }
                return models.choice(for: key)?.modelID == nil ? "Choose a Codex model to send." : nil
            case .claude:
                guard claude.isConnected else { return "Connect Claude in Settings." }
                return claude.sideChatFailureNotice ?? "Claude side chat is unavailable. Use the main chat for this connection."
            default:
                return models.routeAvailable(for: key, local: local) ? nil : "Connect \(kind.displayName) in Settings."
            }
        }
        sideChatConfigurationForThread = { key in
            guard NativeLocalProviderKind.localCases.contains(models.provider(for: key)) else {
                throw NativeModelConnectionError.notConfigured
            }
            return try models.configuration(local: local, chat: key, refreshNetwork: false)
        }
        subscriptionSideChatRoute = { key in
            // Claude's isolated launch has no verified protection against refresh
            // of the ordinary account's login.
            let reference = models.effectiveCodexConnection(for: key)
            guard models.provider(for: key) == .codex, case .chatGPTRegistration = reference,
                  let account = selectedCodex(key), let ticket = account.chatAdmissionID,
                  let runtime = account.makeSideChatRuntime() else {
                throw NativeModelConnectionError.notConfigured
            }
            let selected = try models.configuration(local: local, chat: key,
                admittedCodexConnection: reference, refreshNetwork: false)
            return (.init(provider: selected.provider, subscriptionConnectionID: ticket,
                          reasoningEffort: selected.reasoningEffort), runtime)
        }
        selectedCodexAccount = selectedCodex
        subscriptionRuntime = { kind, ticket in
            guard let ticket else { return nil }
            if kind == .claude { return claude.chatAdmissionID == ticket ? claude.makeChatRuntime() : nil }
            guard kind == .codex else { return nil }
            var matches: [NativeCodexSubscriptionStore] = []
            if chatGPT == nil, codex.chatAdmissionID == ticket { matches.append(codex) }
            if let id = chatGPT?.registrationID, let owned = chatGPT?.connection(for: id), owned.chatAdmissionID == ticket {
                matches.append(owned)
            }
            return matches.count == 1 ? matches[0].makeChatRuntime() : nil
        }
        chatModelChoices = models
        if isLinkedPhoneWorkspace {
            linkedPhoneModelCatalog = .init(selection: models, local: local, codex: codex, claude: claude, chatGPT: chatGPT)
        }
        let bindingRevision = chatConfigurationRevision
        chatProjectToolMetadata = { key in
            guard models.isLoaded, let choices = models.choices(for: key) else { return nil }
            let provider = choices.provider
            let account = provider == .codex ? selectedCodex(key) : nil
            let presentation = NativeChatProjectToolPresentation(provider: provider,
                codexWorkspaceReadsAvailable: account?.workspaceReadsAvailable == true,
                claudeWorkspaceReadsAvailable: claude.workspaceReadsAvailable,
                claudeWorkspaceMutationsAvailable: claude.workspaceMutationsAvailable,
                claudeWorkspaceCommandsAvailable: claude.workspaceCommandsAvailable,
                codexWorkspaceMutationsAvailable: account?.workspaceMutationsAvailable == true,
                codexWorkspaceCommandsAvailable: account?.workspaceCommandsAvailable == true)
            return ProjectToolMetadata(bindingRevision: bindingRevision, revision: choices.revision, provider: provider,
                localRouteID: provider.isSubscription ? nil : local.catalogRouteID(for: provider),
                routeAvailable: models.routeAvailable(for: key, local: local),
                codexConnection: provider == .codex ? models.effectiveCodexConnection(for: key) : nil,
                subscriptionAdmissionID: provider == .codex ? account?.chatAdmissionID :
                    provider == .claude ? claude.chatAdmissionID : nil,
                presentation: presentation)
        }
        chatDiscoveryIsLoading = { [weak self] threadID in
            let key = self?.chatLibrary.flatMap { library in threadID.map { NativeChatModelSelectionKey(ownerID: library.ownerID, threadID: $0) } }
            let provider = models.provider(for: key)
            if provider == .codex, let account = selectedCodex(key) {
                return account.loadingModels && !account.hasUsableModelCatalog
            }
            return provider == .claude && claude.loadingModels && !claude.hasUsableModelCatalog
        }
        chatSubscriptionReadiness = { [weak self] threadID in
            let key = self?.chatLibrary.flatMap { library in
                threadID.map { NativeChatModelSelectionKey(ownerID: library.ownerID, threadID: $0) }
            }
            switch models.provider(for: key) {
            case .codex:
                guard let account = selectedCodex(key) else { return nil }
                return .init(owner: ObjectIdentifier(account), generation: account.readinessGeneration,
                    isPending: account.isConnecting || (account.loadingModels && !account.hasUsableModelCatalog) ||
                        (threadID != nil && account.loadingProjectModels && account.projectModels == nil),
                    isReady: account.hasUsableModelCatalog)
            case .claude:
                return .init(owner: ObjectIdentifier(claude), generation: claude.readinessGeneration,
                    isPending: claude.isConnecting || (claude.loadingModels && !claude.hasUsableModelCatalog),
                    isReady: claude.hasUsableModelCatalog)
            default: return nil
            }
        }
        chatConfigurationForThread = { [weak self] threadID in
            guard let self, let library = self.chatLibrary else { throw NativeModelConnectionError.notConfigured }
            try models.initializeLibrary(library)
            let key = threadID.map { NativeChatModelSelectionKey(ownerID: library.ownerID, threadID: $0) }
            let account = selectedCodex(key)
            if models.provider(for: key) == .codex, account?.isConnected != true { throw NativeModelConnectionError.notConfigured }
            if models.provider(for: key) == .claude, !claude.isConnected {
                throw ClaudeConnectionUnavailable()
            }
            let provider = models.provider(for: key)
            if (provider == .codex && account?.hasUsableModelCatalog != true) ||
                (provider == .claude && !claude.hasUsableModelCatalog) {
                throw NativeModelConnectionError.notLoaded
            }
            let accountModels: [NativeChatModelOption]?
            if provider == .codex {
                accountModels = account.map { NativeChatModelOption.codexOptions($0.models) }
            } else if provider == .claude {
                accountModels = NativeChatModelOption.claudeOptions(claude.models)
            } else {
                accountModels = nil
            }
            let reference = models.effectiveCodexConnection(for: key)
            let isChatGPT: Bool
            if provider == .codex, case .chatGPTRegistration(let id) = reference {
                guard let generation = chatGPT?.catalogGeneration(for: id), account?.hasLoadedModels == true, let accountModels else {
                    throw NativeModelConnectionError.notLoaded
                }
                try models.updateCatalog(accountModels, for: .codex, routeID: generation, codexConnection: .chatGPTRegistration(id))
                isChatGPT = true
            } else { isChatGPT = false }
            let selected = try models.configuration(local: local, chat: key,
                subscriptionModels: isChatGPT ? nil : accountModels, admittedCodexConnection: isChatGPT ? reference : nil)
            let ticket = selected.provider.kind == .codex ? account?.chatAdmissionID : selected.provider.kind == .claude ? claude.chatAdmissionID : nil
            return NativeModelConfiguration(provider: selected.provider, apiKey: selected.apiKey, subscriptionConnectionID: ticket,
                reasoningEffort: selected.reasoningEffort,
                supportsSubscriptionWorkspaceReads: selected.provider.kind == .codex ? account?.workspaceReadsAvailable == true : selected.provider.kind == .claude && claude.workspaceReadsAvailable,
                supportsSubscriptionWorkspaceMutations: selected.provider.kind == .codex ? account?.workspaceMutationsAvailable == true : selected.provider.kind == .claude && claude.workspaceMutationsAvailable,
                supportsSubscriptionWorkspaceCommands: selected.provider.kind == .codex ? account?.workspaceCommandsAvailable == true : selected.provider.kind == .claude && claude.workspaceCommandsAvailable,
                contextCapacity: selected.contextCapacity, maximumTurnOutputTokens: selected.maximumTurnOutputTokens,
                contextProofScope: selected.contextProofScope, supportsVision: selected.supportsVision)
        }
    }

    func currentChatConfiguration(paneID: UUID? = nil) throws -> NativeModelConfiguration {
        try currentChatConfiguration(for: chatStoreStorage[paneID ?? layout.focusedPaneID])
    }

    private func currentChatConfiguration(for chat: NativeChatPaneStore?,
                                          checkProjectCatalog: Bool = true) throws -> NativeModelConfiguration {
        _ = chatConfigurationRevision
        if let run = linkedPhoneModelOverride, chat?.selectedThreadID == run.threadID {
            return try resolveLinkedPhoneModel(run.modelID, refreshNetwork: checkProjectCatalog).configuration
        }
#if FUSION_QA_PROFILE && FUSION_QA_DEVICE_LINK
        return linkedPhoneQAConfiguration ?? NativeDeviceLinkQAEngine.localConfiguration
#elseif FUSION_CHATSTORE_69E_QA_PROFILE
        guard let threadID = chat?.selectedThreadID,
              let title = chatLibrary?.thread(id: threadID)?.title else {
            throw NativeRuntimeError.invalidRequest("Select a named QA69E chat before sending.")
        }
        return try NativeChatStore69EQA.configuration(title: title, endpoint: NativeQAProfile.configuration.endpoint)
#else
        if let chatConfigurationForThread {
            if checkProjectCatalog, let chat, let problem = codexProjectModelProblem(for: chat) {
                throw NativeRuntimeError.invalidRequest(problem)
            }
            return try chatConfigurationForThread(chat?.selectedThreadID)
        }
        return try chatConfiguration?() ?? NativeModelConfiguration(provider: chatProvider)
#endif
    }

    private func newChatSelection(_ library: NativeChatLibraryService,
                                  sourceThreadID: UUID? = nil) throws -> @MainActor (UUID) throws -> Void {
        let initializeModel: (@MainActor (UUID) throws -> Void)?
        let initializeDefault: (@MainActor (UUID) throws -> Void)?
        let source = sourceThreadID.flatMap { id in
            library.thread(id: id).map { _ in NativeChatModelSelectionKey(ownerID: library.ownerID, threadID: id) }
        }
        if let chatModelChoices {
            try chatModelChoices.initializeLibrary(library)
            initializeModel = try chatModelChoices.prepareNewChat(ownerID: library.ownerID,
                copying: source)
            initializeDefault = source == nil ? nil : try chatModelChoices.prepareNewChat(
                ownerID: library.ownerID)
        } else { initializeModel = nil; initializeDefault = nil }
        let ownerID = library.ownerID
        let mode = chatAccess.projectReads.approvalSettings.mode
        return { [chatApprovalPreferences, weak library] id in
            if let sourceThreadID, source != nil, library?.thread(id: sourceThreadID) == nil {
                try initializeDefault?(id)
            } else {
                try initializeModel?(id)
            }
            chatApprovalPreferences.select(mode, for: .init(ownerID: ownerID, threadID: id))
        }
    }

    struct PaneFocusRequest: Equatable {
        let paneID: UUID
        let requestID = UUID()
    }

    struct ChatModelChooserRequest: Equatable {
        let paneID: UUID
        let chatIdentity: ObjectIdentifier
        let threadID: UUID?
        let selectionGeneration: UInt64
        let requestID = UUID()
    }

    struct ChatModelChooserPresentationOwner: Equatable {
        let id: UUID
        let paneID: UUID
        let chatIdentity: ObjectIdentifier
        let threadID: UUID?
        let selectionGeneration: UInt64
        let modelKey: NativeChatModelSelectionKey?
    }

    /// Presentation-only handoff from Chat to a fresh Local Worker tab. It
    /// carries no project authority, task record, credentials, or execution
    /// permission; the Local Worker still requires explicit preparation.
    struct LocalWorkerDraftLaunch: Identifiable, Equatable {
        let id = UUID()
        let targetPaneID: UUID
        let brief: String
    }

    enum PaneChangeAction {
        case close(UUID)
        case preset(LayoutPreset)
        case tab(paneID: UUID, bufferID: UUID)
        case window
    }

    struct LossSnapshot {
        let panes: [PaneInstance]
        let layout: WorkspaceLayout
        let affectedPaneIDs: Set<UUID>
        let draftVersions: [UUID: UUID]
        let projectOwner: ProjectWindowStore?
        let recoveryGeneration: UUID?
        let editors: EditorWindowStore.Snapshot?
        let terminals: WorkspaceTerminalStore.Receipt
        let git: WorkspaceGitStore.Receipt
        let language: ProjectLanguageServiceCoordinator.Receipt?
        let languageRetirementEpoch: UUID
        let hasUnsavedChanges: Bool
        var requiresConfirmation: Bool { hasUnsavedChanges || terminals.requiresStopReview }
        func replacingEditors(_ updated: EditorWindowStore.Snapshot) -> LossSnapshot {
            LossSnapshot(panes: panes, layout: layout, affectedPaneIDs: affectedPaneIDs, draftVersions: draftVersions,
                projectOwner: projectOwner, recoveryGeneration: recoveryGeneration, editors: updated,
                terminals: terminals, git: git, language: language, languageRetirementEpoch: languageRetirementEpoch,
                hasUnsavedChanges: hasUnsavedChanges)
        }

    }

    struct PendingPaneChange: Identifiable {
        let id = UUID()
        let action: PaneChangeAction
        let snapshot: LossSnapshot
        let nativeWindowLeaseID: UUID?

        init(action: PaneChangeAction, snapshot: LossSnapshot, nativeWindowLeaseID: UUID? = nil) {
            self.action = action; self.snapshot = snapshot; self.nativeWindowLeaseID = nativeWindowLeaseID
        }
    }

    struct PendingProjectForget: Identifiable {
        let id = UUID()
        let project: ProjectGrantRecord
        let windowID: UUID
        let profileRecoveryGeneration: UUID

        func isCurrent(windowID: UUID, generation: UUID, canChooseFolder: Bool) -> Bool {
            self.windowID == windowID && profileRecoveryGeneration == generation && canChooseFolder
        }
    }

    struct PendingChatRename: Identifiable, Equatable {
        let id = UUID()
        let threadID: UUID
        let threadRevision: UInt64
        let title: String
        let libraryIdentity: ObjectIdentifier
    }

    var projectName: String { projects?.selection?.displayName ?? "No project selected" }
    var canAddPane: Bool { canInteractWithWorkPanel && layout.userPaneCount < WorkspaceLayout.maximumPaneCount }
    var hasPendingConfirmation: Bool { hasPendingConfirmation(excludingBranchConfirmationID: nil) }
    var hasConfirmationBlockingProjectRead: Bool {
        hasPendingConfirmation(excludingBranchConfirmationID: nil, allowingInlineMutationReview: true)
    }

    private var hasOnlyInlineMutationReview: Bool {
        guard let owner = chatAccess.reviewOwner, owner.pendingReview != nil,
              hasReachableInlineMutationReview(for: owner) else { return false }
        return chatAccess.all.allSatisfy { access in
            !access.isApplying && access.pendingCommandReview == nil &&
                access.pendingExternalActionReview == nil &&
                (access === owner || access.pendingReview == nil)
        }
    }

    private func hasPendingConfirmation(excludingBranchConfirmationID: UUID?,
                                        allowingInlineMutationReview: Bool = false) -> Bool {
        browserTransferReviews.pending != nil ||
        chatStoreStorage.values.contains { $0.hasPendingBranchConfirmation(excluding: excludingBranchConfirmationID) } ||
        (chatAccess.isBusy && !(allowingInlineMutationReview && hasOnlyInlineMutationReview)) ||
        isSavingUnsavedEditors || pendingChange != nil || pendingProjectForget != nil || pendingProjectRemoval != nil ||
        pendingChatDelete != nil || pendingBulkChatDelete != nil || pendingSideChatDiscard != nil ||
        pendingFullAccessConfirmation != nil || fullAccessFolderHandoff != nil ||
        concurrentChatProjects.values.contains { $0.owner.isChoosingFolder || $0.owner.isShowingConsent } ||
        projects?.isConfirmingFileRead == true ||
        projects?.isConfirmingProfileRecovery == true || quitReviewID != nil || isInputFrozen || isCommittingLoss
    }

    var canUseChatLibrary: Bool {
        !isClosed && !isInputFrozen && !isCommittingLoss && chatLibrary?.isReady == true
    }

    var canCreateChat: Bool {
        guard canUseChatLibrary, chatLibrary?.canMutate == true, !hasPendingConfirmation else { return false }
        guard let projects else { return true }
        guard projects.phase == .idle else { return false }
        guard let selection = projects.selection else { return true }
        return selectedChatProject != nil && settledChatProject?.selection == selection
    }

    var recentChats: [NativeChatThreadRecord] {
        guard let chatLibrary else { return [] }
        let activeMatches = chatLibrary.search(chatSearchQuery).filter {
            chatLibrary.archivedChatIDs.contains($0.id) == showsArchivedChats
        }
        let order = chatLibrary.sidebarOrder.order
        guard archivedChatSearchKey == completedArchivedChatSearchKey else { return order.sorted(activeMatches) }
        let ids = Set(activeMatches.map(\.id)).union(archivedChatSearchMatches)
        return order.sorted(chatLibrary.recentThreads.filter {
            ids.contains($0.id) && chatLibrary.archivedChatIDs.contains($0.id) == showsArchivedChats
        })
    }

    @ObservationIgnored private var completedArchivedChatSearchKey: ArchivedChatSearchKey?

    func searchArchivedChats(key: ArchivedChatSearchKey?) async {
        guard archivedChatSearchKey == key, !Task.isCancelled else { return }
        archivedChatSearchMatches = []
        archivedChatSearchError = nil
        completedArchivedChatSearchKey = key
        guard let key, key.canReadArchives, let library = chatLibrary,
              !key.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            isSearchingArchivedChats = false
            return
        }
        isSearchingArchivedChats = true
        defer { if archivedChatSearchKey == key { isSearchingArchivedChats = false } }
        do {
            try await Task.sleep(for: .milliseconds(150))
            guard archivedChatSearchKey == key else { return }
            let activeIDs = Set(library.search(key.query).map(\.id))
            for thread in library.recentThreads where !activeIDs.contains(thread.id) &&
                library.archivedChatIDs.contains(thread.id) == key.archivedChats &&
                library.hasEarlierArchivedHistory(threadID: thread.id) {
                try Task.checkCancellation()
                if try await library.archivedHistoryContains(threadID: thread.id, query: key.query) {
                    guard archivedChatSearchKey == key else { return }
                    archivedChatSearchMatches.insert(thread.id)
                }
            }
        } catch is CancellationError {
            return
        } catch {
            guard archivedChatSearchKey == key else { return }
            archivedChatSearchMatches = []
            archivedChatSearchError = error.localizedDescription
        }
    }

    func openUniqueChatSearchResult() {
        guard canUseChatLibrary, !hasPendingConfirmation, !quickOpen.isPresented,
              compositionIsClear(), !chatSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let matches = recentChats
        guard matches.count == 1, !isSearchingArchivedChats,
              (archivedChatSearchKey?.canReadArchives != true ||
               archivedChatSearchKey == completedArchivedChatSearchKey),
              archivedChatSearchIssue == nil else { return }
        selectChat(threadID: matches[0].id)
    }

    var focusedChatThreadID: UUID? {
        chatStoreStorage[layout.focusedPaneID]?.selectedThreadID
    }

    var canSendFocusedChat: Bool { canSubmitChat(from: layout.focusedPaneID) }

    var canChooseFocusedChatModel: Bool {
        guard canUseChatLibrary, !hasPendingConfirmation, !quickOpen.isPresented,
              compositionIsClear(), isPaneVisible(layout.focusedPaneID),
              let chat = chatStore(for: layout.focusedPaneID), chat.state != .closed,
              chatModelChoices?.isLoaded == true else { return false }
        return true
    }

    func selectedChatProviderKind(paneID: UUID) -> NativeLocalProviderKind? {
        guard chatStore(for: paneID) != nil, let chatModelChoices, chatModelChoices.isLoaded else { return nil }
        return chatModelChoices.choices(for: chatAccessKey(for: paneID))?.provider
    }

    func composerToolDefinitions(paneID: UUID, provider: NativeLocalProviderKind) -> NativeComposerToolDefinitions {
        guard let chat = chatStoreStorage[paneID] else { return .unknown }
        // These routes may add definitions only after resolving live grants.
        guard chat.fileAssistance?.contextPresentation == nil, browsers.agentSession == nil else { return .unknown }
        let project = associatedProject(for: paneID) ?? (chat.selectedThreadID == nil ? selectedChatProject : nil)
        if !provider.isSubscription {
            guard !chat.memoryToolsEnabled,
                  chat.extensions?.composerToolSetIsDynamic(for: project) != true else { return .unknown }
        }
        if chat.selectedThreadID == nil { return project == nil ? .serializedBytes(0) : .unknown }
        let capability: NativeSubscriptionWorkspaceCapability?
        switch projectToolPresentation(paneID: paneID) {
        case .codexReadOnly, .claudeReadOnly: capability = .reads
        case .codexReviewed, .claudeReviewed: capability = .reviewedMutations
        case .codexReviewedCommands, .claudeReviewedCommands: capability = .reviewedCommands
        case .local, .textOnly: capability = nil
        }
        if provider.isSubscription && capability == nil { return .serializedBytes(0) }
        guard let owner = chatAgentProject(for: chat) else { return .serializedBytes(0) }
        do {
            guard let configuration = try agentAccess(for: paneID).composerToolConfiguration(selection: owner.selection) else {
                return .serializedBytes(0)
            }
            return .workspace(provider: provider, configuration: configuration, capability: capability)
        } catch { return .unknown }
    }

    func projectToolPresentation(paneID: UUID) -> NativeChatProjectToolPresentation {
        guard let pane = chatStoreStorage[paneID], chatLibrary?.isReady == true else { return .textOnly }
        let key = chatAccessKey(for: paneID)
        guard pane.selectedThreadID == nil || key != nil else { return .textOnly }
        return chatProjectToolMetadata?(key)?.presentation ?? .textOnly
    }

    private struct FocusedProjectToolsTarget {
        let paneID: UUID
        let chat: NativeChatPaneStore
        let threadID: UUID
        let selectionGeneration: UInt64
        let key: NativeChatModelSelectionKey
        let metadata: ProjectToolMetadata
        let focusRevision: UUID
        let ownerRevision: UUID
        let window: NSWindow
    }

    private func focusedProjectToolsTarget() -> FocusedProjectToolsTarget? {
        let paneID = layout.focusedPaneID
        guard canUseChatLibrary, !hasPendingConfirmation, !quickOpen.isPresented,
              compositionIsClear(), isPaneVisible(paneID), let window = sourceSaveWindow,
              let chat = chatStoreStorage[paneID], chat.state != .closed, !chat.isRunning,
              let threadID = chat.selectedThreadID, !isPreparingChatProjectAccess(paneID: paneID),
              !chatAccess.isChoosing,
              let projects = chatAgentProject(for: chat), projects.phase == .idle, projects.selection != nil,
              let key = chatAccessKey(for: paneID),
              let metadata = chatProjectToolMetadata?(key), metadata.presentation.offersCommandPermissions,
              metadata.routeAvailable, metadata.provider.isSubscription || metadata.localRouteID != nil else { return nil }
        return .init(paneID: paneID, chat: chat, threadID: threadID,
                     selectionGeneration: chat.selectionGeneration, key: key, metadata: metadata,
                     focusRevision: projectToolsFocusRevision,
                     ownerRevision: projectToolsOwnerRevision, window: window)
    }

    var canOpenFocusedProjectTools: Bool { focusedProjectToolsTarget() != nil }

    func requestFocusedProjectTools() {
        guard let target = focusedProjectToolsTarget() else { return }
        openAgentAccess(paneID: target.paneID, threadID: target.threadID,
            selectionGeneration: target.selectionGeneration, allowEditing: true, allowCommands: true,
            keyboardTarget: target)
    }

    func requestFocusedChatModelChooser() {
        chatModelChooserRequest = nil
        guard canChooseFocusedChatModel, let chat = chatStore(for: layout.focusedPaneID) else { return }
        chatModelChooserRequest = .init(paneID: chat.paneID, chatIdentity: ObjectIdentifier(chat),
            threadID: chat.selectedThreadID, selectionGeneration: chat.selectionGeneration)
    }

    func admitsChatModelChooserRequest(_ request: ChatModelChooserRequest,
                                       paneID: UUID, chat: NativeChatPaneStore) -> Bool {
        chatModelChooserRequest == request && canChooseFocusedChatModel &&
        request.paneID == paneID && layout.focusedPaneID == paneID &&
        chatStore(for: paneID) === chat && request.chatIdentity == ObjectIdentifier(chat) &&
        request.threadID == chat.selectedThreadID && request.selectionGeneration == chat.selectionGeneration
    }

    func retireChatModelChooserRequest(_ requestID: UUID) {
        guard chatModelChooserRequest?.requestID == requestID else { return }
        chatModelChooserRequest = nil
    }

    func beginChatModelChooserPresentation(_ id: UUID, paneID: UUID,
                                           chat: NativeChatPaneStore,
                                           modelKey: NativeChatModelSelectionKey?) -> Bool {
        guard chatModelChooserPresentation == nil,
              admitsChatModelChooserPresentation(paneID: paneID, chat: chat, modelKey: modelKey) else { return false }
        chatModelChooserPresentation = .init(id: id, paneID: paneID, chatIdentity: ObjectIdentifier(chat),
            threadID: chat.selectedThreadID, selectionGeneration: chat.selectionGeneration, modelKey: modelKey)
        return true
    }

    func isChatModelChooserPresentationCurrent(_ id: UUID, paneID: UUID,
                                                chat: NativeChatPaneStore,
                                                modelKey: NativeChatModelSelectionKey?) -> Bool {
        guard let owner = chatModelChooserPresentation, owner.id == id,
              owner.paneID == paneID, owner.chatIdentity == ObjectIdentifier(chat),
              owner.threadID == chat.selectedThreadID,
              owner.selectionGeneration == chat.selectionGeneration,
              owner.modelKey == modelKey else { return false }
        return admitsChatModelChooserPresentation(paneID: paneID, chat: chat, modelKey: modelKey)
    }

    func retireChatModelChooserPresentation(_ id: UUID) {
        guard chatModelChooserPresentation?.id == id else { return }
        chatModelChooserPresentation = nil
    }

    private func admitsChatModelChooserPresentation(paneID: UUID, chat: NativeChatPaneStore,
                                                    modelKey: NativeChatModelSelectionKey?) -> Bool {
        guard !isClosed, !isInputFrozen, !isStoppingAgentRuns, !hasPendingConfirmation,
              !quickOpen.isPresented, compositionIsClear(), chat.state != .closed,
              paneID == chat.paneID else { return false }
        if modelKey?.isVolatile == true {
            return sideChat?.pane === chat && sideChat?.modelKey == modelKey && isPanelSideChatPresented &&
                modelKey?.ownerID == notificationOwnerID
        }
        return canChooseFocusedChatModel && layout.focusedPaneID == paneID &&
            chatStore(for: paneID) === chat &&
            modelKey == chat.selectedThreadID.flatMap { threadID in
                chatLibrary.map { .init(ownerID: $0.ownerID, threadID: threadID) }
            }
    }

    func subscriptionAttachmentNotice(paneID: UUID, chat: NativeChatPaneStore) -> String? {
        let key = chatAccessKey(for: paneID)
        let provider = chatModelChoices?.provider(for: key) ?? chatProvider.kind
        return chat.subscriptionAttachmentNotice(for: provider, supportsVision: subscriptionSupportsImages?(key, provider) == true)
    }

    /// A first prompt is a normal chat action. The composer must not require a
    /// separate "New Chat" click before it can create the durable conversation
    /// that owns the prompt. Existing chats retain their exact send contract.
    func canSubmitChat(from paneID: UUID) -> Bool {
        canSubmitChat(from: paneID, requiringFocus: true)
    }

    /// A visible Send button may claim focus on activation. The actual send
    /// still passes through canSubmitChat after recordKeyboardFocus.
    func canActivateChatSend(from paneID: UUID) -> Bool {
        canSubmitChat(from: paneID, requiringFocus: false) &&
            (layout.focusedPaneID == paneID ||
             (!isInputFrozen && quitReviewID == nil && canInteractWithWorkPanel))
    }

    func activateChatSend(from paneID: UUID, expectedChat: NativeChatPaneStore) {
        guard isPaneVisible(paneID), chatStore(for: paneID) === expectedChat else { return }
        recordKeyboardFocus(paneID)
        guard layout.focusedPaneID == paneID, canSubmitChat(from: paneID) else { return }
        sendChat(from: paneID)
    }

    private func canSubmitChat(from paneID: UUID, requiringFocus: Bool) -> Bool {
        _ = nativeWindowSheetRevision
        guard let chat = chatStoreStorage[paneID], chat.linkedPhoneRunIsCurrent == nil,
              chatDraftStarts[paneID]?.generation != chat.selectionGeneration else { return false }
        let waitingForSubscription = chatSubscriptionReadiness?(chat.selectedThreadID)?.isPending == true
        guard !isStoppingAgentRuns, !quickOpen.isPresented, canUseChatLibrary, !hasPendingConfirmation,
              chatModelChooserRequest == nil, chatModelChooserPresentation == nil,
              nativeWindowCloseAttachment?.currentWindow()?.attachedSheet == nil,
              compositionIsClear(), isPaneVisible(paneID),
              (!requiringFocus || layout.focusedPaneID == paneID),
              !isPreparingChatProjectAccess(paneID: paneID),
              (waitingForSubscription || codexProjectModelProblem(paneID: paneID) == nil),
              (!chat.isRunning || chat.canQueueSendAfterCleanup || chat.executionForQueuedFollowup != nil),
              !chat.modelUsageLimitReached,
              subscriptionAttachmentNotice(paneID: paneID, chat: chat) == nil, chat.localImageAttachmentNotice == nil,
              presentationSession == nil || presentationSession?.ownerID == chatLibrary?.ownerID,
              composerTargets[paneID]?.ownerID == chatLibrary?.ownerID,
              composerTargets[paneID]?.threadID == chat.selectedThreadID,
              (waitingForSubscription || chatDiscoveryIsLoading?(chat.selectedThreadID) != true),
              chat.hasComposerInput else { return false }
        if queuedChatSends[ObjectIdentifier(chat)] != nil || lostChatProjectAccess(for: chat) != nil { return false }
        if chat.canSend { return true }
        if (chat.canQueueSendAfterCleanup || chat.executionForQueuedFollowup != nil),
           browsers.agentSession == nil { return true }
        return chat.selectedThreadID == nil && canCreateChat && chatDraftStarts[paneID] == nil
    }

    func chatSendUnavailableReason(from paneID: UUID) -> String? {
        guard let chat = chatStoreStorage[paneID] else { return nil }
        if let lost = lostChatProjectAccess(for: chat) { return lost.message }
        guard chat.hasComposerInput else { return nil }
        if let message = chat.queuedSendMessage { return message }
        guard !canActivateChatSend(from: paneID) else { return nil }
        if let cleanup = chat.runtimeCleanupMessage { return cleanup }
        if isStoppingAgentRuns { return "Fusion is still stopping agent runs." }
        if chat.isRunning { return "Wait for this turn to finish or press Stop." }
        if let problem = codexProjectModelProblem(paneID: paneID) { return problem }
        if let problem = subscriptionAttachmentNotice(paneID: paneID, chat: chat) ?? chat.localImageAttachmentNotice { return problem }
        if chat.modelUsageLimitReached { return "Monthly model limit reached. Open Usage in Settings." }
        if !chat.folderThreadIsHydrated || chatDiscoveryIsLoading?(chat.selectedThreadID) == true {
            return "Fusion is still opening this chat."
        }
        if !canUseChatLibrary { return "The chat library is unavailable. Your draft is kept." }
        if quickOpen.isPresented { return "Close Quick Open to send." }
        if !isPaneVisible(paneID) { return "Show this Chat pane to send." }
        if layout.focusedPaneID != paneID {
            if !canInteractWithWorkPanel || isInputFrozen || quitReviewID != nil {
                return workPanelInteractionMessage
            }
            return "Select this Chat pane to send."
        }
        if !compositionIsClear() { return "Finish composing text before sending." }
        if chat.state == .closed { return "This Chat pane is closed. Your draft is kept." }
        if chatDraftStartTasks[paneID] != nil { return "Fusion is creating this chat. Your prompt is kept." }
        if presentationSession != nil && presentationSession?.ownerID != chatLibrary?.ownerID {
            return "This composer belongs to a different library. Your draft is kept."
        }
        if composerTargets[paneID]?.ownerID != chatLibrary?.ownerID ||
            composerTargets[paneID]?.threadID != chat.selectedThreadID {
            return "Fusion is reconnecting this chat composer. Your draft is kept."
        }
        if isPreparingChatProjectAccess(paneID: paneID) { return "Fusion is opening this chat’s project access." }
        if hasPendingConfirmation || chatModelChooserRequest != nil || chatModelChooserPresentation != nil ||
            nativeWindowCloseAttachment?.currentWindow()?.attachedSheet != nil {
            return "Close or complete the open dialog to send."
        }
        if let threadID = chat.selectedThreadID, chatLibrary?.archivedChatIDs.contains(threadID) == true {
            return "Restore this chat to send new messages."
        }
        if chatLibrary?.folderThreadNearCapacity(chat.selectedThreadID) == true {
            return "This chat is nearing 100,000 messages. Start another chat to keep sending."
        }
        return "Fusion can’t send from this chat right now. Your draft is kept."
    }

    var canStopFocusedChat: Bool {
        !isClosed && !isInputFrozen && !isCommittingLoss &&
        isPaneVisible(layout.focusedPaneID) &&
        chatStoreStorage[layout.focusedPaneID]?.isRunning == true
    }

    var canRetryFocusedChat: Bool {
        !isStoppingAgentRuns && canUseChatLibrary && !hasPendingConfirmation && compositionIsClear() &&
        isPaneVisible(layout.focusedPaneID) && !isPreparingChatProjectAccess(paneID: layout.focusedPaneID) &&
        chatStoreStorage[layout.focusedPaneID]?.linkedPhoneRunIsCurrent == nil &&
        chatStoreStorage[layout.focusedPaneID]?.canRetryLastResponse == true
    }

    func hasChatProjectReadAccess(paneID: UUID) -> Bool {
        guard let owner = chatAgentProject(for: paneID) else { return false }
        return owner.phase == .idle && agentAccess(for: paneID).isEnabled(for: owner.selection)
    }

    func codexProjectModelProblem(paneID: UUID) -> String? {
        chatStoreStorage[paneID].flatMap { codexProjectModelProblem(for: $0) }
    }

    private func codexProjectModelProblem(for chat: NativeChatPaneStore) -> String? {
        guard let owner = chatAgentProject(for: chat), owner.phase == .idle,
              agentAccess(for: chat).isEnabled(for: owner.selection), let models = chatModelChoices,
              let key = chatAccessKey(for: chat), models.provider(for: key) == .codex,
              let id = models.choice(for: key)?.modelID else { return nil }
        return selectedCodexAccount?(key)?.projectModelProblem(for: id)
    }

    func isPreparingChatProjectAccess(paneID: UUID) -> Bool {
        guard let chat = chatStoreStorage[paneID], let owner = chatAgentProject(for: chat) else { return false }
        if let key = chat.threadProject?.key, concurrentProjectRestorations[key] != nil { return true }
        return (chat.threadProject != nil && owner.phase != .idle) || agentAccess(for: paneID).isChoosing ||
            fullAccessFolderHandoff?.request.paneID == paneID ||
            agentAccess(for: paneID).isPreparingReadAccess(for: owner.selection)
    }

    var canManageFocusedChat: Bool {
        canUseChatLibrary && chatLibrary?.canMutate == true && !hasPendingConfirmation &&
            chatDeletionProgress == nil && focusedChatThreadID != nil &&
            pendingChatRename?.threadID != focusedChatThreadID
    }

    var canSelectChats: Bool {
        canUseChatLibrary && chatLibrary?.canMutate == true && !hasPendingConfirmation &&
            chatDeletionProgress == nil
    }

    var selectedChatCount: Int { selectedChatIDs.count }

    var canRequestBulkChatDelete: Bool {
        isSelectingChats && !selectedChatIDs.isEmpty && canSelectChats &&
            selectedChatIDs.allSatisfy { chatLibrary?.archivedChatIDs.contains($0) == showsArchivedChats }
    }

    func chatStore(for paneID: UUID) -> NativeChatPaneStore? {
        guard layout.panes.contains(where: { $0.id == paneID && $0.kind == .chat }) else { return nil }
        return chatStoreStorage[paneID]
    }

    func bindChatLibrary(_ library: NativeChatLibraryService) {
        guard !isClosed else { return }
        if chatLibrary === library, presentationBindingReady == (library.state == .ready) { return }
        if let expectedOwner = presentationSession?.ownerID ?? chatLibrary?.ownerID,
           expectedOwner != library.ownerID {
            errorMessage = "This workspace belongs to a different local library. Its current drafts are retained."
            return
        }
        if chatLibrary !== library {
            chatArchiveActionID = UUID()
            recentChatArchive = nil
            cancelChatRename()
            closeSideChat()
            dismissRunLedger()
            dismissDeckChatExport()
            composerAttachmentsByThread.removeAll()
            ownedNewEmptyChatIDs.removeAll()
        }
        chatAccess.disconnectAll()
        projectToolsOwnerRevision = UUID()
        chatLibrary = library
        library.registerEmptyChatWorkspace(self)
        presentationBindingReady = library.state == .ready
        for store in chatStoreStorage.values { store.bind(library: library) }
        for id in chatStoreStorage.keys { chatSelectionDidChange(paneID: id) }
        schedulePresentationUpdate()
        restoreSelectedChatProjectIfNeeded()
    }

    func sendFocusedChat() { sendChat(from: layout.focusedPaneID) }

#if FUSION_QA_PROFILE && FUSION_QA_DEVICE_LINK
    @ObservationIgnored private var linkedPhoneQAConfiguration: NativeModelConfiguration?
#endif

    /// A dedicated background workspace owns this producer. The library
    /// publishes its progress to the ordinary chat panes without moving focus.
    func startLinkedPhoneRun(_ request: NativePhoneRunRequest,
                            isCurrent: @escaping @MainActor () -> Bool,
                            decideLocally: @escaping @MainActor (UUID, UUID, Bool) -> Bool,
                            onApproval: @escaping @MainActor (UUID, UUID) -> Void = { _, _ in },
                            onFinish: @escaping @MainActor () -> Void = {})
        async throws -> NativePhoneRunHandle {
        let unavailable = NativePhoneRunAdmissionError(.projectUnavailable)
        let busy = NativePhoneRunAdmissionError(.runBusy)
        guard isLinkedPhoneWorkspace, isCurrent(), let library = chatLibrary, let projects,
              let selection = projects.selection, selection.profileID == library.ownerID,
              selection.grantID.rawValue.uuidString.lowercased() == request.projectID,
              let reference = selectedChatProject, let root = projects.workingFolderURL(for: selection),
              projects.phase == .idle else { throw unavailable }
#if FUSION_QA_PROFILE && FUSION_QA_DEVICE_LINK
        guard NativeDeviceLinkQAEngine.isFixtureProject(selection, under: NativeQAProfile.configuration.root) else { throw unavailable }
#endif
        guard !isClosed, !isInputFrozen, canUseChatLibrary, library.canMutate,
              let pane = layout.panes.first(where: { $0.kind == .chat })?.id,
              let chat = chatStoreStorage[pane] else { throw NativePhoneRunAdmissionError(.deviceOff) }

        var newThreadID: UUID?
        var prepared = false
        var began = false
        let discardAbandonedThread: @MainActor () -> Void = { [weak chat, weak library] in
            guard !began, let threadID = newThreadID, let library else { return }
            newThreadID = nil
            if chat?.selectedThreadID == threadID { chat?.select(threadID: nil) }
            Task { try? await library.cleanupAbandonedEmptyChat(threadID: threadID) }
        }
        defer { if !prepared { discardAbandonedThread() } }
        let threadID: UUID
        if let existing = request.threadID {
            guard library.thread(id: existing)?.project?.key == reference.key else { throw unavailable }
            threadID = existing
        } else if let legacy = request.legacyThreadID, library.thread(id: legacy)?.project?.key == reference.key {
            threadID = legacy
        } else {
            guard canCreateChat else { throw NativePhoneRunAdmissionError(.deviceOff) }
            threadID = try await library.createThread(project: reference,
                initializeSelection: newChatSelection(library)).id
            newThreadID = threadID
        }
        guard isCurrent(), chatLibrary === library, self.projects === projects,
              projects.selection == selection, chatStoreStorage[pane] === chat else { throw unavailable }
        guard !library.hasRunningResponse(threadID: threadID),
              library.runtimeCleanupState(threadID: threadID) == nil else { throw busy }
        guard library.canStartRun(threadID: threadID) else {
            throw NativePhoneRunAdmissionError(.deviceOff, localNotice: library.archivedChatIDs.contains(threadID)
                ? "Restore this chat to send new messages." : "Fusion can’t send from this chat right now.")
        }

        let mode = NativeAgentApprovalMode(rawValue: request.mode.rawValue) ?? .askForApproval
        let key = NativeChatModelSelectionKey(ownerID: library.ownerID, threadID: threadID)
        let localMode = chatApprovalMode(for: key)
        guard !chatApprovalPreferences.isProjectDisconnected(for: key),
              let access = chatAccess.restorationSession(for: key) else { throw unavailable }
        chat.select(threadID: threadID)
        let generation = chat.selectionGeneration
        let current: @MainActor () -> Bool = { [weak self, weak chat, weak projects, weak library] in
            guard isCurrent(), let self, let chat, let projects, let library else { return false }
            return !self.isClosed && !self.isInputFrozen && self.projects === projects && self.chatLibrary === library &&
                projects.phase == .idle && projects.selection == selection && selection.agentAccessIsCurrent &&
                self.chatStoreStorage[pane] === chat && chat.selectedThreadID == threadID &&
                chat.selectionGeneration == generation && self.chatApprovalMode(for: key) == localMode &&
                !self.chatApprovalPreferences.isProjectDisconnected(for: key)
        }
        // The confirmed Mac ceiling authorizes this run's mode. Keep it on this
        // producer's lease and leave both the saved chat mode and consent alone.
        access.adoptSelectedFolder(url: root, selection: selection, chatMode: mode,
            capabilities: .readWriteCommands, isCurrent: current)
        for _ in 0..<100 {
            guard current() else { throw unavailable }
            if chat.folderThreadIsHydrated && !access.isPreparingReadAccess(for: selection) { break }
            try await Task.sleep(for: .milliseconds(70))
        }
        guard current(), chat.folderThreadIsHydrated, agentAccess(for: chat) === access,
              access.isEnabled(for: selection), access.linkedPhoneReview == nil else { throw unavailable }
        if access.requiresApprovalForSession && mode != .askForApproval {
            throw NativePhoneRunAdmissionError(.approvalModeForbidden)
        }
#if FUSION_QA_PROFILE && FUSION_QA_DEVICE_LINK
        linkedPhoneQAConfiguration = NativeDeviceLinkQAEngine.subscriptionConfiguration(prompt: request.prompt)
#endif
        let modelSelection = try linkedPhoneConfiguration(for: chat, modelID: request.modelID)
        // A chat from the list keeps its own model only if this Mac also offers that model to devices.
        if request.namesChat, request.modelID == nil,
           linkedPhoneModelCatalog?.offers(modelSelection.configuration, profile: library.ownerID) != true {
            throw NativePhoneRunAdmissionError(.modelUnavailable,
                localNotice: "Linked devices can’t use this chat’s model. Choose another model on the device.")
        }
        let configuration = modelSelection.configuration
        let (events, continuation) = AsyncStream.makeStream(of: NativePhoneRunEvent.self)
        let previousAnswer = chat.messages.last(where: { $0.role == .assistant })?.id
        let stop: @MainActor () -> Void = { [weak chat, weak access] in
            if !began { discardAbandonedThread(); return }
            guard let chat, access?.linkedPhoneReview?.id == request.id else { return }
            chat.cancel()
        }
        prepared = true
        return NativePhoneRunHandle(threadID: threadID, events: events, decide: { [weak access] id, allow in
            guard access?.linkedPhoneReview?.id == request.id else { return }
            access?.resolveReview(id: id, approved: allow, linkedPhoneAuthorized: true)
        }, stop: stop, begin: { [weak self, weak access, weak chat] in
            guard let self, let access, let chat, current() else { throw unavailable }
            guard !chat.isRunning, !library.hasRunningResponse(threadID: threadID),
                  library.runtimeCleanupState(threadID: threadID) == nil else { throw busy }
            guard library.canStartRun(threadID: threadID) else { throw NativePhoneRunAdmissionError(.deviceOff) }
            let currentConfiguration = try self.linkedPhoneConfiguration(for: chat, modelID: request.modelID).configuration
            guard currentConfiguration == configuration else {
                throw NativePhoneRunAdmissionError(.modelUnavailable,
                    localNotice: "The model connection changed. Check Models in Settings.")
            }
            if let modelID = request.modelID {
                self.linkedPhoneModelOverride = (threadID, modelID)
            }
            access.linkedPhoneReview = .init(id: request.id, mode: mode,
                allowsReviewedDelete: request.allowsReviewedDelete, isCurrent: current,
                decideLocally: { decideLocally(threadID, $0, $1) }, event: { event in
                    if case .approval(let id, _) = event { onApproval(threadID, id) }
                    continuation.yield(event)
                })
            chat.linkedPhoneRunIsCurrent = current
            chat.linkedPhoneStopRequested = { continuation.yield(.finished(.stopped)) }
            guard chat.sendLinkedPhoneInput(request) else {
                access.linkedPhoneReview = nil
                chat.linkedPhoneRunIsCurrent = nil
                chat.linkedPhoneStopRequested = nil
                self.linkedPhoneModelOverride = nil
                continuation.finish()
                if library.hasRunningResponse(threadID: threadID) { throw busy }
                throw NativePhoneRunAdmissionError(.deviceOff)
            }
            began = true
            Self.monitorLinkedPhoneReply(chat, previousAnswer: previousAnswer, current: current, stop: stop,
                                         continuation: continuation) { [weak self, weak chat, weak access] in
                if access?.linkedPhoneReview?.id == request.id {
                    access?.linkedPhoneReview = nil
                    chat?.linkedPhoneRunIsCurrent = nil
                    chat?.linkedPhoneStopRequested = nil
                    chat?.clearLinkedPhoneInput()
                    self?.linkedPhoneModelOverride = nil
                }
                onFinish()
            }
        }, modelName: modelSelection.name)
    }

    func createLinkedProjectlessChat() async throws -> NativeChatThreadRecord {
        guard isLinkedPhoneWorkspace, projects?.selection == nil, canCreateChat, let library = chatLibrary else {
            throw NativePhoneRunAdmissionError(.deviceOff)
        }
        return try await library.createThread(initializeSelection: newChatSelection(library))
    }

    func prepareProjectlessPhoneRun(_ request: NativePhoneRunRequest, threadID: UUID, revision: UInt64,
            isCurrent: @escaping @MainActor () -> Bool, onFinish: @escaping @MainActor () -> Void)
        async throws -> NativePhoneRunHandle {
        let unavailable = NativePhoneRunAdmissionError(.chatUnavailable)
        let busy = NativePhoneRunAdmissionError(.runBusy)
        guard isLinkedPhoneWorkspace, request.projectID == nil, request.mode == .askForApproval,
              let library = chatLibrary, let projects, projects.selection == nil,
              let pane = layout.panes.first(where: { $0.kind == .chat })?.id, let chat = chatStoreStorage[pane],
              isCurrent(), library.thread(id: threadID)?.revision == revision else { throw unavailable }
        chat.select(threadID: threadID)
        let generation = chat.selectionGeneration
        let current: @MainActor () -> Bool = { [weak self, weak chat, weak projects] in
            guard isCurrent(), let self, let chat, let projects else { return false }
            return !self.isClosed && !self.isInputFrozen && self.chatLibrary === library && self.projects === projects
                && projects.phase == .idle && projects.selection == nil && self.selectedChatProject == nil
                && self.chatStoreStorage[pane] === chat && chat.selectedThreadID == threadID
                && chat.selectionGeneration == generation && chat.fileAssistance?.contextPresentation == nil
        }
        for _ in 0..<100 {
            guard current(), library.thread(id: threadID)?.revision == revision else { throw unavailable }
            if chat.folderThreadIsHydrated { break }
            try await Task.sleep(for: .milliseconds(70))
        }
        guard current(), chat.folderThreadIsHydrated, library.thread(id: threadID)?.revision == revision else { throw unavailable }
        guard !library.hasRunningResponse(threadID: threadID), library.runtimeCleanupState(threadID: threadID) == nil else { throw busy }
#if FUSION_QA_PROFILE && FUSION_QA_DEVICE_LINK
        linkedPhoneQAConfiguration = NativeDeviceLinkQAEngine.subscriptionConfiguration(prompt: request.prompt)
#endif
        let selected = try linkedPhoneConfiguration(for: chat, modelID: request.modelID)
        guard request.modelID != nil || linkedPhoneModelCatalog?.offers(selected.configuration, profile: library.ownerID) == true else {
            throw NativePhoneRunAdmissionError(.modelUnavailable)
        }
        let (events, continuation) = AsyncStream.makeStream(of: NativePhoneRunEvent.self)
        let previous = chat.messages.last(where: { $0.role == .assistant })?.id
        var began = false
        let stop: @MainActor () -> Void = { [weak chat] in
            if began { chat?.cancel() }
            else { continuation.finish(); onFinish() }
        }
        return .init(threadID: threadID, events: events, decide: { _, _ in }, stop: stop, begin: { [weak self, weak chat] in
            guard let self, let chat, !began, current(), library.thread(id: threadID)?.revision == revision else { throw unavailable }
            guard !library.hasRunningResponse(threadID: threadID),
                  library.runtimeCleanupState(threadID: threadID) == nil else { throw busy }
            guard library.canStartRun(threadID: threadID) else { throw NativePhoneRunAdmissionError(.deviceOff) }
            guard try self.linkedPhoneConfiguration(for: chat, modelID: request.modelID).configuration == selected.configuration else {
                throw NativePhoneRunAdmissionError(.modelUnavailable)
            }
            if let modelID = request.modelID { self.linkedPhoneModelOverride = (threadID, modelID) }
            chat.linkedPhoneRunIsCurrent = current
            chat.linkedPhoneIsProjectless = true
            chat.linkedPhoneStopRequested = { continuation.yield(.finished(.stopped)) }
            let clear: @MainActor () -> Void = { [weak self, weak chat] in
                chat?.linkedPhoneRunIsCurrent = nil
                chat?.linkedPhoneIsProjectless = false
                chat?.linkedPhoneStopRequested = nil
                chat?.clearLinkedPhoneInput()
                self?.linkedPhoneModelOverride = nil
            }
            guard chat.sendLinkedPhoneInput(request) else {
                clear()
                continuation.finish()
                throw NativePhoneRunAdmissionError(library.hasRunningResponse(threadID: threadID) ? .runBusy : .deviceOff)
            }
            began = true
            Self.monitorLinkedPhoneReply(chat, previousAnswer: previous, current: current, stop: stop,
                                         continuation: continuation) {
                clear()
                onFinish()
            }
        }, modelName: selected.name)
    }

    private static func monitorLinkedPhoneReply(_ chat: NativeChatPaneStore, previousAnswer: UUID?,
            current: @escaping @MainActor () -> Bool, stop: @escaping @MainActor () -> Void,
            continuation: AsyncStream<NativePhoneRunEvent>.Continuation, onFinish: @escaping @MainActor () -> Void) {
        Task { @MainActor [weak chat] in
            defer { continuation.finish(); onFinish() }
            var streamed = ""
            var stopped = false
            while let chat {
                if !current(), !stopped { stop(); stopped = true }
                if case .cancelling = chat.presentationState { stopped = true }
                let running = chat.isRunning || chat.isPreparingChatSend
                let answer = chat.messages.last(where: { $0.role == .assistant })
                let completed = running || answer?.id == previousAnswer ? nil : answer?.content
                let text = completed ?? chat.streamingResponse
                if !stopped, text.utf8.starts(with: streamed.utf8), text.utf8.count > streamed.utf8.count,
                   let suffix = String(bytes: text.utf8.dropFirst(streamed.utf8.count), encoding: .utf8) {
                    streamed = text
                    continuation.yield(.reply(suffix))
                }
                if !running {
                    continuation.yield(.finished(stopped ? .stopped : completed == nil ? .failed : .complete))
                    return
                }
                try? await Task.sleep(for: .milliseconds(75))
            }
        }
    }

    func canRetainLinkedPhoneProject(threadID: UUID) -> Bool {
        // Keep the headless workspace registered while beginQuitHold detaches selection.
        let hasProjectAccess = projects?.selection?.agentAccessIsCurrent == true || projects?.phase == .preparingQuit
        guard isLinkedPhoneWorkspace, !isClosed, let library = chatLibrary,
              hasProjectAccess else { return false }
        let key = NativeChatModelSelectionKey(ownerID: library.ownerID, threadID: threadID)
        return !chatApprovalPreferences.isProjectDisconnected(for: key)
    }

    func releaseLinkedPhoneRunAccess() {
        guard isLinkedPhoneWorkspace else { return }
        linkedPhoneModelOverride = nil
        chatAccess.disconnectAll()
    }

    private func resolveLinkedPhoneModel(_ id: String, refreshNetwork: Bool) throws
        -> (configuration: NativeModelConfiguration, name: String) {
        guard let source = linkedPhoneModelCatalog, let profile = chatLibrary?.ownerID else {
            throw NativePhoneRunAdmissionError(.modelUnavailable)
        }
        return try source.resolve(id, profile: profile, refreshNetwork: refreshNetwork)
    }

    private func linkedPhoneConfiguration(for chat: NativeChatPaneStore, modelID: String?) throws
        -> (configuration: NativeModelConfiguration, name: String?) {
        if let modelID {
            let selected = try resolveLinkedPhoneModel(modelID, refreshNetwork: true)
            return (selected.configuration, selected.name)
        }
#if !(FUSION_QA_PROFILE && FUSION_QA_DEVICE_LINK)
        let threadID = chat.selectedThreadID
        if chatSubscriptionReadiness?(threadID)?.isPending == true || chatDiscoveryIsLoading?(threadID) == true {
            throw NativePhoneRunAdmissionError(.deviceOff, localNotice: "Fusion is still opening this chat.")
        }
#endif
        do {
            let configuration = try currentChatConfiguration(for: chat)
            return (configuration, linkedPhoneModelCatalog?.name(for: configuration))
        } catch is ClaudeConnectionUnavailable {
            throw NativePhoneRunAdmissionError(.modelUnavailable, localNotice: ClaudeConnectionUnavailable().errorDescription)
        } catch {
            let provider = chatModelChoices?.provider(for: chatAccessKey(for: chat))
            let notice = provider == .codex && selectedCodexAccount?(chatAccessKey(for: chat))?.isConnected != true
                ? "Connect Codex in Settings." : "The model connection is unavailable. Check Models in Settings."
            throw NativePhoneRunAdmissionError(.modelUnavailable, localNotice: notice)
        }
    }

    var linkedPhoneReviewOwner: NativeAgentWorkspaceAccessStore? {
        isLinkedPhoneWorkspace ? chatAccess.reviewOwner : nil
    }

    /// Sends from an existing conversation or creates exactly one fresh durable
    /// conversation for this prompt. This keeps the ordinary Chat path direct:
    /// local models, including Qwen, use their granted project tools here.
    func sendChat(from paneID: UUID, expectedConfiguration: NativeModelConfiguration? = nil,
                  readinessIsCurrent: (@MainActor () -> Bool)? = nil, resuming: Bool = false) {
        guard canSubmitChat(from: paneID), let chat = chatStoreStorage[paneID] else { return }
        let errorScope = chatActionScope
        chat.queuedSendMessage = nil
        guard readinessIsCurrent?() != false else {
            chat.queuedSendMessage = "The chat or access changed. Your draft is kept; send again to review it."
            return
        }
        if let expectedConfiguration,
           (try? currentChatConfiguration(paneID: paneID)) != expectedConfiguration {
            chat.queuedSendMessage = "The model connection changed. Your draft is kept; send again to review it."
            return
        }
        let waitsForConnection = chatSubscriptionReadiness?(chat.selectedThreadID)?.isPending == true
        let precedingExecutionID = chat.executionForQueuedFollowup
        if waitsForConnection || (!chat.canSend && (chat.canQueueSendAfterCleanup || precedingExecutionID != nil)) {
            let key = ObjectIdentifier(chat)
            let previous = queuedChatSends[key]?.id
            if waitsForConnection {
                queueSubscriptionReadySend(chat, paneID: paneID)
            } else {
                queueChatSend(chat, paneID: paneID, precedingExecutionID: precedingExecutionID)
            }
            if !resuming, let current = queuedChatSends[key]?.id, current != previous {
                chat.localSendAccepted?()
            }
            return
        }
        if chat.canSend {
            if chat.send() {
                clearChatActionError(scope: errorScope)
                if !resuming { chat.localSendAccepted?() }
            }
            return
        }
        guard chat.selectedThreadID == nil,
              let library = chatLibrary,
              chatDraftStartTasks[paneID] == nil else { return }
        guard let configuration = expectedConfiguration ?? (try? currentChatConfiguration(paneID: paneID)) else {
            chat.queuedSendMessage = "The model connection is unavailable. Your draft is kept; send again when ready."
            return
        }

        let operationID = UUID()
        let freshGeneration = chat.selectionGeneration
        let configurationRevision = chatConfigurationRevision
        let draft = chat.draft
        let draftRevision = chat.draftRevision
        let attachments = chat.composerAttachments, skillPicks = chat.skillPicks
        let extensionStore = chat.extensions, extensionRevision = chat.extensions?.revisions
        let project = selectedChatProject
        chatDraftStarts[paneID] = (operationID, freshGeneration)
        let operation = Task { [weak self, weak chat, library] in
            defer {
                if let self, self.chatDraftStarts[paneID]?.id == operationID {
                    self.chatDraftStarts[paneID] = nil
                    self.chatDraftStartTasks[paneID] = nil
                }
            }
            do {
                guard let self else { return }
                let thread = try await library.createThread(project: project, initializeSelection: self.newChatSelection(library))
                guard !Task.isCancelled,
                      self.chatDraftStarts[paneID]?.id == operationID,
                      !self.isClosed, !self.isInputFrozen,
                      self.chatLibrary === library, self.selectedChatProject == project,
                      self.chatStoreStorage[paneID] === chat,
                      let chat, chat.selectedThreadID == nil,
                      chat.selectionGeneration == freshGeneration,
                      chat.draftRevision == draftRevision,
                      chat.composerAttachments == attachments, chat.skillPicks == skillPicks,
                      chat.draft.utf8.elementsEqual(draft.utf8),
                      readinessIsCurrent?() != false else { return }
                self.transferFreshComposer(paneID: paneID, threadID: thread.id)
                chat.select(threadID: thread.id)
                guard chat.selectedThreadID == thread.id else { return }
                let generation = chat.selectionGeneration
                self.chatDraftStarts[paneID] = (operationID, generation)
                chat.replaceComposerAttachments(attachments, generation: generation)
                chat.moveFreshSkillPicks(skillPicks)
                let selectedDraftRevision = chat.draftRevision
                await chat.waitForFolderHydration()
                guard !Task.isCancelled, self.chatDraftStarts[paneID]?.id == operationID,
                      !self.isClosed, !self.isInputFrozen,
                      self.chatLibrary === library, self.selectedChatProject == project,
                      self.chatStoreStorage[paneID] === chat, chat.selectedThreadID == thread.id,
                      chat.selectionGeneration == generation, chat.folderThreadIsHydrated,
                      chat.draftRevision == selectedDraftRevision, chat.draft.utf8.elementsEqual(draft.utf8),
                      chat.composerAttachments == attachments, chat.skillPicks == skillPicks else { return }
                guard self.chatConfigurationRevision == configurationRevision else {
                    chat.queuedSendMessage = "The model connection changed. Your draft is kept; send again to review it."
                    return
                }
                guard chat.extensions === extensionStore, chat.extensions?.revisions == extensionRevision else {
                    chat.queuedSendMessage = "Skills or tools changed. Your draft is kept; send again to review it."
                    return
                }
                // Resume through ordinary Send admission after the pending
                // operation has released this selection on the main actor.
                self.chatDraftStartTasks[paneID] = nil
                self.chatDraftStarts[paneID] = nil
                self.sendChat(from: paneID, expectedConfiguration: configuration, resuming: true)
            } catch {
                guard !Task.isCancelled,
                      let self, self.chatDraftStarts[paneID]?.id == operationID else { return }
                self.reportChatActionError(Self.chatMessage(error), scope: errorScope)
            }
        }
        chatDraftStartTasks[paneID] = operation
        if !resuming { chat.localSendAccepted?() }
    }

    /// A first Send can arrive while the selected subscription is restoring its
    /// saved status or publishing its catalog. Keep only its intent here; create
    /// no chat message or provider request until the same account attempt is ready.
    private func queueSubscriptionReadySend(_ chat: NativeChatPaneStore, paneID: UUID) {
        let sendKey = ObjectIdentifier(chat)
        guard queuedChatSends[sendKey] == nil, let library = chatLibrary, let choices = chatModelChoices,
              let readiness = chatSubscriptionReadiness?(chat.selectedThreadID), readiness.isPending else { return }
        guard !chat.memoryToolsEnabled, chat.fileAssistance?.contextPresentation == nil else {
            chat.queuedSendMessage = "The model is connecting. Your draft is kept; send again when ready."
            return
        }
        let intent = QueuedChatSend(chat: chat)
        let threadID = chat.selectedThreadID, key = chatAccessKey(for: chat)
        let generation = chat.selectionGeneration, revision = chat.draftRevision, rawText = chat.draft
        let attachments = chat.composerAttachments, context = chat.projectChatContext, skillPicks = chat.skillPicks
        let choice = choices.choice(for: key), choiceRevision = choices.choices(for: key)?.revision
        let provider = choices.provider(for: key)
        let codexConnection = provider == .codex ? choices.effectiveCodexConnection(for: key) : nil
        let selectedProject = selectedChatProject
        let project = chatAgentProject(for: chat), selection = project?.selection
        let chatProject = threadID.flatMap { library.thread(id: $0)?.project }
        let access = agentAccess(for: chat), authorityIsCurrent = access.captureSendAuthority()
        let extensionStore = chat.extensions, extensionRevision = chat.extensions?.revisions
        let mode = chatApprovalMode(for: key), bindingRevision = chatConfigurationRevision
        let sourceIsCurrent: @MainActor () -> Bool = { [weak self, weak chat, weak library, weak project] in
            guard let self, let chat, let library, let current = self.chatSubscriptionReadiness?(threadID),
                  let currentChoice = choices.choice(for: key) else { return false }
            let ownsVisibleDraft = self.chatStoreStorage[paneID] === chat &&
                self.layout.focusedPaneID == paneID && self.isPaneVisible(paneID)
            let ownsChatSend = threadID.map { id in
                self.layout.panes.contains { $0.id == paneID && $0.kind == .chat } &&
                    (self.chatStoreStorage[paneID] === chat || library.sendPreparationPresentation(threadID: id) === chat)
            } ?? ownsVisibleDraft
            return !self.isClosed && !self.isInputFrozen && !self.isCommittingLoss &&
                !self.isStoppingAgentRuns && !library.isStoppingAgentRuns &&
                self.chatLibrary === library && ownsChatSend &&
                self.chatAccessKey(for: chat) == key && chat.selectedThreadID == threadID &&
                chat.selectionGeneration == generation && chat.draftRevision == revision &&
                chat.draft.utf8.elementsEqual(rawText.utf8) && chat.composerAttachments == attachments && chat.skillPicks == skillPicks &&
                chat.projectChatContext.items == context.items && chat.projectChatContext.selection == context.selection &&
                (threadID != nil || self.selectedChatProject == selectedProject) &&
                self.chatAgentProject(for: chat) === project && project?.selection == selection &&
                threadID.flatMap { library.thread(id: $0)?.project } == chatProject &&
                self.agentAccess(for: chat) === access && authorityIsCurrent() &&
                self.lostChatProjectAccess(for: chat) == nil &&
                self.chatApprovalMode(for: key) == mode && self.browsers.agentSession == nil &&
                !chat.memoryToolsEnabled && chat.fileAssistance?.contextPresentation == nil &&
                chat.extensions === extensionStore && chat.extensions?.revisions == extensionRevision &&
                self.chatConfigurationRevision == bindingRevision &&
                current.owner == readiness.owner && current.generation == readiness.generation &&
                choices.choices(for: key)?.revision == choiceRevision &&
                choices.provider(for: key) == provider &&
                currentChoice.modelID == choice?.modelID &&
                currentChoice.reasoningEffort == choice?.reasoningEffort &&
                currentChoice.manualContextLimit == choice?.manualContextLimit &&
                currentChoice.maximumTurnOutputTokens == choice?.maximumTurnOutputTokens &&
                (provider != .codex || choices.effectiveCodexConnection(for: key) == codexConnection)
        }
        queuedChatSends[sendKey] = intent
        chat.queuedSendMessage = "Connecting… Your draft is kept and will send when this model is ready."
        chat.beginConnectionWait { [weak intent, weak chat] in
            intent?.invalidation.cancel()
            intent?.task?.cancel()
            chat?.queuedSendMessage = "You canceled the queued Send. Your draft is kept."
        }
        intent.task = Task { [weak self, weak chat, weak library] in
            defer {
                if self?.queuedChatSends[sendKey]?.id == intent.id { self?.queuedChatSends[sendKey] = nil }
                chat?.finishConnectionWait(threadID: threadID)
            }
            guard let self, let chat, let library else { return }
            let deadline = ContinuousClock.now.advanced(by: .seconds(185))
            while self.queuedChatSends[sendKey]?.id == intent.id {
                guard !Task.isCancelled, !intent.invalidation.isCancelled else { return }
                guard sourceIsCurrent() else {
                    if chat.selectedThreadID == threadID && chat.selectionGeneration == generation {
                        chat.queuedSendMessage = "Queued Send canceled because its draft, chat, model, or access changed. Your draft is kept."
                    }
                    return
                }
                guard let current = self.chatSubscriptionReadiness?(threadID) else { return }
                if !current.isPending {
                    self.queuedChatSends[sendKey] = nil
                    chat.endConnectionWait()
                    guard current.isReady else {
                        chat.queuedSendMessage = "The subscription connection is unavailable. Your draft is kept; send again after connecting."
                        return
                    }
                    if threadID != nil {
                        guard chat.canSend, (try? self.currentChatConfiguration(for: chat)) != nil else {
                            chat.queuedSendMessage = "The model or project is unavailable. Your draft is kept; nothing was sent."
                            return
                        }
                        chat.queuedSendMessage = nil
                        _ = chat.send()
                        return
                    }
                    guard self.canSubmitChat(from: paneID) else {
                        chat.queuedSendMessage = self.chatSendUnavailableReason(from: paneID)
                            ?? "The model is unavailable. Your draft is kept; nothing was sent."
                        return
                    }
                    let configuration: NativeModelConfiguration
                    do { configuration = try self.currentChatConfiguration(paneID: paneID) }
                    catch {
                        chat.queuedSendMessage = "The model connection is unavailable. Your draft is kept; nothing was sent."
                        return
                    }
                    chat.queuedSendMessage = nil
                    self.sendChat(from: paneID, expectedConfiguration: configuration,
                                  readinessIsCurrent: sourceIsCurrent, resuming: true)
                    return
                }
                guard ContinuousClock.now < deadline else {
                    chat.queuedSendMessage = "Connecting is taking longer. Your draft is kept; send again when ready."
                    return
                }
                do { try await Task.sleep(for: .milliseconds(50)) }
                catch { return }
            }
        }
    }

    /// Retain an explicit Send or Retry until known cleanup settles. Stop All,
    /// input changes and authority changes cancel either intent.
    /// No durable prompt or provider request exists until all captured inputs
    /// still match and ordinary Send admission succeeds on the main actor.
    private func queueChatSend(_ chat: NativeChatPaneStore, paneID: UUID, retry: Bool = false,
                               replyID: UUID? = nil, precedingExecutionID: String? = nil) {
        let sendKey = ObjectIdentifier(chat)
        guard queuedChatSends[sendKey] == nil, let library = chatLibrary,
              let threadID = chat.selectedThreadID, let key = chatAccessKey(for: paneID) else { return }
        let configuration: NativeModelConfiguration
        do { configuration = try currentChatConfiguration(paneID: paneID) }
        catch {
            chat.queuedSendMessage = "The model connection is unavailable. Your draft is kept; nothing was queued."
            return
        }
        let retryPromptID = retry ? chat.retryPromptID(replyID: replyID) : nil
        guard !retry || retryPromptID != nil else { return }
        let intent = QueuedChatSend(chat: chat, precedingExecutionID: precedingExecutionID)
        let generation = chat.selectionGeneration, revision = chat.draftRevision, rawText = chat.draft
        let attachments = chat.composerAttachments, skillPicks = chat.skillPicks
        let context = chat.projectChatContext
        let project = chatAgentProject(for: chat), selection = project?.selection
        let chatProject = library.thread(id: threadID)?.project
        let access = agentAccess(for: paneID), authorityIsCurrent = agentAccess(for: paneID).captureSendAuthority()
        let extensionStore = chat.extensions, extensionRevision = chat.extensions?.revisions
        let mode = chatApprovalMode(for: key)
        let sourceIsCurrent: @MainActor () -> Bool = { [weak self, weak chat, weak library, weak project] in
            guard let self, let chat, let library else { return false }
            return !self.isClosed && !self.isInputFrozen && !self.isCommittingLoss &&
                !self.isStoppingAgentRuns && !library.isStoppingAgentRuns &&
                self.chatLibrary === library && self.chatStoreStorage[paneID] === chat &&
                self.layout.focusedPaneID == paneID && self.isPaneVisible(paneID) &&
                self.chatAccessKey(for: paneID) == key && chat.selectedThreadID == threadID &&
                chat.selectionGeneration == generation && chat.draftRevision == revision &&
                (!retry || chat.retryPromptID(replyID: replyID) == retryPromptID) &&
                chat.draft.utf8.elementsEqual(rawText.utf8) && chat.composerAttachments == attachments && chat.skillPicks == skillPicks &&
                chat.projectChatContext.items == context.items && chat.projectChatContext.selection == context.selection &&
                !chat.memoryToolsEnabled && chat.fileAssistance?.contextPresentation == nil &&
                self.chatAgentProject(for: chat) === project && project?.selection == selection &&
                library.thread(id: threadID)?.project == chatProject &&
                self.agentAccess(for: paneID) === access && authorityIsCurrent() &&
                self.chatApprovalMode(for: key) == mode && self.browsers.agentSession == nil &&
                chat.extensions === extensionStore && chat.extensions?.revisions == extensionRevision &&
                (try? self.currentChatConfiguration(paneID: paneID)) == configuration
        }
        // Observe input identities directly: terminal persistence is expected to
        // change the thread, so observing the entire library would cancel a valid
        // Stop follow-up. Unique draft/grant generations catch edit-and-restore.
        let invalidation = intent.invalidation
        withObservationTracking {
            _ = chat.draftRevision; _ = chat.composerAttachments; _ = chat.skillPicks; _ = chat.selectedThreadID
            _ = chat.selectionGeneration; _ = chat.projectChatContext; _ = chat.memoryToolsEnabled
            _ = chat.fileAssistance?.contextPresentation; _ = chat.extensions?.revisions
            _ = self.chatStoreStorage; _ = self.chatLibrary; _ = self.layout; _ = self.destination
            _ = self.chatAgentProject(for: chatProject); _ = project?.selection; _ = self.isClosed; _ = self.isInputFrozen
            _ = self.isCommittingLoss; _ = self.isStoppingAgentRuns; _ = library.isStoppingAgentRuns
            _ = self.chatConfigurationRevision
            _ = self.chatModelChoices?.choices(for: key); _ = self.chatApprovalMode(for: key)
            _ = access.approvalMode; _ = self.browsers.agentSession
        } onChange: { invalidation.cancel() }
        queuedChatSends[sendKey] = intent
        let queuedMessage: String
        if retry {
            queuedMessage = "Retry queued — retrying in this chat once cleanup finishes."
        } else if precedingExecutionID != nil {
            queuedMessage = "Queued — sends after this reply finishes."
        } else {
            queuedMessage = "Queued — sending once this turn finishes cleanup. Edit the draft to cancel."
        }
        let draftSession = retry ? nil : presentationSession
        if draftSession != nil { recordPresentation() }
        chat.queuedSendMessage = draftSession == nil ? queuedMessage : "Saving this message before sending…"
        intent.task = Task { [weak self, weak chat, weak library] in
            guard let self, let chat, let library else { return }
            defer {
                if self.queuedChatSends[sendKey]?.id == intent.id { self.queuedChatSends[sendKey] = nil }
            }
            let draftSaved = await draftSession?.flush() ?? true
            while self.queuedChatSends[sendKey]?.id == intent.id {
                guard !Task.isCancelled, !intent.invalidation.isCancelled, sourceIsCurrent() else {
                    chat.queuedSendMessage = chat.selectedThreadID == threadID && chat.selectionGeneration == generation
                        ? "Queued Send canceled because its draft, chat, or access changed. Your draft is kept." : nil
                    return
                }
                guard draftSaved else {
                    chat.queuedSendMessage = "The queued message couldn’t be saved. Your draft is kept; nothing was sent."
                    return
                }
                if chat.queuedSendMessage != queuedMessage { chat.queuedSendMessage = queuedMessage }
                let precedingStatus = precedingExecutionID.flatMap { executionID in
                    library.thread(id: threadID)?.executions.last(where: { $0.executionID == executionID })?.status
                }
                if precedingExecutionID != nil, precedingStatus != .complete, precedingStatus != .running {
                    chat.queuedSendMessage = "The reply did not finish. Your follow-up is kept as a draft."
                    return
                }
                let precedingReplyFinished = precedingExecutionID == nil || precedingStatus == .complete
                let canDispatch = retry ? (!chat.isRunning && library.canStartRun(threadID: threadID)) : chat.canSend
                if precedingReplyFinished && canDispatch {
                    // Remove the reservation before synchronous admission. A
                    // second click cannot consume it or publish another prompt.
                    self.queuedChatSends[sendKey] = nil
                    chat.queuedSendMessage = nil
                    if retry {
                        guard self.canRetryFocusedChat, chat.projectSendBlock() == nil else { return }
                        if let replyID {
                            chat.requestRetry(replyID: replyID, threadID: threadID, generation: generation)
                        } else {
                            chat.requestRetry()
                        }
                        return
                    }
                    guard self.canSubmitChat(from: paneID) else {
                        chat.queuedSendMessage = self.chatSendUnavailableReason(from: paneID)
                            ?? "Queued Send canceled. Your draft is kept."
                        return
                    }
                    _ = chat.send()
                    return
                }
                guard library.canMutate, library.runtimeCleanupState(threadID: threadID) != .ownershipUnknown,
                      chat.errorMessage != NativeChatLibraryServiceError.terminalPersistenceFailed.localizedDescription else {
                    chat.queuedSendMessage = "Cleanup could not be confirmed. Your draft is kept; nothing was sent."
                    return
                }
                do { try await Task.sleep(for: .milliseconds(20)) }
                catch { return }
            }
        }
    }

    func hasQueuedFollowup(_ chat: NativeChatPaneStore) -> Bool {
        queuedChatSends[ObjectIdentifier(chat)]?.precedingExecutionID != nil
    }

    func cancelQueuedFollowup(_ chat: NativeChatPaneStore) {
        let key = ObjectIdentifier(chat)
        guard let intent = queuedChatSends[key], intent.precedingExecutionID != nil else { return }
        queuedChatSends[key] = nil
        intent.invalidation.cancel()
        intent.task?.cancel()
        chat.queuedSendMessage = nil
    }

    func stopChat(_ chat: NativeChatPaneStore) {
        guard chatStoreStorage[chat.paneID] === chat, isPaneVisible(chat.paneID) else { return }
        cancelQueuedFollowup(chat)
        chat.cancel()
    }

    func stopFocusedChat() {
        guard canStopFocusedChat, let chat = chatStoreStorage[layout.focusedPaneID] else { return }
        stopChat(chat)
    }

    func retryFocusedChat() {
        guard canRetryFocusedChat, let chat = chatStoreStorage[layout.focusedPaneID] else { return }
        chat.requestRetry()
    }

    func createChat(in requestedPaneID: UUID? = nil, picking skill: NativeSkill? = nil) {
        isRavenSelected = false
        guard canCreateChat, let library = chatLibrary else { return }
        let target: NativeChatPaneStore
        if let requestedPaneID {
            // An in-pane action belongs to its visible originating pane, even
            // when another composer still owns keyboard focus. Never fall back
            // to a different pane after a stale/hidden/non-chat request.
            guard isPaneVisible(requestedPaneID),
                  let requested = chatStore(for: requestedPaneID) else { return }
            target = requested
        } else {
            guard let focused = chatTarget() else { return }
            target = focused
        }
        let errorScope = chatActionScope
        let paneID = target.paneID
        let project = requestedPaneID == nil ? nil : selectedChatProject
        let previousThreadID = target.selectedThreadID
        let previousDraftRevision = target.draftRevision
        let previousAttachments = target.composerAttachments
        let previousFocus = layout.focusedPaneID
        let previousDestination = destination
        if let current = target.selectedThreadID, ownedNewEmptyChatIDs.contains(current),
           library.thread(id: current)?.project == project,
           library.isUntouchedEmptyChat(threadID: current),
           target.draft.isEmpty, target.composerAttachments.isEmpty {
            if let skill { target.pick(skill) }
            focus(paneID)
            return
        }
        guard creatingChatPanes.insert(paneID).inserted else { return }
        Task { [weak self, weak target, library] in
            defer { self?.creatingChatPanes.remove(paneID) }
            guard let self, let target else { return }
            do {
                let thread = try await library.createThread(project: project,
                    initializeSelection: self.newChatSelection(library, sourceThreadID: previousThreadID))
                guard !self.isClosed, self.chatLibrary === library,
                      self.chatStoreStorage[paneID] === target,
                      self.layout.focusedPaneID == previousFocus,
                      self.destination == previousDestination,
                      target.selectedThreadID == previousThreadID,
                      target.draftRevision == previousDraftRevision,
                      target.composerAttachments == previousAttachments else {
                    try? await library.cleanupAbandonedEmptyChat(threadID: thread.id)
                    return
                }
                self.ownedNewEmptyChatIDs.insert(thread.id)
                self.selectChatPresentation(target, threadID: thread.id)
                if let skill { target.pick(skill) }
                self.focus(paneID)
            } catch { self.reportChatActionError(Self.chatMessage(error), scope: errorScope) }
        }
    }

    /// A removed Project's chat can only be read, so its pane goes on to a new
    /// chat. Text not sent yet stays with the old chat and returns with it.
    func leaveChats(of project: NativeChatProjectReference) async {
        guard !isClosed, let library = chatLibrary else { return }
        let errorScope = chatActionScope
        for (paneID, target) in chatStoreStorage {
            guard let previousThreadID = target.selectedThreadID,
                  library.thread(id: previousThreadID)?.project?.key == project.key,
                  creatingChatPanes.insert(paneID).inserted else { continue }
            defer { creatingChatPanes.remove(paneID) }
            do {
                let thread = try await library.createThread(
                    initializeSelection: newChatSelection(library, sourceThreadID: previousThreadID))
                guard !isClosed, chatLibrary === library, chatStoreStorage[paneID] === target,
                      target.selectedThreadID == previousThreadID else {
                    try? await library.cleanupAbandonedEmptyChat(threadID: thread.id)
                    continue
                }
                ownedNewEmptyChatIDs.insert(thread.id)
                selectChatPresentation(target, threadID: thread.id)
            } catch { reportChatActionError(Self.chatMessage(error), scope: errorScope) }
        }
    }

    /// A project row supplies the chat's association; selecting the new thread
    /// then uses the ordinary remembered-project restoration/reconnect path.
    func createChat(in project: NativeChatProjectReference) {
        isRavenSelected = false
        guard canCreateChat, let library = chatLibrary, let target = chatTarget() else { return }
        let errorScope = chatActionScope
        let paneID = target.paneID
        let previousThreadID = target.selectedThreadID
        if let current = previousThreadID, ownedNewEmptyChatIDs.contains(current),
           library.thread(id: current)?.project == project,
           library.isUntouchedEmptyChat(threadID: current),
           target.draft.isEmpty, target.composerAttachments.isEmpty { return }
        guard creatingChatPanes.insert(paneID).inserted else { return }
        Task { [weak self, weak target, library] in
            defer { self?.creatingChatPanes.remove(paneID) }
            guard let self, let target else { return }
            do {
                let thread = try await library.createThread(project: project,
                    initializeSelection: self.newChatSelection(library, sourceThreadID: previousThreadID))
                guard !self.isClosed, self.chatStoreStorage[paneID] === target,
                      self.layout.focusedPaneID == paneID, self.destination == .chat,
                      target.selectedThreadID == previousThreadID else {
                    try? await library.cleanupAbandonedEmptyChat(threadID: thread.id)
                    return
                }
                self.ownedNewEmptyChatIDs.insert(thread.id)
                self.selectChat(threadID: thread.id)
            } catch { self.reportChatActionError(Self.chatMessage(error), scope: errorScope) }
        }
    }

    /// Opens a fresh Local Worker tab with an exact copy of this visible Chat
    /// draft. The original chat text remains available: delegation never sends
    /// or removes a message. A fresh pane prevents overwriting an unfinished
    /// draft in an existing task form.
    func beginLocalWorkerTask(from paneID: UUID, brief: String) {
        guard !brief.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !isClosed, !isInputFrozen, !quickOpen.isPresented,
              chatStore(for: paneID) != nil,
              isPaneVisible(paneID), layout.focusedPaneID == paneID,
              admitWorkPanelChange(reportingFailure: true) else { return }
        do {
            let pane = try layout.add(.localWorker)
            ensureEditorPanes()
            ensureChatPanes()
            ensureBrowserPanes()
            pendingLocalWorkerDraftLaunch = LocalWorkerDraftLaunch(targetPaneID: pane.id, brief: brief)
            destination = .code
            keyboardFocusRequest = PaneFocusRequest(paneID: pane.id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func consumeLocalWorkerDraftLaunch(for paneID: UUID) -> LocalWorkerDraftLaunch? {
        guard let launch = pendingLocalWorkerDraftLaunch, launch.targetPaneID == paneID else { return nil }
        pendingLocalWorkerDraftLaunch = nil
        return launch
    }

    func selectChat(threadID: UUID, preservingFocus expectedFocus: UUID? = nil) {
        isRavenSelected = false
        if let rename = pendingChatRename { cancelChatRename(rename.id) }
        guard canUseChatLibrary, !hasPendingConfirmation,
              let library = chatLibrary, !library.isDeletingThread(threadID),
              let thread = library.thread(id: threadID) else { return }
        let proposedTarget: NativeChatPaneStore?
        if let expectedFocus {
            guard layout.focusedPaneID == expectedFocus else { return }
            proposedTarget = chatStoreStorage[layout.workPanel.primaryPaneID]
        } else { proposedTarget = chatTarget() }
        guard let target = proposedTarget else { return }
        guard expectedFocus == nil || target.selectedThreadID == threadID else { return }
        let reference = thread.project
        let priorProjectSelection = projects?.selection
        let preservesRunningProject = shouldKeepProjectForRunningChat(whenOpening: reference)
        let usesConcurrentProject = reference.map { concurrentChatProjects[$0.key] != nil } ?? false
        if !preservesRunningProject, !usesConcurrentProject, let reference, reference.key != selectedChatProject?.key,
           let owner = projects, !owner.canChooseFolder, !owner.isRestoringProject {
            return
        }
        // A removed Project has no folder access to restore; its archived chats stay readable.
        let isRemovedProject = reference.map { library.sidebarOrder.order.removed[$0.key] != nil } ?? false
        if preservesRunningProject || usesConcurrentProject || isRemovedProject ||
            (projects?.isRestoringProject != true &&
             (reference == nil || reference?.key == selectedChatProject?.key)) {
            chatSelectionIntentID = nil
            chatSelectionTask?.cancel()
            chatSelectionTask = nil
            if preservesRunningProject, let reference { beginConcurrentChatProject(reference) }
            selectChatPresentation(target, threadID: threadID)
            if expectedFocus == nil { focus(target.paneID) }
            return
        }
        guard projects != nil else {
            chatSelectionIntentID = nil
            chatSelectionTask?.cancel()
            chatSelectionTask = nil
            selectChatPresentation(target, threadID: threadID)
            if expectedFocus == nil { focus(target.paneID) }
            return
        }
        let intentID = UUID()
        chatSelectionIntentID = intentID
        chatSelectionTask?.cancel()
        chatSelectionTask = Task { [weak self, weak target, weak owner = projects] in
            guard let self, let target, let owner else { return }
            defer {
                if self.chatSelectionIntentID == intentID {
                    self.chatSelectionIntentID = nil
                    self.chatSelectionTask = nil
                }
            }
            await owner.cancelProjectRestoration()
            guard self.chatSelectionIsCurrent(intentID, threadID: threadID, reference: reference,
                    target: target, owner: owner, expectedFocus: expectedFocus) else { return }
            if let reference, reference.key != self.selectedChatProject?.key,
               !self.shouldKeepProjectForRunningChat(whenOpening: reference) {
                // A Save or another project operation may have started while
                // this intent waited for an earlier restoration to drain.
                guard owner.canChooseFolder else { return }
                if expectedFocus != nil, owner.selection != priorProjectSelection { return }
                _ = await owner.restoreProject(reference)
            }
            guard self.chatSelectionIsCurrent(intentID, threadID: threadID, reference: reference,
                    target: target, owner: owner, expectedFocus: expectedFocus) else { return }
            self.selectChatPresentation(target, threadID: threadID)
            if expectedFocus == nil { self.focus(target.paneID) }
        }
    }

    /// Switching the transcript must not act as explicit revocation of the
    /// current project's window ownership. A mismatched chat has no native
    /// project tools until its own folder is opened.
    private func shouldKeepProjectForRunningChat(whenOpening target: NativeChatProjectReference?) -> Bool {
        guard let target, let current = selectedChatProject, target.key != current.key else { return false }
        return chatRunPresentations.contains { chat in
            guard chat.threadProject == nil || chat.threadProject?.key == current.key else { return false }
            if chat.isPreparingChatSend { return true }
            switch chat.state {
            case .preparing, .running, .cancelling: return true
            default: return false
            }
        }
    }

    private func selectChatPresentation(_ target: NativeChatPaneStore, threadID: UUID) {
        let id = target.paneID
        guard chatStoreStorage[id] === target else { return }
        guard target.selectedThreadID != threadID else { target.select(threadID: threadID); return }
        let previousThreadID = target.selectedThreadID
        if let previousThreadID {
            if target.composerAttachments.isEmpty { composerAttachmentsByThread.removeValue(forKey: previousThreadID) }
            else { composerAttachmentsByThread[previousThreadID] = target.composerAttachments }
        }
        let pending = chatLibrary?.sendPreparationPresentation(threadID: threadID)
        let resumable = pending?.paneID == id ? pending : nil
        let detached = target.detachSendPreparationPresentation() ||
            target.detachRunningPresentation(preservingWorkspaceAuthority: true)
        guard detached || resumable != nil else {
            target.select(threadID: threadID)
            if let previousThreadID { cleanupLeftEmptyChat(previousThreadID) }
            return
        }
        rememberComposer(paneID: id)
        chatStoreStorage.removeValue(forKey: id)
        composerTargets.removeValue(forKey: id)
        var visibleDrafts = draftStorage
        visibleDrafts.removeValue(forKey: id)
        replaceDraftStorage(visibleDrafts)
        if !detached { target.retire() }
        if let resumable {
            resumable.resumeSendPreparationPresentation()
            chatStoreStorage[id] = resumable
            chatSelectionDidChange(paneID: id)
        } else {
            initialChatSelections[id] = .restored(threadID)
            ensureChatPanes()
            chatStoreStorage[id]?.preserveComposerPreferences(from: target)
        }
        if let previousThreadID { cleanupLeftEmptyChat(previousThreadID) }
    }

    var protectedEmptyChatThreadIDs: Set<UUID> {
        Set(composerDrafts.compactMap(\.threadID))
            .union(composerAttachmentsByThread.keys)
            .union(chatStoreStorage.values.compactMap(\.selectedThreadID))
            .union(queuedChatSends.values.compactMap { $0.chat?.selectedThreadID })
            .union(chatDraftStartTasks.keys.compactMap { chatStoreStorage[$0]?.selectedThreadID })
    }

    private func cleanupLeftEmptyChat(_ threadID: UUID) {
        guard ownedNewEmptyChatIDs.contains(threadID),
              let library = chatLibrary, library.isUntouchedEmptyChat(threadID: threadID) else { return }
        let protected: Set<UUID>
        if let presentationSession {
            guard let saved = presentationSession.protectedChatThreadIDsForCleanup else { return }
            protected = saved
        } else { protected = [] }
        Task { [weak self, library] in
            try? await library.cleanupAbandonedEmptyChat(threadID: threadID,
                protectedThreadIDs: protected)
            if library.thread(id: threadID) == nil { self?.ownedNewEmptyChatIDs.remove(threadID) }
        }
    }

    private func restoreSelectedChatProjectIfNeeded() {
        if let sceneProjectSelection {
            guard case let .remembered(grantID, reference) = sceneProjectSelection,
                  !didAttemptSceneProjectRestore, let owner = projects, owner.canChooseFolder,
                  owner.selection == nil, !isClosed, !isInputFrozen else { return }
            didAttemptSceneProjectRestore = true
            chatSelectionTask = Task { [weak self, weak owner] in
                guard let self, let owner, self.projects === owner, owner.selection == nil,
                      owner.canChooseFolder, !Task.isCancelled, !self.isClosed,
                      !self.isInputFrozen, !self.hasPendingConfirmation else { return }
                _ = await owner.restoreProject(reference, grantID: grantID)
            }
            return
        }
        let focused = focusedChatThreadID
        let primary = presentationSession?.initialPresentation == nil ? nil :
            chatStoreStorage[layout.workPanel.primaryPaneID]?.selectedThreadID
        guard let threadID = focused ?? primary,
              let reference = chatLibrary?.thread(id: threadID)?.project,
              reference.key != selectedChatProject?.key else { return }
        selectChat(threadID: threadID, preservingFocus: focused == nil ? layout.focusedPaneID : nil)
    }

    private func chatSelectionIsCurrent(_ intentID: UUID, threadID: UUID,
                                        reference: NativeChatProjectReference?,
                                        target: NativeChatPaneStore,
                                        owner: ProjectWindowStore, expectedFocus: UUID? = nil) -> Bool {
        !Task.isCancelled && !isClosed && !isInputFrozen && !hasPendingConfirmation &&
        chatSelectionIntentID == intentID && projects === owner &&
        (expectedFocus == nil ? chatTarget() : chatStoreStorage[layout.workPanel.primaryPaneID]) === target &&
        chatLibrary?.thread(id: threadID)?.project == reference &&
        (expectedFocus == nil || (layout.focusedPaneID == expectedFocus && target.selectedThreadID == threadID))
    }

    var focusedChatIsPinned: Bool {
        focusedChatThreadID.map { chatLibrary?.pinnedChatIDs.contains($0) == true } ?? false
    }

    var focusedChatIsArchived: Bool {
        focusedChatThreadID.map { chatLibrary?.archivedChatIDs.contains($0) == true } ?? false
    }

    var canChangeFocusedChatListFlags: Bool {
        guard canManageFocusedChat, let threadID = focusedChatThreadID,
              let chatLibrary, chatLibrary.usesFolderStorage else { return false }
        return chatLibrary.canChangeListFlags(threadID: threadID)
    }

    var canShowArchivedChats: Bool {
        canUseChatLibrary && chatLibrary?.usesFolderStorage == true && !hasPendingConfirmation
    }

    struct RecentChatArchive: Identifiable {
        let id = UUID()
        let threadID: UUID
        let revision: UInt64
        let libraryIdentity: ObjectIdentifier
    }

    private(set) var recentChatArchive: RecentChatArchive?
    @ObservationIgnored private var chatArchiveActionID = UUID()

    var canUndoRecentlyArchivedChat: Bool {
        guard let archive = recentChatArchive, let library = chatLibrary,
              ObjectIdentifier(library) == archive.libraryIdentity,
              canUseChatLibrary, !hasPendingConfirmation,
              library.archivedChatIDs.contains(archive.threadID),
              library.thread(id: archive.threadID)?.revision == archive.revision else { return false }
        return library.canChangeListFlags(threadID: archive.threadID)
    }

    func undoRecentlyArchivedChat(_ archiveID: UUID) {
        guard let archive = recentChatArchive, archive.id == archiveID,
              canUndoRecentlyArchivedChat else { return }
        setChatListFlag(.archived, value: false, threadID: archive.threadID, undoArchive: archive)
    }

    func toggleFocusedChatListFlag(_ flag: NativeChatListFlag) {
        guard canChangeFocusedChatListFlags, let threadID = focusedChatThreadID else { return }
        switch flag {
        case .pinned:
            guard !focusedChatIsArchived else { return }
            setChatListFlag(.pinned, value: !focusedChatIsPinned, threadID: threadID)
        case .archived:
            setChatListFlag(.archived, value: !focusedChatIsArchived, threadID: threadID)
        }
    }

    func toggleArchivedChats() {
        guard canShowArchivedChats else { return }
        showsArchivedChats.toggle()
    }

    func setChatListFlag(_ flag: NativeChatListFlag, value: Bool, threadID: UUID) {
        setChatListFlag(flag, value: value, threadID: threadID, undoArchive: nil)
    }

    private func setChatListFlag(_ flag: NativeChatListFlag, value: Bool, threadID: UUID,
                                 undoArchive: RecentChatArchive?) {
        guard canUseChatLibrary, !hasPendingConfirmation, let library = chatLibrary,
              library.canChangeListFlags(threadID: threadID),
              let thread = library.thread(id: threadID) else { return }
        if let undoArchive {
            guard ObjectIdentifier(library) == undoArchive.libraryIdentity,
                  thread.id == undoArchive.threadID, thread.revision == undoArchive.revision else { return }
        }
        let errorScope = chatActionScope
        let wasShowingArchived = showsArchivedChats
        let focusedAtStart = focusedChatThreadID
        let changingArchive: Bool
        switch flag {
        case .archived: changingArchive = true
        case .pinned: changingArchive = false
        }
        if changingArchive {
            recentChatArchive = nil
            chatArchiveActionID = UUID()
        }
        let archiveActionID = chatArchiveActionID
        Task { [weak self] in
            do {
                try await library.setListFlag(threadID: threadID, revision: thread.revision, flag: flag, value: value)
                guard let self, self.chatLibrary === library, self.canUseChatLibrary else { return }
                self.clearChatActionError(scope: errorScope)
                self.reconcileChatSelection()
                if changingArchive {
                    if value, self.chatArchiveActionID == archiveActionID,
                       let saved = library.thread(id: threadID), library.archivedChatIDs.contains(threadID) {
                        self.recentChatArchive = RecentChatArchive(threadID: threadID,
                            revision: saved.revision, libraryIdentity: ObjectIdentifier(library))
                    } else if !value, wasShowingArchived && self.showsArchivedChats &&
                                self.focusedChatThreadID == focusedAtStart {
                        self.showsArchivedChats = false
                        self.chatSearchQuery = ""
                        self.selectChat(threadID: threadID)
                    }
                }
            } catch {
                if let self, self.chatLibrary === library {
                    if let undoArchive, self.chatArchiveActionID == archiveActionID,
                       library.archivedChatIDs.contains(undoArchive.threadID),
                       library.thread(id: undoArchive.threadID)?.revision == undoArchive.revision {
                        self.recentChatArchive = undoArchive
                    }
                    self.reportChatActionError(Self.chatMessage(error), scope: errorScope)
                }
            }
        }
    }

    func canBranchFromMessage(paneID: UUID, allowNewTabCover: Bool = false) -> Bool {
        guard canUseChatLibrary, canInteractWithWorkPanel,
              (isPaneVisible(paneID) || (allowNewTabCover && isNewTabPagePresented && layout.focusedPaneID == paneID)),
              chatModelChoices?.isLoaded != false, let library = chatLibrary, library.usesFolderStorage,
              let chat = chatStore(for: paneID), !chat.isRunning, !chat.hasPendingBranchConfirmation,
              let threadID = chat.selectedThreadID else { return false }
        return library.canChangeListFlags(threadID: threadID)
    }

    func branchFromMessage(paneID: UUID, threadID: UUID, selectionGeneration: UInt64, messageID: UUID) {
        guard canBranchFromMessage(paneID: paneID), let library = chatLibrary,
              let source = library.thread(id: threadID), let chat = chatStore(for: paneID),
              chat.selectedThreadID == threadID, chat.selectionGeneration == selectionGeneration else { return }
        let errorScope = chatActionScope
        let owner = NativeChatBranchOperationOwner(operationID: UUID(), paneID: paneID, sourceThreadID: threadID,
            selectionGeneration: selectionGeneration, confirmationID: UUID())
        let focusedAtStart = layout.focusedPaneID
        let inheritAccess = prepareBranchProjectAccess(paneID: paneID)
        do {
            let initializeSelection: @MainActor (UUID) throws -> Void
            if let choices = chatModelChoices {
                try choices.initializeLibrary(library)
                initializeSelection = try choices.prepareBranch(from: .init(ownerID: library.ownerID, threadID: threadID),
                    allowDefault: true)
            } else {
                initializeSelection = { _ in }
            }
            _ = try library.startBranchOperation(owner: owner) { [weak self, weak chat, library] in
                guard let self, let chat, self.chatLibrary === library, self.chatStore(for: paneID) === chat,
                      chat.selectedThreadID == threadID, chat.selectionGeneration == selectionGeneration,
                      !self.isClosed, !self.isInputFrozen, !self.hasPendingConfirmation,
                      !chat.isRunning, !Task.isCancelled else { return }
                do {
                    let branch = try await library.commitMessageBranch(owner: owner, revision: source.revision,
                        messageID: messageID, initializeSelection: initializeSelection)
                    guard !self.isClosed, !self.isInputFrozen, !Task.isCancelled,
                          self.chatLibrary === library, !self.hasPendingConfirmation,
                          self.layout.focusedPaneID == focusedAtStart,
                          self.chatStore(for: paneID) === chat, chat.selectedThreadID == threadID,
                          chat.selectionGeneration == selectionGeneration else { return }
                    self.focus(paneID)
                    chat.select(threadID: branch.id, inheritingBranchAccess: true)
                    await inheritAccess(branch.id)
                } catch is CancellationError {
                    return
                } catch {
                    self.reportChatActionError(Self.chatMessage(error), scope: errorScope)
                }
            }
        } catch { reportChatActionError(Self.chatMessage(error), scope: errorScope) }
    }

    /// Capture the parent before branch storage suspends. Publish only into the
    /// committed, selected child, using fresh hosts for the same live root.
    func prepareBranchProjectAccess(paneID: UUID) -> @MainActor (UUID) async -> Void {
        guard let library = chatLibrary, let chat = chatStoreStorage[paneID],
              let sourceID = chat.selectedThreadID, let source = library.thread(id: sourceID),
              let reference = source.project, let owner = chatAgentProject(for: chat), let selection = owner.selection,
              owner.phase == .idle, library.ownerID == selection.profileID else { return { _ in } }
        let sourceKey = NativeChatModelSelectionKey(ownerID: library.ownerID, threadID: sourceID)
        let sourcePreference = chatApprovalPreferences.selection(for: sourceKey)
        let defaultMode = chatAccess.projectReads.approvalSettings.mode
        let sourceAccess = agentAccess(for: paneID)
        let mode = sourceAccess.isEnabled(for: selection) ? sourceAccess.approvalMode : chatApprovalMode(for: paneID)
        let scope = sourceAccess.branchAccess(for: selection, mode: mode)
        return { [weak self, weak library, weak owner, weak chat] childID in
            guard let self, let library, let owner, let chat, !Task.isCancelled,
                  !self.isClosed, !self.isInputFrozen, self.chatLibrary === library, self.chatAgentProject(for: chat) === owner,
                  owner.selection == selection, owner.phase == .idle, selection.agentAccessIsCurrent,
                  self.chatStoreStorage[paneID] === chat, chat.selectedThreadID == childID,
                  let child = library.thread(id: childID), child.lineage?.parentThreadID == sourceID,
                  child.project == reference,
                  self.chatApprovalPreferences.selection(for: sourceKey) == sourcePreference,
                  (sourcePreference != nil || self.chatAccess.projectReads.approvalSettings.mode == defaultMode),
                  scope?.isCurrent() != false else { return }
            let key = NativeChatModelSelectionKey(ownerID: library.ownerID, threadID: childID)
            self.chatApprovalPreferences.inheritBranchMode(mode, for: key)
            guard let scope, scope.projectKey == reference.key else { return }
            let access = self.chatAccess.session(for: key)
            let generation = chat.selectionGeneration
            await access.inheritBranchAccess(scope) { [weak self, weak owner, weak chat] in
                guard let self, let owner, let chat else { return false }
                return !self.isClosed && !self.isInputFrozen && self.chatLibrary === library &&
                    self.chatAgentProject(for: chat) === owner && owner.selection == selection && owner.phase == .idle &&
                    self.chatStoreStorage[paneID] === chat && chat.selectedThreadID == childID &&
                    chat.selectionGeneration == generation && self.chatAccessKey(for: paneID) == key
            }
        }
    }

    var displayedSideChatSource: UUID? {
        let focused = layout.focusedPaneID
        if chatStore(for: focused) != nil && (isPaneVisible(focused) || isNewTabPagePresented) {
            return focused
        }
        let primary = layout.workPanel.primaryPaneID
        return chatStore(for: primary) != nil && isPaneVisible(primary) ? primary : nil
    }

    func canOpenSideChat(from paneID: UUID) -> Bool {
        guard !isStoppingAgentRuns, sideChat == nil, sideChatOpenID == nil, retiredSideChatRun == nil,
              canUseChatLibrary, canInteractWithWorkPanel, !hasPendingConfirmation,
              isPaneVisible(paneID) || (isNewTabPagePresented && layout.focusedPaneID == paneID),
              chatModelChoices?.isLoaded != false, let library = chatLibrary, library.usesFolderStorage,
              let pane = chatStore(for: paneID), pane.folderThreadIsHydrated,
              !pane.isRunning, !pane.hasPendingBranchConfirmation else { return false }
        if let threadID = pane.selectedThreadID { return library.canStartRun(threadID: threadID) }
        return canCreateChat && chatDraftStartTasks[paneID] == nil
    }

    func sideChatConnectionNotice(for key: NativeChatModelSelectionKey) -> String? {
        let provider = chatModelChoices?.provider(for: key) ?? chatProvider.kind
        if let sideChatRouteNotice { return sideChatRouteNotice(key, provider) }
        return provider.isSubscription && subscriptionSideChatRoute == nil ? "Connect \(provider.displayName) in Settings." : nil
    }

    @discardableResult
    func openSideChat(from paneID: UUID) -> Task<Void, Never>? {
        guard canOpenSideChat(from: paneID), let library = chatLibrary, let parent = chatStore(for: paneID) else { return nil }
        let errorScope = chatActionScope
        let threadID = parent.selectedThreadID
        let source = threadID.flatMap { library.thread(id: $0) }
        guard threadID == nil || source != nil else { return nil }
        let identity = UUID(), generation = parent.selectionGeneration
        let key = NativeChatModelSelectionKey(ownerID: library.ownerID, threadID: identity, isVolatile: true)
        let parentKey = threadID.map { NativeChatModelSelectionKey(ownerID: library.ownerID, threadID: $0) }
        sideChatOpenID = identity
        let opening = Task { [weak self, weak parent, library] in
            guard let self else { return }
            defer {
                if self.sideChatOpenID == identity {
                    self.sideChatOpenID = nil
                    self.sideChatOpening = nil
                }
            }
            do {
                var seed: [NativeChatHistoryMessage] = []
                var boundary: UUID?
                if let source {
                    let capture = try await library.captureFolderContext(threadID: source.id, expectedRevision: source.revision,
                        maximumMessages: NativeRuntimeProtocolV1.maximumHistoryMessages,
                        maximumUTF8Bytes: NativeChatContextBudget.maximumUTF8Bytes, readOnly: true)
                    guard !capture.hasMore else { throw NativeChatContextPlanningError.contextTooLarge }
                    // The selected route applies its own budget when Side Chat sends.
                    let budget = NativeChatContextBudget.projectionMaximum
                    seed = try NativeChatContextAssembly.folderHistory(capture, prompt: "", budget: budget)
                    guard NativeChatContextBudgetPolicy.fits(history: seed, prompt: "", budget: budget) else {
                        throw NativeChatContextPlanningError.contextTooLarge
                    }
                    boundary = capture.messages.last?.id ?? capture.priorCheckpoint?.throughMessageID
                }
                guard let parent, self.chatLibrary === library, self.chatStore(for: paneID) === parent,
                      self.sideChatOpenID == identity, self.canUseChatLibrary, !self.hasPendingConfirmation,
                      self.isPaneVisible(paneID), parent.selectedThreadID == threadID,
                      parent.selectionGeneration == generation, !Task.isCancelled,
                      threadID.map({ library.canStartRun(threadID: $0) }) ?? self.canCreateChat else { return }
                self.chatModelChoices?.beginVolatileSelection(key, copying: parentKey)
                let localRuntime = self.makeChatRuntime()
                let sidePane = NativeChatPaneStore(paneID: identity, runtime: localRuntime, provider: self.chatProvider,
                    browserOpening: { [weak self] text, _ in
                        guard let self, let sidePane = self.sideChat?.pane, sidePane.paneID == identity else { return nil }
                        return self.browserOpening(from: sidePane, parent: paneID, text: text, existing: nil)
                    },
                    sideChatSeed: seed, sideChatRoute: { [weak self] in
                        guard let self, self.canUseChatLibrary, !self.hasPendingConfirmation,
                              self.sideChat?.pane.paneID == identity, self.chatLibrary === library,
                              self.isPaneVisible(paneID) else { throw NativeRuntimeError.cancelled }
                        let kind = self.chatModelChoices?.provider(for: key) ?? self.chatProvider.kind
                        if kind.isSubscription {
                            guard let route = try self.subscriptionSideChatRoute?(key),
                                  route.0.provider.kind == kind, route.0.subscriptionConnectionID != nil else {
                                throw NativeModelConnectionError.notConfigured
                            }
                            return route
                        }
#if FUSION_CHATSTORE_69E_QA_PROFILE
                        let selected = try self.currentChatConfiguration(paneID: paneID)
#else
                        let selected = try self.sideChatConfigurationForThread?(key) ??
                            (self.chatConfiguration?() ?? NativeModelConfiguration(provider: self.chatProvider))
#endif
                        guard NativeLocalProviderKind.localCases.contains(selected.provider.kind) else {
                            throw NativeModelConnectionError.notConfigured
                        }
                        return (selected, localRuntime)
                    })
                sidePane.standaloneRunHistory = library.agentRunHistory
                sidePane.standaloneModelUsage = library.modelUsage
                sidePane.standaloneModelUsageIsEnabled = { [weak self] in
                    guard let self, self.sideChat?.modelKey == key else { return false }
                    return !(self.chatModelChoices?.provider(for: key) ?? self.chatProvider.kind).isSubscription
                }
                sidePane.standaloneExtensions = library.extensions
                sidePane.sideExtensionProject = source?.project
                attachQuietNamedServerLimitRefresh(to: sidePane)
                self.sideChat = SideChat(parentPaneID: paneID, parentThreadID: threadID, selectionGeneration: generation,
                    revision: source?.revision, boundary: boundary, modelKey: key, pane: sidePane)
                self.sideChatOwnerScope = SideChatOwnerScope(library: ObjectIdentifier(library),
                    projectOwnerRevision: self.projectToolsOwnerRevision,
                    projectSelection: self.chatAgentProject(for: paneID)?.selection)
                self.clearChatActionError(scope: errorScope)
                self.failedSideChatKeepPaneID = nil
                self.sideChatFocusRequestID = UUID()
            } catch where Task.isCancelled {
                return
            } catch {
                if self.sideChatOpenID == identity, !self.isClosed {
                    self.reportChatActionError(Self.chatMessage(error), scope: errorScope)
                }
            }
        }
        sideChatOpening = opening
        return opening
    }

    struct SideChatDiscardConfirmation: Identifiable {
        let id = UUID()
        let paneID: UUID
        let revision: UInt64?
    }
    private(set) var pendingSideChatDiscard: SideChatDiscardConfirmation?
    var isConfirmingSideChatDiscard = false

    private func ownsSideChat(_ side: SideChat, scope: SideChatOwnerScope, checkingRevision: Bool = true,
                              allowingSelectionReturn: Bool = false) -> Bool {
        guard !isClosed, let library = chatLibrary, ObjectIdentifier(library) == scope.library,
              library.ownerID == side.modelKey.ownerID, projectToolsOwnerRevision == scope.projectOwnerRevision,
              chatAgentProject(for: side.parentPaneID)?.selection == scope.projectSelection,
              let parent = chatStore(for: side.parentPaneID), parent.selectedThreadID == side.parentThreadID,
              parent.selectionGeneration == side.selectionGeneration ||
                (allowingSelectionReturn && side.parentThreadID != nil) else { return false }
        guard let threadID = side.parentThreadID else { return true }
        guard let source = library.thread(id: threadID), source.project == side.pane.sideExtensionProject else { return false }
        return !checkingRevision || source.revision == side.revision
    }

    var canReopenLastSideChat: Bool {
        guard sideChat == nil, sideChatOpenID == nil, sideChatDrain == nil, retiredSideChatRun == nil,
              !sideChatKeeping, !isStoppingAgentRuns, canUseChatLibrary, canInteractWithWorkPanel,
              !hasPendingConfirmation, let kept = lastClosedSideChat,
              kept.side.pane.sideChatRuntimeOwner == nil,
              isPaneVisible(kept.side.parentPaneID) ||
                (isNewTabPagePresented && displayedSideChatSource == kept.side.parentPaneID) else { return false }
        return ownsSideChat(kept.side, scope: kept.scope, checkingRevision: false, allowingSelectionReturn: true)
    }

    func markSideChatKeepFailed(_ pane: NativeChatPaneStore) {
        guard sideChat?.pane === pane else { return }
        failedSideChatKeepPaneID = pane.paneID
    }

    @discardableResult func closeSideChatAfterKeeping() -> Task<Void, Never>? { closeSideChat() }

    /// User Close retains one in-memory pane. It never serializes Side Chat.
    @discardableResult func requestCloseSideChat() -> Task<Void, Never>? {
        guard !sideChatKeeping, !isInputFrozen, !isStoppingAgentRuns, let side = sideChat else { return nil }
        if let pending = pendingSideChatDiscard, pending.paneID == side.pane.paneID {
            isConfirmingSideChatDiscard = true
            return nil
        }
        guard !hasPendingConfirmation, nativeCompositionIsClear() else { return nil }
        if failedSideChatKeepPaneID == side.pane.paneID {
            pendingSideChatDiscard = .init(paneID: side.pane.paneID,
                revision: side.parentThreadID.flatMap { chatLibrary?.thread(id: $0)?.revision })
            isConfirmingSideChatDiscard = true
            return nil
        }
        // Retaining this in-memory conversation does not renew its captured Keep
        // revision. Metadata changes must not turn Close into a silent discard.
        guard let scope = sideChatOwnerScope,
              ownsSideChat(side, scope: scope, checkingRevision: false) else { return closeSideChat() }
        let previousKept = discardLastClosedSideChat()
        if let owner = chatModelChooserPresentation, owner.chatIdentity == ObjectIdentifier(side.pane) {
            retireChatModelChooserPresentation(owner.id)
        }
        sideChatHiddenWithWorkPanel = false
        setPanelSideChatPresented(false)
        lastClosedSideChat = (side, scope)
        sideChat = nil
        sideChatOwnerScope = nil
        sideChatFocusRequestID = nil
        side.pane.cancelSideChatRetainingPartialResponse()
        let child = side.pane.drain()
        trackClosedSideChatRun(side.pane.sideChatRuntimeOwner)
        let previous = sideChatDrain?.task, id = UUID()
        let task = Task { [weak self] in
            await previous?.value
            await previousKept?.value
            await child.value
            if self?.sideChatDrain?.id == id { self?.sideChatDrain = nil }
        }
        sideChatDrain = (id, task)
        return task
    }

    @discardableResult func reopenLastSideChat() -> Task<Void, Never>? {
        guard canReopenLastSideChat, let kept = lastClosedSideChat,
              let parent = chatStore(for: kept.side.parentPaneID) else { return nil }
        lastClosedSideChat = nil
        // Returning to the same source refreshes navigation ownership only.
        // The retained pane, draft, model choice and captured source remain the same.
        sideChat = SideChat(parentPaneID: kept.side.parentPaneID, parentThreadID: kept.side.parentThreadID,
            selectionGeneration: parent.selectionGeneration, revision: kept.side.revision,
            boundary: kept.side.boundary, modelKey: kept.side.modelKey, pane: kept.side.pane)
        sideChatOwnerScope = kept.scope
        failedSideChatKeepPaneID = nil
        setPanelSideChatPresented(true)
        sideChatFocusRequestID = UUID()
        return Task {}
    }

    func cancelSideChatDiscard(_ id: UUID) {
        guard pendingSideChatDiscard?.id == id else { return }
        pendingSideChatDiscard = nil
        isConfirmingSideChatDiscard = false
        sideChatFocusRequestID = sideChat != nil ? UUID() : nil
    }

    @discardableResult func confirmSideChatDiscard(_ id: UUID) -> Task<Void, Never>? {
        guard let pending = pendingSideChatDiscard, pending.id == id else { return nil }
        cancelSideChatDiscard(id)
        guard let side = sideChat, side.pane.paneID == pending.paneID,
              let scope = sideChatOwnerScope, ownsSideChat(side, scope: scope, checkingRevision: false),
              side.parentThreadID.flatMap({ chatLibrary?.thread(id: $0)?.revision }) == pending.revision else { return nil }
        return closeSideChat()
    }

    @discardableResult private func discardLastClosedSideChat() -> Task<Void, Never>? {
        guard let kept = lastClosedSideChat else { return nil }
        lastClosedSideChat = nil
        chatModelChoices?.endVolatileSelection(kept.side.modelKey)
        return kept.side.pane.retire()
    }

    private func trackClosedSideChatRun(_ run: NativeStandaloneRuntimeRun?) {
        guard let run else { return }
        retiredSideChatRun = run
        Task { [weak self, run] in
            guard await run.waitForRelease(), let self, self.retiredSideChatRun === run else { return }
            self.retiredSideChatRun = nil
        }
    }

    @discardableResult
    func closeSideChat() -> Task<Void, Never>? {
        if let sideChat, let owner = chatModelChooserPresentation,
           owner.chatIdentity == ObjectIdentifier(sideChat.pane) {
            retireChatModelChooserPresentation(owner.id)
        }
        guard !sideChatKeeping else { return nil }
        let retainedChild = discardLastClosedSideChat()
        pendingSideChatDiscard = nil
        isConfirmingSideChatDiscard = false
        failedSideChatKeepPaneID = nil
        sideChatOwnerScope = nil
        sideChatFocusRequestID = nil
        sideChatHiddenWithWorkPanel = false
        setPanelSideChatPresented(false)
        sideChatOpenID = nil
        let opening = sideChatOpening
        opening?.cancel()
        sideChatOpening = nil
        trackClosedSideChatRun(sideChat?.pane.sideChatRuntimeOwner)
        let child = sideChat?.pane.retire()
        if let sideChat { chatModelChoices?.endVolatileSelection(sideChat.modelKey) }
        sideChat = nil
        guard opening != nil || child != nil || retainedChild != nil else { return sideChatDrain?.task }
        let previous = sideChatDrain?.task, id = UUID()
        let drain = Task { [weak self] in
            await previous?.value
            await opening?.value
            await child?.value
            await retainedChild?.value
            if self?.sideChatDrain?.id == id { self?.sideChatDrain = nil }
        }
        sideChatDrain = (id, drain)
        return drain
    }

    private var sideChatNeedsDrain: Bool {
        sideChatOpening != nil || sideChatDrain != nil ||
            sideChat?.pane.sideChatRuntimeOwner != nil || lastClosedSideChat?.side.pane.sideChatRuntimeOwner != nil || retiredSideChatRun != nil
    }

    /// An app-owned runtime can outlive its transient pane. Quit and native
    /// window close must see proven release before disposing the owner.
    private func drainSideChatForClose() async -> Bool {
        let opening = sideChatOpening
        opening?.cancel()
        await opening?.value
        await sideChatDrain?.task.value
        let running = sideChat?.pane.sideChatRuntimeOwner
        if let running {
            let invalidation = sideChat?.pane.invalidateForShutdown()
            await invalidation?.value
            guard await running.waitForRelease(upTo: .seconds(2)) else { return false }
        }
        if let retiredSideChatRun {
            guard await retiredSideChatRun.waitForRelease(upTo: .seconds(2)) else { return false }
            if self.retiredSideChatRun === retiredSideChatRun { self.retiredSideChatRun = nil }
        }
        return true
    }

    private static let sideChatCleanupIssue = "The Side Chat model is still closing. Try again when its cleanup finishes."

    @discardableResult
    func keepSideChat() -> Task<Void, Never>? {
        guard !sideChatKeeping, let side = sideChat, side.pane.sideChatCanKeep,
              canUseChatLibrary, !isInputFrozen, !hasPendingConfirmation, let library = chatLibrary else { return nil }
        do {
            let appended = try side.pane.sideChatMessagesForKeeping()
            let initialize: @MainActor (UUID) throws -> Void
            if let choices = chatModelChoices {
                try choices.initializeLibrary(library)
                initialize = try choices.prepareBranch(from: side.modelKey)
            } else {
                initialize = { _ in }
            }
            sideChatKeeping = true
            let owner = side.parentThreadID.map { threadID in
                NativeChatBranchOperationOwner(operationID: UUID(), paneID: side.parentPaneID,
                    sourceThreadID: threadID, selectionGeneration: side.selectionGeneration, confirmationID: UUID())
            }
            let inheritAccess = owner.map { _ in prepareBranchProjectAccess(paneID: side.parentPaneID) }
            let keep: @MainActor @Sendable () async -> Void = { [weak self, library] in
                guard let self else { return }
                defer { self.sideChatKeeping = false }
                guard self.sideChat?.pane === side.pane, self.chatLibrary === library,
                      !self.isClosed, !self.isInputFrozen, !Task.isCancelled else { return }
                do {
                    let kept: NativeChatThreadRecord
                    if let owner, let revision = side.revision, let boundary = side.boundary {
                        kept = try await library.commitMessageBranch(owner: owner, revision: revision,
                            messageID: boundary, appending: appended, preservingSourceHistory: true,
                            initializeSelection: initialize)
                    } else {
                        let text = try appended.map {
                            try NativeChatMessageRecord(id: $0.id, role: $0.role, content: $0.content,
                                createdAtMilliseconds: $0.createdAtMilliseconds,
                                previousAttemptMessageID: $0.previousAttemptMessageID)
                        }
                        guard let first = text.first, let last = text.last else { throw NativeChatLibraryError.invalidMessage }
                        let transcript = try NativeChatThreadRecord(id: UUID(), revision: 1,
                            title: "Side Chat", titleIsUserDefined: true, createdAtMilliseconds: first.createdAtMilliseconds,
                            updatedAtMilliseconds: last.createdAtMilliseconds, messages: text)
                        kept = try await library.importPortableThread(transcript, reviewedOwner: library.ownerID,
                            initializeSelection: initialize)
                    }
                    guard self.sideChat?.pane === side.pane else { return }
                    self.sideChatKeeping = false
                    self.closeSideChatAfterKeeping()
                    if !self.isClosed, !self.isInputFrozen, self.chatLibrary === library,
                       let parent = self.chatStore(for: side.parentPaneID), parent.selectedThreadID == side.parentThreadID,
                       parent.selectionGeneration == side.selectionGeneration {
                        parent.select(threadID: kept.id, inheritingBranchAccess: inheritAccess != nil)
                        await inheritAccess?(kept.id)
                    }
                } catch {
                    self.reportSideChatKeepFailure(error, pane: side.pane)
                }
            }
            if let owner { return try library.startBranchOperation(owner: owner, operation: keep) }
            return Task { await keep() }
        } catch {
            sideChatKeeping = false
            reportSideChatKeepFailure(error, pane: side.pane)
            return nil
        }
    }

    private func reportSideChatKeepFailure(_ error: any Error, pane: NativeChatPaneStore) {
        guard !isClosed, sideChat?.pane === pane else { return }
        markSideChatKeepFailed(pane)
        let message: String
        if error is NativeChatFolderPublicationUncertain {
            message = "Fusion couldn’t confirm the Side Chat was saved. Check Chats before trying Keep as Chat again."
        } else if let reason = (error as? LocalizedError)?.errorDescription {
            message = "\(reason) Your Side Chat is still open. Try Keep as Chat again or copy its text."
        } else {
            message = "Fusion couldn’t save this Side Chat. Try Keep as Chat again or copy its text."
        }
        reportChatActionError(message, scope: chatActionScope)
    }

    func requestChatRename(threadID: UUID) {
        guard canUseChatLibrary, let library = chatLibrary, library.canMutate,
              !isSelectingChats, pendingChatRename == nil, !hasPendingConfirmation,
              let thread = library.thread(id: threadID) else { return }
        clearBrowserInputFocusRequests()
        let isArchived = library.archivedChatIDs.contains(threadID)
        let isVisibleResult = showsArchivedChats == isArchived && recentChats.contains { $0.id == threadID }
        if !isVisibleResult { chatSearchQuery = "" }
        showsArchivedChats = isArchived
        pendingChatRename = PendingChatRename(
            threadID: thread.id, threadRevision: thread.revision, title: thread.title,
            libraryIdentity: ObjectIdentifier(library)
        )
        chatRenameDraft = thread.title
        isRenamingChat = true
    }

    func requestFocusedChatRename() {
        guard let threadID = focusedChatThreadID else { return }
        requestChatRename(threadID: threadID)
    }

    func confirmChatRename(_ confirmationID: UUID) {
        guard let intent = pendingChatRename, intent.id == confirmationID,
              let library = chatLibrary, canUseChatLibrary,
              ObjectIdentifier(library) == intent.libraryIdentity else { return }
        let errorScope = chatActionScope
        pendingChatRename = nil; isRenamingChat = false
        let title = chatRenameDraft; chatRenameDraft = ""
        Task { [weak self, library] in
            do {
                _ = try await library.rename(
                    threadID: intent.threadID, expectedRevision: intent.threadRevision, title: title
                )
                self?.clearChatActionError(scope: errorScope)
            } catch {
                self?.reportChatActionError(Self.chatMessage(error), scope: errorScope)
            }
        }
    }

    func cancelChatRename(_ confirmationID: UUID? = nil) {
        guard confirmationID == nil || pendingChatRename?.id == confirmationID else { return }
        pendingChatRename = nil; isRenamingChat = false; chatRenameDraft = ""
    }

    func beginChatSelection() {
        guard canSelectChats else { return }
        if let rename = pendingChatRename { cancelChatRename(rename.id) }
        isSelectingChats = true
        reconcileChatSelection()
    }

    func endChatSelection() {
        guard chatDeletionProgress == nil, pendingBulkChatDelete == nil else { return }
        isSelectingChats = false
        selectedChatIDs.removeAll()
    }

    func toggleChatSelection(threadID: UUID) {
        guard isSelectingChats, canSelectChats, let library = chatLibrary, library.thread(id: threadID) != nil,
              library.archivedChatIDs.contains(threadID) == showsArchivedChats else { return }
        if selectedChatIDs.contains(threadID) {
            selectedChatIDs.remove(threadID)
        } else {
            selectedChatIDs.insert(threadID)
        }
    }

    func isChatSelected(_ threadID: UUID) -> Bool { selectedChatIDs.contains(threadID) }

    func selectAllVisibleChats() {
        guard isSelectingChats, canSelectChats else { return }
        selectedChatIDs.formUnion(recentChats.map(\.id))
    }

    func clearChatSelection() {
        guard isSelectingChats, chatDeletionProgress == nil, pendingBulkChatDelete == nil else { return }
        selectedChatIDs.removeAll()
    }

    func reconcileChatSelection() {
        guard !selectedChatIDs.isEmpty, let library = chatLibrary else { return }
        selectedChatIDs = Set(selectedChatIDs.filter {
            library.thread(id: $0) != nil && library.archivedChatIDs.contains($0) == showsArchivedChats
        })
    }

    func requestBulkChatDelete() {
        guard canRequestBulkChatDelete, let library = chatLibrary else { return }
        let selections = selectedChatIDs.compactMap { threadID -> PendingBulkChatDelete.Selection? in
            guard let thread = library.thread(id: threadID) else { return nil }
            return PendingBulkChatDelete.Selection(threadID: thread.id, threadRevision: thread.revision, title: thread.title)
        }.sorted { lhs, rhs in
            lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
        guard selections.count == selectedChatIDs.count, !selections.isEmpty else {
            reconcileChatSelection()
            return
        }
        clearBrowserInputFocusRequests()
        pendingBulkChatDelete = PendingBulkChatDelete(selections: selections)
        isConfirmingBulkChatDelete = true
    }

    func confirmBulkChatDelete(_ confirmationID: UUID) {
        guard let intent = pendingBulkChatDelete, intent.id == confirmationID,
              chatDeletionProgress == nil, let library = chatLibrary else { return }
        pendingBulkChatDelete = nil
        isConfirmingBulkChatDelete = false

        guard intent.selections.allSatisfy({ selection in
            guard let current = library.thread(id: selection.threadID) else { return false }
            return current.revision == selection.threadRevision && current.title == selection.title
        }) else {
            chatDeletionError = "One or more selected chats changed before deletion. Nothing was deleted. Review the selection and try again."
            reconcileChatSelection()
            return
        }

        let operationID = UUID()
        chatDeletionProgress = ChatDeletionProgress(id: operationID, completedCount: 0, totalCount: intent.count)
        chatDeletionError = nil
        let operation = Task { [weak self, library] in
            var deletedCount = 0
            defer {
                self?.chatMutationTasks.removeValue(forKey: operationID)
                if self?.chatDeletionProgress?.id == operationID { self?.chatDeletionProgress = nil }
            }
            do {
                for selection in intent.selections {
                    guard let current = library.thread(id: selection.threadID),
                          current.revision == selection.threadRevision, current.title == selection.title,
                          let confirmation = library.makeDeleteConfirmation(threadID: selection.threadID),
                          confirmation.threadRevision == selection.threadRevision, confirmation.title == selection.title
                    else { throw NativeChatLibraryServiceError.staleConfirmation }
                    try await library.delete(confirmation, runtimeCleanupWait: .seconds(10))
                    deletedCount += 1
                    guard let self, self.chatDeletionProgress?.id == operationID else { return }
                    self.selectedChatIDs.remove(selection.threadID)
                    self.chatDeletionProgress = ChatDeletionProgress(
                        id: operationID, completedCount: deletedCount, totalCount: intent.count
                    )
                }
                guard let self, self.chatDeletionProgress?.id == operationID else { return }
                self.isSelectingChats = false
                self.selectedChatIDs.removeAll()
            } catch {
                guard let self, self.chatDeletionProgress?.id == operationID else { return }
                let detail = Self.chatMessage(error)
                self.chatDeletionError = deletedCount == 0
                    ? "No chats were deleted. \(detail)"
                    : "Deleted \(deletedCount) of \(intent.count) selected chats. \(detail)"
                self.reconcileChatSelection()
            }
        }
        chatMutationTasks[operationID] = operation
    }

    func cancelBulkChatDelete(_ confirmationID: UUID? = nil) {
        guard confirmationID == nil || pendingBulkChatDelete?.id == confirmationID else { return }
        clearBrowserInputFocusRequests()
        pendingBulkChatDelete = nil
        isConfirmingBulkChatDelete = false
    }

    func requestChatDelete(threadID: UUID) {
        guard canUseChatLibrary, chatLibrary?.canMutate == true, !hasPendingConfirmation,
              chatDeletionProgress == nil,
              let confirmation = chatLibrary?.makeDeleteConfirmation(threadID: threadID) else { return }
        clearBrowserInputFocusRequests()
        pendingChatDelete = confirmation
        isConfirmingChatDelete = true
    }

    func requestFocusedChatDelete() {
        guard let threadID = focusedChatThreadID else { return }
        requestChatDelete(threadID: threadID)
    }

    func confirmChatDelete(_ confirmationID: UUID) {
        guard let confirmation = pendingChatDelete, confirmation.id == confirmationID,
              chatDeletionProgress == nil, let library = chatLibrary else { return }
        pendingChatDelete = nil; isConfirmingChatDelete = false
        let operationID = UUID()
        chatDeletionProgress = ChatDeletionProgress(id: operationID, title: confirmation.title)
        chatDeletionError = nil
        let operation = Task { [weak self, library] in
            defer {
                self?.chatMutationTasks.removeValue(forKey: operationID)
                if self?.chatDeletionProgress?.id == operationID { self?.chatDeletionProgress = nil }
            }
            do { try await library.delete(confirmation, runtimeCleanupWait: .seconds(10)) }
            catch {
                guard self?.chatDeletionProgress?.id == operationID else { return }
                self?.chatDeletionError = Self.chatMessage(error)
            }
        }
        chatMutationTasks[operationID] = operation
    }

    func cancelChatDelete(_ confirmationID: UUID? = nil) {
        guard confirmationID == nil || pendingChatDelete?.id == confirmationID else { return }
        clearBrowserInputFocusRequests()
        pendingChatDelete = nil; isConfirmingChatDelete = false
    }

    // MARK: - Focused Browser Actions

    func clearBrowserAddressFocusRequest() {
        browserAddressFocusRequest = nil
    }

    func retireBrowserAddressFocusRequest(_ requestID: UUID) {
        guard browserAddressFocusRequest?.requestID == requestID else { return }
        browserAddressFocusRequest = nil
    }

    func clearBrowserFindFocusRequest() {
        browserFindFocusRequest = nil
    }

    private func clearBrowserInputFocusRequests() {
        clearBrowserAddressFocusRequest()
        clearBrowserFindFocusRequest()
        chatModelChooserRequest = nil
    }

    func retireBrowserFindFocusRequest(_ requestID: UUID) {
        guard browserFindFocusRequest?.requestID == requestID else { return }
        browserFindFocusRequest = nil
    }

    func admitsBrowserFocus(paneID: UUID, session: LocalPreviewSession) -> Bool {
        guard !isClosed,
              !isInputFrozen,
              !hasPendingConfirmation,
              !quickOpen.isPresented,
              isPaneVisible(paneID),
              layout.panes.contains(where: { $0.id == paneID && $0.kind == .browser })
        else { return false }
        return browsers.session(for: paneID) === session
    }

    func admitsBrowserInteraction(paneID: UUID, session: LocalPreviewSession) -> Bool {
        admitsBrowserFocus(paneID: paneID, session: session) && layout.focusedPaneID == paneID
    }

    var focusedBrowserPaneID: UUID? {
        guard !isClosed,
              !isInputFrozen,
              !hasPendingConfirmation,
              !quickOpen.isPresented,
              isPaneVisible(layout.focusedPaneID),
              layout.panes.contains(where: { $0.id == layout.focusedPaneID && $0.kind == .browser })
        else { return nil }
        return layout.focusedPaneID
    }

    var focusedBrowserSession: LocalPreviewSession? {
        guard let id = focusedBrowserPaneID else { return nil }
        return browsers.session(for: id)
    }

    var canFocusActiveBrowserAddress: Bool {
        focusedBrowserSession != nil
    }

    func focusActiveBrowserAddress() {
        clearBrowserInputFocusRequests()
        guard let session = focusedBrowserSession else { return }
        recordKeyboardFocus(session.paneID)
        browserAddressFocusRequest = PaneFocusRequest(paneID: session.paneID)
    }

    var canFindActiveBrowser: Bool {
        guard let session = focusedBrowserSession, !session.isTornDown else { return false }
        return session.canShowFind
    }

    @discardableResult
    func findActiveBrowser() -> Bool {
        clearBrowserInputFocusRequests()
        guard let session = focusedBrowserSession, !session.isTornDown, session.canShowFind else { return false }
        recordKeyboardFocus(session.paneID)
        let shown = session.showFind()
        if shown {
            browserFindFocusRequest = PaneFocusRequest(paneID: session.paneID)
        }
        return shown
    }

    var canActiveBrowserGoBack: Bool {
        focusedBrowserSession?.canGoBack == true
    }

    func activeBrowserGoBack() {
        guard let session = focusedBrowserSession, session.canGoBack else { return }
        session.goBack()
    }

    var canActiveBrowserGoForward: Bool {
        focusedBrowserSession?.canGoForward == true
    }

    func activeBrowserGoForward() {
        guard let session = focusedBrowserSession, session.canGoForward else { return }
        session.goForward()
    }

    func requestFilePreview(_ entry: ProjectEntry, paneID: UUID) {
        guard !hasPendingConfirmation, layout.panes.contains(where: { $0.id == paneID && $0.kind == .code }) else { return }
        guard isPaneVisible(paneID) else { return }
        recordKeyboardFocus(paneID)
        guard layout.focusedPaneID == paneID else { return }
        _ = projects?.requestFilePreview(entry, paneID: paneID)
        if projects?.isConfirmingFileRead == true { clearBrowserInputFocusRequests() }
    }

    func enableAgentAccess(paneID: UUID, threadID: UUID?, selectionGeneration: UInt64,
                           allowEditing: Bool = false, allowCommands: Bool = false) {
        openAgentAccess(paneID: paneID, threadID: threadID, selectionGeneration: selectionGeneration,
                        allowEditing: allowEditing, allowCommands: allowCommands, keyboardTarget: nil)
    }

    /// Offline tests capture the real permission admission callback without presenting AppKit UI.
    @ObservationIgnored var projectToolsPickerOverride: (@MainActor (Bool, Bool, @escaping @MainActor () -> Bool) -> Void)?

    private func openAgentAccess(paneID: UUID, threadID: UUID?, selectionGeneration: UInt64,
                                 allowEditing: Bool, allowCommands: Bool,
                                 keyboardTarget: FocusedProjectToolsTarget?) {
        guard !isClosed, !isInputFrozen, !hasPendingConfirmation, !chatAccess.isChoosing,
              isPaneVisible(paneID), let chat = chatStoreStorage[paneID], !chat.isRunning,
              chat.selectedThreadID == threadID, chat.selectionGeneration == selectionGeneration,
              let key = chatAccessKey(for: paneID),
              let projects = chatAgentProject(for: chat), projects.phase == .idle, let selection = projects.selection else { return }
        if let keyboardTarget {
            guard keyboardTarget.paneID == paneID, keyboardTarget.chat === chat,
                  keyboardTarget.threadID == threadID, keyboardTarget.key == key,
                  keyboardTarget.metadata == chatProjectToolMetadata?(key),
                  keyboardTarget.metadata.presentation.offersCommandPermissions,
                  layout.focusedPaneID == paneID, !quickOpen.isPresented,
                  projectToolsFocusRevision == keyboardTarget.focusRevision,
                  projectToolsOwnerRevision == keyboardTarget.ownerRevision,
                  sourceSaveWindow === keyboardTarget.window,
                  compositionIsClear(), !isPreparingChatProjectAccess(paneID: paneID) else { return }
        }
        let access = chatAccess.session(for: key)
        let selectedMode = chatApprovalMode(for: paneID)
        access.selectChatApprovalMode(selectedMode)
        let current: @MainActor () -> Bool = { [weak self, weak projects, weak chat] in
            guard let self, let projects, let chat else { return false }
            let keyboardCurrent: Bool
            if let keyboardTarget {
                keyboardCurrent = self.layout.focusedPaneID == paneID && self.isPaneVisible(paneID) &&
                    self.canUseChatLibrary && self.compositionIsClear() && !self.quickOpen.isPresented &&
                    // isBusy excludes this chooser; unrelated reviews and modals still refuse consent.
                    !self.hasPendingConfirmation &&
                    self.projectToolsFocusRevision == keyboardTarget.focusRevision &&
                    self.projectToolsOwnerRevision == keyboardTarget.ownerRevision &&
                    self.sourceSaveWindow === keyboardTarget.window &&
                    keyboardTarget.chat === chat && keyboardTarget.threadID == threadID &&
                    keyboardTarget.metadata == self.chatProjectToolMetadata?(key) &&
                    keyboardTarget.metadata.presentation.offersCommandPermissions
            } else { keyboardCurrent = true }
            return keyboardCurrent && !self.isClosed && !self.isInputFrozen && self.chatAgentProject(for: chat) === projects &&
                self.chatStoreStorage[paneID] === chat && self.chatAccessKey(for: paneID) == key &&
                chat.selectionGeneration == selectionGeneration && !chat.isRunning &&
                self.chatApprovalMode(for: paneID) == selectedMode &&
                projects.selection == selection && projects.phase == .idle
        }
        if let projectToolsPickerOverride {
            guard current() else { return }
            projectToolsPickerOverride(allowEditing, allowCommands, current)
            return
        }
        access.choose(window: sourceSaveWindow, selection: selection, allowEditing: allowEditing, allowCommands: allowCommands,
            rememberAgentReading: { [weak projects] url, expected in
                guard let projects else { return false }
                return await projects.rememberAgentReading(pickerURL: url, for: expected)
            }, commitGrant: { [weak self, weak projects] in
                guard let self, let projects, current() else { return false }
                self.chatApprovalPreferences.select(selectedMode, for: key)
                return await self.rememberGrantedProject(for: key, paneID: paneID, selection: selection, owner: projects,
                    mode: selectedMode, capabilities: .init(reading: true, editing: allowEditing || allowCommands, commands: allowCommands),
                    isCurrent: current)
            }, isCurrent: current)
    }

    func requireAgentApprovalForSession(paneID: UUID, threadID: UUID?, selectionGeneration: UInt64) {
        guard !isClosed, !isInputFrozen, !hasPendingConfirmation, !chatAccess.isChoosing,
              isPaneVisible(paneID), let chat = chatStoreStorage[paneID], !chat.isRunning,
              chat.selectedThreadID == threadID, chat.selectionGeneration == selectionGeneration,
              let key = chatAccessKey(for: paneID),
              let projects = chatAgentProject(for: chat), projects.phase == .idle, let selection = projects.selection else { return }
        let access = chatAccess.session(for: key)
        guard access.isEnabled(for: selection) else { return }
        access.requireApprovalForSession()
    }

    func disconnectAgentAccess(paneID: UUID, threadID: UUID?, selectionGeneration: UInt64) {
        guard !isClosed, !isInputFrozen, !hasPendingConfirmation, isPaneVisible(paneID),
              let chat = chatStoreStorage[paneID], chat.selectedThreadID == threadID,
              chat.selectionGeneration == selectionGeneration, let key = chatAccessKey(for: paneID) else { return }
        // An empty session is intentional: disconnecting this chat must neither
        // revoke siblings nor fall back to the project's shared read grant.
        chat.cancelWorkspaceRun()
        chatApprovalPreferences.forgetProjectGrant(for: key)
        chatApprovalPreferences.setProjectDisconnected(true, for: key)
        sessionFullAccessFolders.removeValue(forKey: key)
        chatAccess.disconnect(key)
    }

    func canOpenProject(from chat: NativeChatPaneStore, allowReopen: Bool = false) -> Bool {
        !isClosed && !isInputFrozen && !hasPendingConfirmation && !quickOpen.isPresented &&
        isPaneVisible(chat.paneID) && chatStoreStorage[chat.paneID] === chat &&
        !chat.isRunning && !chatAccess.isChoosing &&
        (allowReopen || chatAgentProject(for: chat)?.selection == nil) &&
        !isPreparingChatProjectAccess(paneID: chat.paneID) &&
        (chatAgentProject(for: chat) ?? projects)?.canChooseFolder == true
    }

    func openProject(from chat: NativeChatPaneStore, threadID: UUID?, selectionGeneration: UInt64,
                     owner: ProjectWindowStore) {
        // A retained menu must not open a folder on behalf of a different chat or window owner.
        guard projects === owner, chat.selectedThreadID == threadID,
              chat.selectionGeneration == selectionGeneration, canOpenProject(from: chat) else { return }
        openProject()
    }

    func openProjectForAgent(from chat: NativeChatPaneStore, threadID: UUID?, selectionGeneration: UInt64) {
        guard chat.selectedThreadID == threadID, chat.selectionGeneration == selectionGeneration,
              canOpenProject(from: chat, allowReopen: true), let key = chatAccessKey(for: chat.paneID),
              let owner = chatAgentProject(for: chat) ?? projects,
              let request = owner.chooseFolder(forAgentChat: true,
                requiringProject: concurrentChatProject(for: chat) == nil ? nil : chat.threadProject) else { return }
        agentFolderRequest = (request, key, chat.paneID, selectionGeneration, nil)
    }

    func regrantLostProjectAccess(from chat: NativeChatPaneStore, loss: LostChatProjectAccess) {
        let generation = chat.selectionGeneration
        guard lostChatProjectAccess(for: chat) == loss, canOpenProject(from: chat, allowReopen: true),
              let key = chatAccessKey(for: chat.paneID),
              let request = (chatAgentProject(for: chat) ?? projects)?
                .chooseFolder(forAgentChat: true, requiringProject: loss.project) else { return }
        agentFolderRequest = (request, key, chat.paneID, generation, loss)
    }

    @ObservationIgnored private var ownerOpenProjectTarget: (request: UUID, codePaneID: UUID?)?

    func openProject() {
        guard !hasPendingConfirmation else { return }
        guard let request = projects?.chooseFolder(ownerOpenProject: true) else { return }
        let code = layout.panes.first { $0.id == layout.focusedPaneID && $0.kind == .code }
        ownerOpenProjectTarget = (request, code?.id)
    }

    func requestProjectForget(_ project: ProjectGrantRecord) {
        guard !hasPendingConfirmation, let projects, projects.canChooseFolder else { return }
        clearBrowserInputFocusRequests()
        pendingProjectForget = PendingProjectForget(project: project, windowID: projects.windowID,
            profileRecoveryGeneration: projects.profileRecoveryGeneration)
        isConfirmingProjectForget = true
    }

    func requestProjectRemoval(_ project: NativeChatProjectReference) {
        guard canRemoveProjects else { return }
        if let refusal = projectRemovalRefusal(project) { errorMessage = refusal; return }
        pendingProjectRemoval = ProjectRemoval(project: project, chatCount: activeChats(in: project).count)
        isConfirmingProjectRemoval = true
    }

    func cancelProjectRemoval(_ id: UUID) {
        guard pendingProjectRemoval?.id == id else { return }
        pendingProjectRemoval = nil
        isConfirmingProjectRemoval = false
    }

    @discardableResult
    func confirmProjectRemoval(_ id: UUID) -> Task<Void, Never>? {
        guard let intent = pendingProjectRemoval, intent.id == id else { return nil }
        cancelProjectRemoval(id)
        guard canRemoveProjects else { return nil }
        // Work may have started while the question was open.
        if let refusal = projectRemovalRefusal(intent.project) { errorMessage = refusal; return nil }
        return Task { await removeProject(intent.project) }
    }

    /// Every store in this window that has the Project open.
    func projectOwners(key: String) -> [ProjectWindowStore] {
        [selectedChatProject?.key == key ? projects : nil, concurrentChatProjects[key]?.owner].compactMap { $0 }
    }

    /// Lets go of the Project in this window without changing its folder.
    func closeProject(key: String) async {
        concurrentProjectRestorations.removeValue(forKey: key)?.cancel()
        if let concurrent = concurrentChatProjects.removeValue(forKey: key) {
            concurrent.reads.disconnect()
            concurrent.owner.prepareForWindowClose()
            _ = await concurrent.owner.close()
        }
        var isRemembered = false
        if case let .remembered(_, reference) = sceneProjectSelection { isRemembered = reference.key == key }
        let isOpen = selectedChatProject?.key == key
        if isOpen { await projects?.closeSelection() }
        guard isOpen || isRemembered else { return }
        // A restart must not try to reopen it.
        sceneProjectSelection = .sessionOnly
        projectedProjectLayout = nil
        schedulePresentationUpdate()
    }

    func requestProfileRecovery(using services: NativeProjectServices) {
        guard !hasPendingConfirmation, let projects, projects.canChooseFolder else { return }
        services.requestProfileRecovery(from: projects.windowID)
        if projects.isConfirmingProfileRecovery { clearBrowserInputFocusRequests() }
    }

    func cancelProjectForget(_ id: UUID) {
        guard pendingProjectForget?.id == id else { return }
        clearBrowserInputFocusRequests()
        pendingProjectForget = nil
        isConfirmingProjectForget = false
    }

    @discardableResult
    func confirmProjectForget(_ id: UUID) -> Task<Void, Never>? {
        guard let intent = pendingProjectForget, intent.id == id else { return nil }
        cancelProjectForget(id)
        guard let projects, intent.isCurrent(windowID: projects.windowID,
            generation: projects.profileRecoveryGeneration, canChooseFolder: projects.canChooseFolder) else { return nil }
        return Task {
            // The task itself may start after another window completed recovery.
            guard intent.isCurrent(windowID: projects.windowID, generation: projects.profileRecoveryGeneration,
                canChooseFolder: projects.canChooseFolder) else { return }
            await projects.forget(intent.project, expectedProfileRecoveryGeneration: intent.profileRecoveryGeneration)
        }
    }

    func dismissUnavailableProjectForget() {
        guard let intent = pendingProjectForget else { return }
        guard let projects, intent.isCurrent(windowID: projects.windowID,
            generation: projects.profileRecoveryGeneration, canChooseFolder: projects.canChooseFolder) else {
            cancelProjectForget(intent.id)
            return
        }
    }

    func selectRaven(paired: Bool = false) {
        isPairedRavenSelected = paired
        isRavenSelected = true
    }

    func select(_ destination: NavigationDestination) {
        isRavenSelected = false
        guard destination == self.destination || admitWorkPanelChange(reportingFailure: true) else { return }
        self.destination = destination
        guard let kind = destination.paneKind else { return }
        if let existing = layout.panes.first(where: { $0.kind == kind }) {
            focus(existing.id)
        } else {
            add(kind)
        }
    }

    func add(_ kind: PaneKind) {
        let owner = kind == .browser ? browserOwner(for: layout.focusedPaneID) : nil
        guard let paneID = addPane(kind, browserOwner: owner) else { return }
        switch kind {
        case .browser: focusActiveBrowserAddress()
        case .terminal: startTerminal(paneID: paneID)
        default: break
        }
    }

    private var openingBrowserFor: WorkspaceBrowserStore.ChatOwner?
    private struct AgentBrowserReturn {
        let owner: WorkspaceBrowserStore.ChatOwner
        let priorWorkTab: UUID?
        let panelWasCollapsed: Bool
        let sideChatID: UUID?
    }
    private var agentBrowserReturns: [UUID: AgentBrowserReturn] = [:]

    func canReturnToChat(fromAgentBrowser paneID: UUID) -> Bool {
        guard let route = agentBrowserReturns[paneID], layout.focusedPaneID != route.owner.paneID ||
                !isPaneVisible(route.owner.paneID) || route.sideChatID != nil,
              !isInputFrozen, !quickOpen.isPresented, isPaneVisible(paneID), canInteractWithWorkPanel,
              browserOwner(for: route.owner.paneID, requiresVisibleChat: false,
                           sideChatID: route.sideChatID) == route.owner
        else { return false }
        return route.sideChatID == nil || sideChat?.pane.paneID == route.sideChatID
    }

    func returnToChat(fromAgentBrowser paneID: UUID) {
        guard canReturnToChat(fromAgentBrowser: paneID),
              let route = agentBrowserReturns[paneID], admitWorkPanelChange(reportingFailure: true) else { return }
        do {
            var restoredLayout = layout
            if restoredLayout.workPanel.selectedTabID == paneID {
                if let prior = route.priorWorkTab, prior != restoredLayout.splitPaneID,
                   restoredLayout.workTabs.contains(where: { $0.id == prior }) {
                    try restoredLayout.selectWorkTab(prior)
                }
                if route.panelWasCollapsed && route.owner.paneID == restoredLayout.workPanel.primaryPaneID {
                    try restoredLayout.setWorkPanelCollapsed(true)
                }
            }
            try restoredLayout.focus(route.owner.paneID)
            layout = restoredLayout
            focus(route.owner.paneID)
            if route.sideChatID != nil { setPanelSideChatPresented(true) }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func browserOwner(for paneID: UUID, requiresVisibleChat: Bool = true,
                              sideChatID: UUID? = nil) -> WorkspaceBrowserStore.ChatOwner? {
        guard let chat = chatStoreStorage[paneID], !requiresVisibleChat || isPaneVisible(paneID) else { return nil }
        if let sideChatID, sideChat?.pane.paneID != sideChatID { return nil }
        return .init(paneID: paneID, threadID: chat.selectedThreadID, selection: chat.selectionGeneration,
                     sideChatID: sideChatID)
    }

    private func addPane(_ kind: PaneKind, browserOwner: WorkspaceBrowserStore.ChatOwner? = nil,
                         privateBrowser: Bool = false, preserveCurrentFocus: Bool = false, agentBrowser: Bool = false) -> UUID? {
        guard admitWorkPanelChange(reportingFailure: true) else { return nil }
        let previouslyFocusedPaneID = layout.focusedPaneID
        do {
            var nextLayout = layout
            let pane: PaneInstance
            if agentBrowser, let browserOwner {
                pane = try nextLayout.addAgentBrowser(owner: browserOwner.layoutOwner)
            } else {
                pane = try nextLayout.add(kind)
            }
            if preserveCurrentFocus {
                // A chat in the work panel needs the browser as its split
                // pane. Publish the completed layout without moving focus.
                if previouslyFocusedPaneID != nextLayout.workPanel.primaryPaneID &&
                    previouslyFocusedPaneID != nextLayout.splitPaneID {
                    try nextLayout.setSplitPane(pane.id)
                }
                try nextLayout.focus(previouslyFocusedPaneID)
            }
            layout = nextLayout
            if kind == .browser {
                browsers.associate(pane.id, with: browserOwner, privateTab: privateBrowser, agentOpened: agentBrowser)
            }
            ensureEditorPanes()
            ensureChatPanes()
            ensureBrowserPanes()
            if preserveCurrentFocus { maximizedPaneID = nil }
            else { focus(pane.id) }
            return pane.id
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func focus(_ id: UUID, reportingWorkPanelFailure: Bool = false) {
        guard !quickOpen.isPresented, !isClosed, !isInputFrozen else { return }
        guard let pane = layout.panes.first(where: { $0.id == id }) else {
            if keyboardFocusRequest?.paneID == id { keyboardFocusRequest = nil }
            return
        }
        clearBrowserInputFocusRequests()
        if id != layout.focusedPaneID || !isPaneVisible(id) {
            guard admitWorkPanelChange(reportingFailure: reportingWorkPanelFailure) else { return }
        }
        do {
            try layout.focus(id)
            if pane.kind == .chat, let notice = chatActionNotice, notice.scope != chatActionScope {
                chatActionNotice = nil
            }
            if maximizedPaneID != id { maximizedPaneID = nil }
            if id != layout.workPanel.primaryPaneID {
                setNewTabPagePresented(false)
                setPanelGalaxyPresented(false)
            }
            destination = NavigationDestination(kind: pane.kind)
            keyboardFocusRequest = PaneFocusRequest(paneID: id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Called from native focus callbacks. Recording a user's focus must not
    /// issue another first-responder request and create a focus feedback loop.
    func recordKeyboardFocus(_ id: UUID) {
        guard !quickOpen.isPresented, !isClosed, !isInputFrozen, quitReviewID == nil, isPaneVisible(id) else { return }
        clearBrowserInputFocusRequests()
        if id != layout.focusedPaneID { guard admitWorkPanelChange() else { return } }
        do {
            try layout.focus(id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// These gates change presentation only. Background run/grant ownership
    /// remains registry-based so hiding a running chat does not cancel its tools.
    var canChangeWorkPanelPresentation: Bool {
        !isClosed && !hasConfirmationBlockingProjectRead && sourceSaveLossDrainTask == nil && !terminals.hasMarkedText &&
        projects?.editors.hasPendingClose != true && projects?.sourceSaves?.isBusy != true &&
        !chatStoreStorage.values.contains { $0.hasPendingBranchConfirmation } &&
        !(projects?.editors.panes.values.contains { pane in
            pane.buffers.contains { $0.copyExport.isBusy || $0.session.isComposing }
        } ?? false)
    }

    /// The visible tab controls use this exact admission predicate, so they do
    /// not look enabled while a native text-input composition would reject the
    /// corresponding action.
    var canInteractWithWorkPanel: Bool {
        canChangeWorkPanelPresentation && compositionIsClear()
    }

    var workPanelInteractionMessage: String {
        if !nativeInputIsClear || terminals.hasMarkedText {
            return "Finish text composition before changing work tabs."
        }
        if sourceSaveLossDrainTask != nil || projects?.sourceSaves?.isBusy == true {
            return "Wait for the current file save to finish before changing work tabs."
        }
        if hasPendingConfirmation || projects?.editors.hasPendingClose == true ||
            chatStoreStorage.values.contains(where: { $0.hasPendingBranchConfirmation }) {
            return "Finish or dismiss the current review before changing work tabs."
        }
        return "The workspace is still updating. Try changing work tabs again in a moment."
    }

    private func admitWorkPanelChange(reportingFailure: Bool = false) -> Bool {
        guard canChangeWorkPanelPresentation else {
            if reportingFailure { errorMessage = workPanelInteractionMessage }
            return false
        }
        let before = layout
        guard compositionIsClear(), layout == before, canChangeWorkPanelPresentation else {
            if reportingFailure { errorMessage = workPanelInteractionMessage }
            return false
        }
        return true
    }

    func isPaneVisible(_ id: UUID) -> Bool {
        guard !isClosed, layout.panes.contains(where: { $0.id == id }) else { return false }
        if layout.poppedPanes[id] != nil { return true }
        guard destination.paneKind != nil else { return false }
        if let maximizedPaneID, layout.panes.contains(where: { $0.id == maximizedPaneID }) {
            return id == maximizedPaneID
        }
        if isNewTabPagePresented || isPanelGalaxyPresented {
            if workPanelCompactMode || id != layout.workPanel.primaryPaneID { return false }
        }
        if isPanelSideChatPresented, id != sideChat?.parentPaneID,
           (workPanelCompactMode || id != layout.workPanel.primaryPaneID) { return false }
        if workPanelCompactMode && layout.isWorkPanelVisible {
            let mainIsFocused = layout.focusedPaneID == layout.workPanel.primaryPaneID
            return mainIsFocused ? id == layout.workPanel.primaryPaneID : id == layout.focusedPaneID
        }
        return id == layout.workPanel.primaryPaneID ||
            (layout.isWorkPanelVisible && (id == layout.workPanel.selectedTabID || id == layout.splitPaneID))
    }

    /// Geometry notification only: never changes IDs, selection, or focus requests.
    func setWorkPanelCompactMode(_ compact: Bool) {
        guard workPanelCompactMode != compact else { return }
        if compact { guard admitWorkPanelChange() else { return } }
        workPanelCompactMode = compact
        revokeHiddenBrowserAccess()
    }

    func selectWorkTab(id: UUID) {
        guard id != layout.workPanel.primaryPaneID, layout.workTabs.contains(where: { $0.id == id }),
              admitWorkPanelChange(reportingFailure: true) else { return }
        focus(id, reportingWorkPanelFailure: true)
    }

    var isWorkPanelShown: Bool { layout.isWorkPanelVisible || isPanelSideChatPresented }
    var canToggleWorkPanel: Bool { canInteractWithWorkPanel && (!layout.workTabs.isEmpty || sideChat != nil) }

    func setPanelCollapsed(_ collapsed: Bool) {
        let changesWorkTabs = !layout.workTabs.isEmpty && layout.workPanel.isPanelCollapsed != collapsed
        let hidesSideChat = collapsed && isPanelSideChatPresented
        let restoresSideChat = !collapsed && sideChat != nil && !isPanelSideChatPresented &&
            (sideChatHiddenWithWorkPanel || layout.workTabs.isEmpty)
        guard changesWorkTabs || hidesSideChat || restoresSideChat,
              admitWorkPanelChange(reportingFailure: true) else { return }
        do {
            if changesWorkTabs { try layout.setWorkPanelCollapsed(collapsed) }
            if collapsed {
                setNewTabPagePresented(false)
                setPanelGalaxyPresented(false)
                if hidesSideChat {
                    sideChatHiddenWithWorkPanel = true
                    setPanelSideChatPresented(false)
                    if layout.workTabs.isEmpty { setSummaryPanelCollapsed(true) }
                }
                focus(layout.workPanel.primaryPaneID)
            } else if restoresSideChat, let parentPaneID = sideChat?.parentPaneID {
                focus(parentPaneID)
                if isPaneVisible(parentPaneID) { setPanelSideChatPresented(true) }
            } else if let selected = layout.workPanel.selectedTabID {
                focus(selected)
            }
        } catch { errorMessage = error.localizedDescription }
    }

    func usePaneAsPrimary(_ id: UUID) {
        guard admitWorkPanelChange(reportingFailure: true) else { return }
        do {
            try layout.useAsPrimary(id)
            if layout.workPanel.isPanelCollapsed { try layout.setWorkPanelCollapsed(false) }
            focus(id)
        }
        catch { errorMessage = error.localizedDescription }
    }

    func togglePanePopOut(_ id: UUID) {
        guard admitWorkPanelChange(reportingFailure: true), layout.panes.contains(where: { $0.id == id }) else { return }
        let next: WorkspacePaneFrame?
        if layout.poppedPanes[id] != nil {
            next = nil
        } else {
            let parent = nativeWindowCloseAttachment?.currentWindow()?.frame
            next = WorkspacePaneFrame(x: (parent?.midX ?? 660) - 320, y: (parent?.midY ?? 480) - 230,
                                      width: 640, height: 460)
            guard next != nil else { return }
        }
        do {
            try layout.setPoppedPane(id, frame: next)
            if maximizedPaneID == id { maximizedPaneID = nil }
            focus(id)
        } catch { errorMessage = error.localizedDescription }
    }

    func restoreDockedPanePresentation() {
        guard let focused = layout.panes.first(where: { $0.id == layout.focusedPaneID }),
              let docked = try? WorkspaceLayout(panes: layout.panes, focusedPaneID: focused.id) else { return }
        layout = docked
        maximizedPaneID = nil
        destination = NavigationDestination(kind: focused.kind)
        errorMessage = "Some saved panes could not be placed. Fusion restored the default docked layout and kept their work open."
    }

    func recordPoppedPaneFrame(_ id: UUID, frame: WorkspacePaneFrame) {
        guard canChangeWorkPanelPresentation, let current = layout.poppedPanes[id], current != frame else { return }
        try? layout.setPoppedPane(id, frame: frame)
    }

    func toggleWorkbenchSplit(_ id: UUID) {
        guard admitWorkPanelChange(reportingFailure: true) else { return }
        do {
            try layout.setSplitPane(layout.splitPaneID == id ? nil : id)
            focus(layout.focusedPaneID)
        } catch { errorMessage = error.localizedDescription }
    }

    func snapPaneRight(_ id: UUID) {
        guard admitWorkPanelChange(reportingFailure: true) else { return }
        if layout.workPanel.primaryPaneID == id,
           let other = layout.workTabs.first(where: { $0.id != layout.splitPaneID }) {
            usePaneAsPrimary(other.id)
        }
        if layout.splitPaneID == id {
            do { try layout.setSplitPane(nil) }
            catch { errorMessage = error.localizedDescription; return }
        }
        focus(id)
    }

    func togglePaneMaximized(_ id: UUID) {
        guard layout.poppedPanes[id] == nil, layout.panes.contains(where: { $0.id == id }),
              admitWorkPanelChange(reportingFailure: true) else { return }
        let shouldMaximize = maximizedPaneID != id
        focus(id)
        maximizedPaneID = shouldMaximize ? id : nil
        revokeHiddenBrowserAccess()
    }

    private var hasResizableWorkbenchPane: Bool {
        layout.isWorkPanelVisible && maximizedPaneID == nil && !workPanelCompactMode &&
            layout.poppedPanes[layout.focusedPaneID] == nil && isPaneVisible(layout.focusedPaneID)
    }

    var canResizeWorkbenchPane: Bool { hasResizableWorkbenchPane && canInteractWithWorkPanel }

    func resizeWorkbenchPane(by direction: Int) {
        guard hasResizableWorkbenchPane,
              admitWorkPanelChange(reportingFailure: true) else { return }
        workbenchResizeRequest = (UUID(), direction)
    }

    func selectNextWorkTab() { cycleWorkTab(by: 1) }
    func selectPreviousWorkTab() { cycleWorkTab(by: -1) }
    private func cycleWorkTab(by offset: Int) {
        let tabs = layout.workTabs
        guard !tabs.isEmpty, admitWorkPanelChange(reportingFailure: true) else { return }
        let index = tabs.firstIndex { $0.id == layout.focusedPaneID }
            ?? tabs.firstIndex { $0.id == layout.workPanel.selectedTabID } ?? 0
        selectWorkTab(id: tabs[(index + offset + tabs.count) % tabs.count].id)
    }

    func requestClose(_ id: UUID) {
        guard !chatStoreStorage.values.contains(where: { $0.hasPendingBranchConfirmation }) else { return }
        guard pendingChange == nil, pendingProjectForget == nil, pendingProjectRemoval == nil, projects?.isConfirmingProfileRecovery != true,
              quitReviewID == nil, !isInputFrozen, !isCommittingLoss, !isClosed else { return }
        guard layout.panes.count > 1 else {
            errorMessage = "Keep at least one pane open. Choose another layout or open a new window."
            return
        }
        requestChange(.close(id), affected: [id])
    }

    /// Mirrors the synchronous admission checked by `requestPreset` so menus do
    /// not look actionable when a click would be rejected before any layout work begins.
    var canRequestLayoutPreset: Bool {
        !chatStoreStorage.values.contains(where: { $0.hasPendingBranchConfirmation }) &&
        pendingChange == nil && pendingProjectForget == nil && pendingProjectRemoval == nil &&
        projects?.isConfirmingProfileRecovery != true && quitReviewID == nil &&
        !isInputFrozen && !isCommittingLoss && !isClosed && compositionIsClear()
    }

    func requestPreset(_ preset: LayoutPreset) {
        guard canRequestLayoutPreset else { return }
        var next = layout
        next.apply(preset: preset)
        let remainingIDs = Set(next.panes.map(\.id))
        requestChange(.preset(preset), affected: Set(layout.panes.map(\.id)).subtracting(remainingIDs))
    }

    /// Keep the exact intent pending until AppKit ends its sheet, not SwiftUI's earlier onDismiss.
    func armNativeWindowCloseConfirmation(id: UUID, saving: Bool = false) -> Bool {
        guard nativeWindowSheetConfirmation == nil else { return false }
        guard let change = pendingChange, change.id == id,
              let lease = change.nativeWindowLeaseID ?? nativeWindowCloseAttachment?.ownerLeaseID, nativeWindowCloseLeaseIsCurrent(lease),
              let window = nativeWindowCloseAttachment?.currentWindow(), window.attachedSheet != nil else {
            errorMessage = "This close confirmation is no longer current. Review it and try again."
            return false
        }
        let token = NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification, object: nil)
            .filter { [weak window] notification in
                guard let window else { return false }
                return notification.object as? NSWindow === window
            }
            .first().sink { [weak self, weak window] _ in
                // Leave AppKit's end-sheet notification stack before retrying the native close.
                Task { @MainActor [weak self, weak window] in
                    self?.completeNativeWindowSheetConfirmation(id: id, lease: lease, window: window)
                }
            }
        nativeWindowSheetConfirmation = (id, lease, saving, token)
        return true
    }

    private func completeNativeWindowSheetConfirmation(id: UUID, lease: UUID, window: NSWindow?) {
        guard let confirmed = nativeWindowSheetConfirmation, confirmed.id == id, confirmed.lease == lease else { return }
        nativeWindowSheetConfirmation = nil
        guard pendingChange?.id == id else { return }
        guard (pendingChange?.nativeWindowLeaseID == nil || pendingChange?.nativeWindowLeaseID == lease), nativeWindowCloseLeaseIsCurrent(lease),
              let window, nativeWindowCloseAttachment?.currentWindow() === window,
              window.attachedSheet == nil else {
            cancelPendingChange(id: id)
            errorMessage = "Work changed while closing. Review it and try again."
            return
        }
        if confirmed.saving { savePendingChange(id: id) }
        else { confirmPendingChange(id: id) }
    }

    func confirmPendingChange(id: UUID? = nil) {
        #if FUSION_OFFLINE_QA_PROFILE
        Logger(subsystem: "com.obsidian-raven.fusion.qa", category: "NativeClose").notice("stage=confirm-enter pending=\(self.pendingChange != nil, privacy: .public)")
        #endif
        guard !isSavingUnsavedEditors, let change = pendingChange, id == nil || id == change.id else { return }
        nativeWindowSheetConfirmation = nil
        #if FUSION_OFFLINE_QA_PROFILE
        Logger(subsystem: "com.obsidian-raven.fusion.qa", category: "NativeClose").notice("stage=confirm-matched")
        #endif
        pendingChange = nil
        isConfirmingChange = false
        guard matches(change.snapshot), compositionIsClear() else {
            retryNativeClose = nil
            errorMessage = "Work changed after the confirmation opened. Review it and try again."
            return
        }
        perform(change.action, snapshot: change.snapshot)
    }

    /// Save only the captured dirty editors. A cancelled picker, uncertain writer or
    /// newer edit keeps every buffer open; a verified save may advance its baseline.
    func savePendingChange(id: UUID) {
        guard !isSavingUnsavedEditors, let change = pendingChange, change.id == id else { return }
        guard matches(change.snapshot), compositionIsClear() else {
            cancelPendingChange(id: id)
            errorMessage = "Work changed after the confirmation opened. Review it and try again."
            return
        }
        isSavingUnsavedEditors = true
        unsavedEditorSaveTask = Task { [weak self] in
            guard let self else { return }
            let saved = await self.saveEditorsBeforeClosing(change.snapshot, action: change.action) {
                self.pendingChange?.id == id && !self.isClosed && !self.isInputFrozen
            }
            self.unsavedEditorSaveTask = nil
            self.isSavingUnsavedEditors = false
            guard self.pendingChange?.id == id else { return }
            self.pendingChange = nil
            self.isConfirmingChange = false
            guard let saved else {
                self.retryNativeClose = nil
                self.errorMessage = self.errorMessage ?? "Save did not finish. Your unsaved editors remain open."
                return
            }
            self.perform(change.action, snapshot: saved)
        }
    }

    func waitForUnsavedEditorSave() async { await unsavedEditorSaveTask?.value }

    private func saveEditorsBeforeClosing(_ captured: LossSnapshot, action: PaneChangeAction?,
                                          isCurrent: @escaping @MainActor () -> Bool) async -> LossSnapshot? {
        var receipt = captured
        guard isCurrent(), matches(receipt), compositionIsClear() else { return nil }
        errorMessage = nil
        guard let owner = projects, receipt.editors != nil else { return receipt }
        let targetID: UUID?
        if case .tab(_, let id)? = action { targetID = id } else { targetID = nil }
        let targets = receipt.affectedPaneIDs.sorted { $0.uuidString < $1.uuidString }.flatMap { paneID in
            (owner.editors.pane(paneID: paneID)?.buffers ?? [])
                .filter { $0.isModified && (targetID == nil || $0.id == targetID) }
                .map { (paneID, $0.id) }
        }
        for (paneID, bufferID) in targets {
            guard isCurrent(), matches(receipt), compositionIsClear(), projects === owner,
                  let buffer = owner.editors.pane(paneID: paneID)?.buffers.first(where: { $0.id == bufferID }),
                  !buffer.copyExport.isBusy else { return nil }
            if buffer.document.source != nil && buffer.sourceStatus == .suppliedBytes {
                guard let saves = owner.sourceSaves, saves.canSave(bufferID: bufferID, paneID: paneID) else {
                    errorMessage = owner.isSourceSaveEligible(bufferID: bufferID, paneID: paneID)
                        ? "The source save is busy or needs review. Finish it, then try Save again."
                        : "This editor no longer has source access. Use Export Edited Copy to save a new file, then close it."
                    return nil
                }
                guard saves.save(bufferID: bufferID, paneID: paneID) else { return nil }
                _ = await saves.drain()
                guard saves.state == .saved, isCurrent(), projects === owner,
                      let prior = receipt.editors,
                      let refreshed = owner.editors.refreshCloseSnapshotAfterVerifiedSave(prior, bufferID: bufferID) else { return nil }
                receipt = receipt.replacingEditors(refreshed)
            } else {
                guard let pane = owner.editors.pane(paneID: paneID), let prior = receipt.editors else { return nil }
                let detached = buffer.sourceStatus == .detachedSnapshot
                let captured = receipt, selected = owner.selection, epoch = owner.createdFileAuthorityEpoch
                var savedEditors: EditorWindowStore.Snapshot?
                // Allow only this native verified baseline publication. All text,
                // siblings, project authority and non-editor receipts stay exact.
                let creationIsCurrent = {
                    guard isCurrent(), self.projects === owner, owner.canChooseFolder,
                          owner.selection == selected, owner.createdFileAuthorityEpoch == epoch,
                          self.compositionIsClear() else { return false }
                    if self.matches(captured) { return true }
                    guard let refreshed = owner.editors.refreshCloseSnapshotAfterVerifiedSave(prior,
                        bufferID: bufferID, createdFile: true) else { return false }
                    return self.matches(captured.replacingEditors(refreshed))
                }
                buffer.copyExport.dismissStatus()
                let receiveCreated: (VerifiedCreatedFile) -> Void = { created in
                    defer {
                        if let selected { owner.refreshMetadataAfterCreatedFile(created, selection: selected) }
                    }
                    guard isCurrent(), self.matches(captured), creationIsCurrent() else { return }
                    let adopted: Bool
                    if !detached, let selected, created.relativePath(in: selected.rootIdentity) != nil {
                        adopted = pane.adoptCreatedFile(created, bufferID: bufferID, selection: selected,
                            authorityEpoch: epoch, ownerIsCurrent: creationIsCurrent)
                    } else {
                        adopted = buffer.adoptCreatedCopy(created, isCurrent: creationIsCurrent)
                    }
                    guard adopted, creationIsCurrent() else { return }
                    savedEditors = owner.editors.refreshCloseSnapshotAfterVerifiedSave(prior,
                        bufferID: bufferID, createdFile: true)
                }
                if detached {
                    buffer.createDetachedFile(isCurrent: { creationIsCurrent() && self.matches(captured) }, onCreated: receiveCreated)
                } else {
                    buffer.createFile(isCurrent: { creationIsCurrent() && self.matches(captured) }, onCreated: receiveCreated)
                }
                guard case .created = await buffer.copyExport.waitForCompletion(), let savedEditors else { return nil }
                receipt = receipt.replacingEditors(savedEditors)
            }
            guard isCurrent(), matches(receipt), compositionIsClear() else { return nil }
        }
        return receipt
    }

    func cancelPendingChange(id: UUID? = nil) {
        guard id == nil || pendingChange?.id == id else { return }
        // Consume before Observation can reenter any cancellation state change.
        nativeWindowSheetConfirmation = nil
        clearBrowserInputFocusRequests()
        pendingChange = nil
        isConfirmingChange = false
        retryNativeClose = nil
    }

    private func paneMoveNeighbor(_ id: UUID, by offset: Int) -> UUID? {
        let primary = layout.workPanel.primaryPaneID
        // The primary slot is visually first even when its saved array position is different.
        let ordered = [primary] + layout.workTabs.map(\.id)
        guard (offset == -1 || offset == 1), let index = ordered.firstIndex(of: id),
              ordered.indices.contains(index + offset) else { return nil }
        let neighbor = ordered[index + offset]
        if id == primary || neighbor == primary {
            guard layout.isWorkPanelVisible, maximizedPaneID == nil,
                  layout.poppedPanes[id] == nil, layout.poppedPanes[neighbor] == nil else { return nil }
        }
        return neighbor
    }

    func canMovePane(_ id: UUID, by offset: Int) -> Bool {
        paneMoveNeighbor(id, by: offset) != nil && canInteractWithWorkPanel
    }

    func move(_ id: UUID, by offset: Int) {
        guard admitWorkPanelChange(reportingFailure: true),
              let neighbor = paneMoveNeighbor(id, by: offset),
              let destinationIndex = layout.panes.firstIndex(where: { $0.id == neighbor }) else { return }
        do {
            let primary = layout.workPanel.primaryPaneID
            if id == primary || neighbor == primary {
                let newPrimary = id == primary ? neighbor : id
                guard let sourceIndex = layout.panes.firstIndex(where: { $0.id == id }) else { return }
                var panes = layout.panes
                panes.swapAt(sourceIndex, destinationIndex)
                let split = layout.splitPaneID == newPrimary ? primary : layout.splitPaneID
                let oldPrimaryNeedsSelection = layout.focusedPaneID == primary && split != primary
                let selection = layout.workPanel.selectedTabID == newPrimary || oldPrimaryNeedsSelection
                    ? primary : layout.workPanel.selectedTabID
                let panel = try WorkspaceWorkPanel(primaryPaneID: newPrimary, selectedTabID: selection)
                layout = try WorkspaceLayout(panes: panes, focusedPaneID: layout.focusedPaneID,
                                             workPanel: panel, splitPaneID: split, poppedPanes: layout.poppedPanes)
            } else {
                try layout.move(id: id, to: destinationIndex)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func focusNextPane() {
        let index = layout.panes.firstIndex(where: { $0.id == layout.focusedPaneID }) ?? 0
        focus(layout.panes[(index + 1) % layout.panes.count].id)
    }

    func focusPreviousPane() {
        let index = layout.panes.firstIndex(where: { $0.id == layout.focusedPaneID }) ?? 0
        focus(layout.panes[(index + layout.panes.count - 1) % layout.panes.count].id)
    }

    func label(for pane: PaneInstance) -> String {
        let siblings = layout.panes.filter { $0.kind == pane.kind }
        guard siblings.count > 1, let index = siblings.firstIndex(where: { $0.id == pane.id }) else {
            return pane.kind.title
        }
        return "\(pane.kind.title) \(index + 1)"
    }

    private func hasDraft(_ id: UUID) -> Bool {
        !(chatStoreStorage[id]?.draft ?? draftStorage[id] ?? "").isEmpty || composerDrafts.contains { $0.paneID == id }
    }

    /// Internal commits remove only already-approved drafts while public input
    /// remains frozen. Do not briefly reopen the public setter to commit a close.
    private func replaceDraftStorage(_ newValue: [UUID: String], preservingAcknowledgedRevision paneID: UUID? = nil) {
        for id in Set(draftStorage.keys).union(newValue.keys) {
            if id != paneID, draftStorage[id].map({ Data($0.utf8) }) != newValue[id].map({ Data($0.utf8) }) {
                draftRevisions[id] = UUID()
            }
        }
        draftStorage = newValue
    }

    private func ensureEditorPanes() {
        guard !isClosed else { return }
        for pane in layout.panes where pane.kind == .code {
            do { _ = try projects?.editors.ensurePane(paneID: pane.id) }
            catch { errorMessage = error.localizedDescription }
        }
    }


    private func revokeHiddenBrowserAccess() {
        for (id, chat) in chatStoreStorage where !isPaneVisible(id) {
            let keepBrowser = browserOwner(for: id, requiresVisibleChat: false).map { owner in
                guard chat.isRunning else { return false }
                if openingBrowserFor == owner { return true }
                guard let paneID = browsers.visibleTab(for: owner, isVisible: self.isPaneVisible) else { return false }
                return browsers.session(for: paneID)?.isAgentOwned == true
            } ?? false
            chat.withdrawVisibleContextAuthority(keepingBrowser: keepBrowser)
        }
        if let session = browsers.agentSession, !isPaneVisible(session.paneID) {
            browsers.stopAgentAccess(keepSelectedTab: true, cancellingConsent: openingBrowserFor == nil)
            browserTransferReviews.cancel()
        }
    }

    func isCurrentBrowserTransfer(_ request: BrowserTransferRequest) -> Bool {
        guard !isClosed, !isInputFrozen,
              let session = browsers.sessions.values.first(where: {
                  $0.browserAuthority.sessionID == request.sessionID
              }), isPaneVisible(session.paneID) else { return false }
        return session.canApproveBrowserTransfer(request)
    }

    private func ownsBrowserTransfer(_ owner: NativeBrowserAuthority.TransferApprovalOwner) -> Bool {
        isPaneVisible(owner.paneID) && chatStoreStorage[owner.paneID]?.isRunning == true &&
            chatApprovalMode(for: owner.paneID) == owner.mode
    }

    private func configureBrowserCallbacks() {
        browsers.onCreateNewTab = { [weak self] sourceID in
            self?.openBrowserTab(from: sourceID, url: nil)
        }
        browsers.onOpenNewTab = { [weak self] sourceID, url in
            self?.openBrowserTab(from: sourceID, url: url)
        }
        browsers.onAgentTabAction = { [weak self] sourceID, action, tabID, url in
            guard let self else { throw NativeBrowserAuthority.Failure.unavailable }
            return try self.prepareBrowserTabAction(from: sourceID, action: action, tabID: tabID, url: url)
        }
        browsers.onAgentResize = { [weak self] sourceID, width, height in
            guard let self else { throw NativeBrowserAuthority.Failure.unavailable }
            try self.resizeBrowser(from: sourceID, width: width, height: height)
        }
        browsers.onTransferReview = { [weak self] request in
            guard let self, !self.hasPendingConfirmation, self.isCurrentBrowserTransfer(request) else { return false }
            let run = self.browsers.sessions.values.first {
                $0.browserAuthority.sessionID == request.sessionID && $0.browserAuthority.run?.id == request.runID
            }?.browserAuthority.run
            let owner = run?.transferApprovalOwner
            if let owner, !self.ownsBrowserTransfer(owner) { return false }
            // Saving still presents the destination picker. The staged download
            // stays private until the person chooses where to put it.
            let mode: NativeAgentApprovalMode = request.kind == .download && run?.grant.tabScoped == true
                ? .approveForMe : .askForApproval
            return await self.browserTransferReviews.request(request, approvalMode: mode) { [weak self] in
                guard let self, self.isCurrentBrowserTransfer(request) else { return false }
                guard let owner else { return true }
                return self.ownsBrowserTransfer(owner)
            }
        }
    }

    private func openBrowserTab(from sourceID: UUID, url: URL?, initiatedByAgent: Bool = false) {
        guard !isClosed, !isInputFrozen, isPaneVisible(sourceID),
              browsers.session(for: sourceID) != nil else { return }
        if let url, case .failure = LocalPreviewURLPolicy.validate(url) { return }
        let owner = browsers.owner(of: sourceID)
        let inheritsPrivateStorage = browsers.session(for: sourceID)?.isAgentOwned == true
        let opened = initiatedByAgent
            ? try? addAgentBrowser(owner: owner)
            : addPane(.browser, browserOwner: owner, privateBrowser: inheritsPrivateStorage)
        guard let paneID = opened, let session = browsers.session(for: paneID) else { return }
        if let url { session.navigate(to: url.absoluteString) }
        else { focusActiveBrowserAddress() }
    }

    private func prepareBrowserTabAction(from sourceID: UUID, action: String, tabID: UUID?,
                                         url: URL?) throws -> NativeBrowserTabAction {
        guard !isClosed, !isInputFrozen, isPaneVisible(sourceID),
              let session = browsers.session(for: sourceID),
              let run = session.browserAuthority.run,
              let documentID = session.browserAuthority.documentID else {
            throw NativeBrowserAuthority.Failure.accessRequired
        }
        guard let owner = browsers.owner(of: sourceID) else {
            throw NativeBrowserAuthority.Failure.accessRequired
        }
        let owned = browsers.agentTabs(for: owner)
        if action == "list" {
            let visibleToAgent = owned.contains(sourceID) ? owned : owned + [sourceID]
            let tabs = visibleToAgent.map { paneID -> [String: Any] in
                var entry: [String: Any] = ["tabId": paneID.uuidString.lowercased(),
                    "title": "Browser tab", "current": paneID == sourceID,
                    "owner": owned.contains(paneID) ? "agent" : "person"]
                // Other tabs have separate access grants; disclose only their identity.
                if paneID == sourceID {
                    let title = session.title ?? "Browser tab"
                    entry["title"] = title.utf8.count <= 1_024 ? title : "Browser tab"
                    if let url = session.currentURL { entry["url"] = url.absoluteString }
                }
                return entry
            }
            let data = try JSONSerialization.data(withJSONObject: ["tabs": tabs], options: [.sortedKeys])
            return NativeBrowserTabAction(output: String(decoding: data, as: UTF8.self))
        }
        guard ["new", "select", "close"].contains(action),
              action == "new" || tabID.map(owned.contains) == true,
              action != "close" || tabID == sourceID else { throw NativeBrowserAuthority.Failure.accessRequired }
        if action == "new", layout.agentBrowserCount(for: owner.layoutOwner) >= WorkspaceBrowserStore.maximumAgentTabsPerChat {
            throw NativeBrowserAgentTabError.tabLimitReached
        }
        return NativeBrowserTabAction(output: "", afterDelivery: { [weak self, weak session] in
            guard let self, let session, !self.isClosed, !self.isInputFrozen,
                  self.browsers.session(for: sourceID) === session, self.isPaneVisible(sourceID),
                  session.browserAuthority.run == run,
                  session.browserAuthority.documentID == documentID else { return }
            let currentTabs = self.browsers.agentTabs(for: owner)
            guard self.browsers.owner(of: sourceID)?.matches(owner) == true else { return }
            if let tabID, !currentTabs.contains(tabID) { return }
            if action == "select", tabID == sourceID { return }
            self.browsers.stopAgentAccess(keepSelectedTab: true)
            switch action {
            case "new": self.openBrowserTab(from: sourceID, url: url, initiatedByAgent: true)
            case "select": if let tabID { self.selectWorkTab(id: tabID) }
            case "close": if let tabID { self.requestClose(tabID) }
            default: break
            }
        })
    }

    private func resizeBrowser(from sourceID: UUID, width: Int, height: Int) throws {
        guard !isClosed, !isInputFrozen, canInteractWithWorkPanel, isPaneVisible(sourceID),
              let session = browsers.session(for: sourceID),
              let window = session.webView.window, window.isVisible else {
            throw NativeBrowserAuthority.Failure.unavailable
        }
        var ancestor: NSView? = session.webView
        while let view = ancestor {
            if let container = view as? NativePaneScrollView.PaneScrollContainer {
                guard container.resizeBrowserViewport(workspace: self, paneID: sourceID,
                    webView: session.webView, size: NSSize(width: width, height: height)) else {
                    throw NativeBrowserDOMEngineError.unsupportedControl
                }
                return
            }
            ancestor = view.superview
        }
        throw NativeBrowserDOMEngineError.unsupportedControl
    }

    private func ensureBrowserPanes() {
        configureBrowserCallbacks()
        guard !isClosed else { return }
        let retainedIDs = layout.panes.filter { $0.kind == .browser }.map(\.id)
        let removedIDs = Set(browsers.sessions.keys).subtracting(retainedIDs)
        for id in removedIDs { agentBrowserReturns[id] = nil }
        browsers.retire(paneIDs: removedIDs)
        for id in retainedIDs {
#if FUSION_CHATSTORE_69E_QA_PROFILE
            let needsQAWebPage = browsers.session(for: id) == nil
#endif
            if let session = browsers.ensureSession(for: id) {
#if FUSION_CHATSTORE_69E_QA_PROFILE
                if needsQAWebPage { NativeChatStore69EQA.loadBrowserFixture(session) }
#endif
                session.onUserNavigation = { [weak self] in
                    guard let self, self.browsers.owner(of: id) == nil else { return }
                    let focused = self.browserOwner(for: self.layout.focusedPaneID)
                    let nearby = self.layout.panes.compactMap { self.browserOwner(for: $0.id) }
                    if let owner = focused ?? (nearby.count == 1 ? nearby.first : nil) {
                        self.browsers.associate(id, with: owner)
                    }
                }
                session.isBrowserAgentVisible = { [weak self, weak session] in
                    guard let self, let session, !self.isClosed, !self.isInputFrozen,
                          self.browsers.session(for: id) === session, self.isPaneVisible(id),
                          let window = session.webView.window else { return false }
                    if let owner = self.browsers.owner(of: id) {
                        guard let current = self.browserOwner(for: owner.paneID, requiresVisibleChat: !session.isAgentOwned,
                                                              sideChatID: owner.sideChatID),
                              owner.matches(current)
                        else { return false }
                    }
                    return window.isVisible && !window.isMiniaturized
                }
            }
        }
    }

    private struct BrowserOpeningScope: Equatable {
        let mode: NativeAgentApprovalMode
        let project: ProjectSelectionContext?
    }

    private func browserOpeningScope(from chat: NativeChatPaneStore, parent id: UUID) -> BrowserOpeningScope? {
        if chatStoreStorage[id] === chat {
            return .init(mode: chatApprovalMode(for: id), project: chatAgentProject(for: chat)?.selection)
        }
        guard let sideChat, sideChat.parentPaneID == id, sideChat.pane === chat else { return nil }
        return .init(mode: chatApprovalMode(for: sideChat.modelKey),
                     project: chatAgentProject(for: chat.sideExtensionProject)?.selection)
    }

    private func addAgentBrowser(owner: WorkspaceBrowserStore.ChatOwner?,
                                 reusing reusablePaneID: UUID? = nil) throws -> UUID {
        guard let owner else { throw NativeBrowserAuthority.Failure.accessRequired }
        let focused = layout.focusedPaneID
        let canKeepFocus = !workPanelCompactMode && !isNewTabPagePresented && !isPanelGalaxyPresented &&
            !isPanelSideChatPresented && !isRavenSelected && destination.paneKind != nil &&
            (focused == layout.workPanel.primaryPaneID || focused == layout.splitPaneID || layout.splitPaneID == nil)
        let route = AgentBrowserReturn(owner: owner, priorWorkTab: layout.workPanel.selectedTabID,
                                       panelWasCollapsed: layout.workPanel.isPanelCollapsed, sideChatID: owner.sideChatID)
        let paneID: UUID
        if let reusablePaneID {
            guard admitWorkPanelChange() else { throw NativeBrowserAuthority.Failure.unavailable }
            var next = layout
            if canKeepFocus, reusablePaneID != next.workPanel.primaryPaneID {
                if focused == next.workPanel.primaryPaneID || focused == next.splitPaneID {
                    if reusablePaneID != next.splitPaneID { try next.selectWorkTab(reusablePaneID) }
                    else if next.workPanel.isPanelCollapsed { try next.setWorkPanelCollapsed(false) }
                } else if reusablePaneID != next.splitPaneID {
                    try next.setSplitPane(reusablePaneID)
                }
                try next.focus(focused)
            }
            try browsers.reuseForAgentOpening(reusablePaneID, owner: owner)
            paneID = reusablePaneID
            layout = next
            ensureBrowserPanes()
        } else {
            guard layout.agentBrowserCount(for: owner.layoutOwner) < WorkspaceBrowserStore.maximumAgentTabsPerChat else {
                throw NativeBrowserAgentTabError.tabLimitReached
            }
            guard let added = addPane(.browser, browserOwner: owner, privateBrowser: true,
                                      preserveCurrentFocus: canKeepFocus, agentBrowser: true) else {
                throw NativeBrowserAuthority.Failure.unavailable
            }
            paneID = added
        }
        if canKeepFocus {
            maximizedPaneID = nil
            agentBrowserReturns[paneID] = nil
        } else {
            // Keep the original panes and their drafts when only one fits.
            isRavenSelected = false
            setNewTabPagePresented(false)
            setPanelGalaxyPresented(false)
            setPanelSideChatPresented(false)
            agentBrowserReturns[paneID] = route
            if reusablePaneID != nil { focus(paneID) }
        }
        return paneID
    }

    private func browserOpening(from chat: NativeChatPaneStore, parent id: UUID, text: String,
                                existing: NativeBrowserSendTarget?) -> NativeBrowserSendTarget? {
        let sideChatID = sideChat?.pane === chat ? chat.paneID : nil
        guard !isClosed, !isInputFrozen, let owner = browserOwner(for: id, sideChatID: sideChatID),
              let scope = browserOpeningScope(from: chat, parent: id) else { return nil }
        let review = chat.browserNavigationReview
        let isCurrent: @MainActor @Sendable () -> Bool = { [weak self, weak chat] in
            guard let self, let chat, chat.isRunning, !self.isClosed, !self.isInputFrozen,
                  self.browserOpeningScope(from: chat, parent: id) == scope,
                  let current = self.browserOwner(for: id, requiresVisibleChat: false,
                                                  sideChatID: sideChatID) else { return false }
            return owner.matches(current)
        }
        let openAgentTab: @MainActor @Sendable (Bool) throws -> LocalPreviewSession = { [weak self] newTab in
            guard let self, isCurrent(), let current = self.browserOwner(for: id, requiresVisibleChat: false, sideChatID: sideChatID) else {
                throw NativeRuntimeError.cancelled
            }
            self.openingBrowserFor = current
            defer { self.openingBrowserFor = nil }
            let reuse: UUID?
            if newTab {
                reuse = nil
            } else {
                reuse = self.browsers.reusableTab(for: current, preferred: self.layout.workPanel.selectedTabID,
                    allowBorrowing: self.layout.userPaneCount < WorkspaceLayout.maximumPaneCount)
            }
            if reuse == nil { try self.browsers.requireAgentOpeningAvailable() }
            let paneID = try self.addAgentBrowser(owner: current, reusing: reuse)
            guard let tab = self.browsers.session(for: paneID) else {
                throw NativeBrowserAuthority.Failure.unavailable
            }
            if reuse == nil { try self.browsers.reserveAgentPane(paneID, preservingConsent: true) }
            return tab
        }
        let tabController = NativeBrowserAgentTabController(
            openTab: openAgentTab,
            listTabs: { [weak self] in
                guard let self, isCurrent(), let current = self.browserOwner(for: id, requiresVisibleChat: false, sideChatID: sideChatID) else { return [] }
                let owned = self.browsers.agentTabs(for: current)
                let active = self.browsers.agentPaneID.flatMap { id -> UUID? in
                    if owned.contains(id) { return id }
                    guard self.browsers.owner(of: id)?.matches(current) == true,
                          let session = self.browsers.session(for: id), session.isBrowserAgentVisible(),
                          session.browserAuthority.grant != nil else { return nil }
                    return id
                }
                let activeID = active ?? self.layout.workPanel.selectedTabID.flatMap { owned.contains($0) ? $0 : nil }
                    ?? owned.last
                let visibleToAgent = owned + (active.flatMap { owned.contains($0) ? nil : [$0] } ?? [])
                return visibleToAgent.compactMap { tabID in
                    guard let session = self.browsers.session(for: tabID) else { return nil }
                    let rawTitle = session.title?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let title = (rawTitle?.isEmpty == false ? rawTitle! : "Browser tab")
                    return NativeBrowserAgentTabEntry(
                        tabID: tabID,
                        title: title,
                        url: session.currentURL?.absoluteString,
                        isCurrent: tabID == activeID,
                        isPersonOwned: !owned.contains(tabID)
                    )
                }
            },
            selectTab: { [weak self] tabID in
                guard let self, isCurrent(), let current = self.browserOwner(for: id, requiresVisibleChat: false, sideChatID: sideChatID) else {
                    throw NativeRuntimeError.cancelled
                }
                let owned = self.browsers.agentTabs(for: current)
                guard owned.contains(tabID), let session = self.browsers.session(for: tabID) else {
                    throw self.browsers.wasClosedAgentTab(tabID, for: current)
                        ? NativeBrowserAgentTabError.closedTab
                        : NativeBrowserAgentTabError.foreignTab
                }
                try session.browserAuthority.requireAgentControl()
                self.openingBrowserFor = current
                defer { self.openingBrowserFor = nil }
                try self.browsers.reserveAgentPane(tabID, preservingConsent: true)
                let focused = self.layout.focusedPaneID
                if self.layout.workPanel.selectedTabID != tabID {
                    self.selectWorkTab(id: tabID)
                    if focused == id, self.isPaneVisible(id) { self.focus(id) }
                }
                return session
            },
            closeTab: { [weak self] tabID in
                guard let self, isCurrent(), let current = self.browserOwner(for: id, requiresVisibleChat: false, sideChatID: sideChatID) else {
                    throw NativeRuntimeError.cancelled
                }
                let owned = self.browsers.agentTabs(for: current)
                guard owned.contains(tabID) else {
                    throw self.browsers.wasClosedAgentTab(tabID, for: current)
                        ? NativeBrowserAgentTabError.closedTab
                        : NativeBrowserAgentTabError.foreignTab
                }
                self.openingBrowserFor = current
                defer { self.openingBrowserFor = nil }
                self.requestClose(tabID)
                let remaining = self.browsers.agentTabs(for: current)
                guard let nextID = remaining.last, let nextSession = self.browsers.session(for: nextID) else {
                    return nil
                }
                try? self.browsers.reserveAgentPane(nextID, preservingConsent: true)
                let focused = self.layout.focusedPaneID
                if self.layout.workPanel.selectedTabID != nextID {
                    self.selectWorkTab(id: nextID)
                    if focused == id, self.isPaneVisible(id) { self.focus(id) }
                }
                return nextSession
            },
            isTabOpen: { [weak self] tabID in
                guard let self, isCurrent(), let current = self.browserOwner(for: id, requiresVisibleChat: false, sideChatID: sideChatID) else { return false }
                return self.browsers.owner(of: tabID)?.matches(current) == true && self.browsers.session(for: tabID)?.isTornDown == false
            }
        )
        return NativeBrowserSendTarget(transferApprovalOwner: .init(paneID: id, mode: scope.mode), existing: existing,
            consent: { permit in
                NativeBrowserNavigationConsent(mode: scope.mode, userMessage: text,
                    projectAddresses: [], review: review) {
                        permit.authorize() && isCurrent()
                    }
            }, tabs: tabController) {
                try openAgentTab(false)
            }
    }

    private func ensureChatPanes() {
        guard !isClosed else { return }
        let retainedIDs = Set(layout.panes.filter { $0.kind == .chat }.map(\.id))
        if let ownedSide = sideChat ?? lastClosedSideChat?.side, !retainedIDs.contains(ownedSide.parentPaneID) { closeSideChat() }
        let removedIDs = chatStoreStorage.keys.filter { !retainedIDs.contains($0) }
        for id in removedIDs {
            if let retired = chatStoreStorage.removeValue(forKey: id) {
                retired.inputBlockWillBegin = {}
                retired.closePresentation()
            }
        }
        for id in retainedIDs where chatStoreStorage[id] == nil {
#if FUSION_QA_PROFILE && FUSION_QA_DEVICE_LINK
            let runtime: any NativeChatRuntime = NativeProviderRoutingRuntime(local: makeChatRuntime(),
                preparedSubscriptions: [.codex, .claude], resolve: { kind, ticket in
                    NativeDeviceLinkQAEngine.subscriptionRuntime(kind: kind, ticket: ticket)
                })
#elseif FUSION_CHATSTORE_69E_QA_PROFILE
            let runtime: any NativeChatRuntime = makeChatRuntime()
#else
            let runtime: any NativeChatRuntime = NativeProviderRoutingRuntime(local: makeChatRuntime(),
                preparedSubscriptions: [.codex, .claude], resolve: { [weak self] kind, ticket in
                self?.subscriptionRuntime?(kind, ticket)
            })
#endif
            weak var source: NativeChatPaneStore?
            let chat = NativeChatPaneStore(
                paneID: id,
                runtime: runtime,
                provider: chatProvider,
                branchInputAdmission: { [weak self] phase in
                    guard let self else { return false }
                    let confirmationID: UUID?
                    switch phase {
                    case .request: confirmationID = nil
                    case .confirmation(let id): confirmationID = id
                    }
                    return self.canUseChatLibrary && !self.quickOpen.isPresented &&
                        self.chatStoreStorage[id] != nil && self.layout.focusedPaneID == id &&
                        self.isPaneVisible(id) && self.compositionIsClear() &&
                        !self.isPreparingChatProjectAccess(paneID: id) &&
                        !self.hasPendingConfirmation(excludingBranchConfirmationID: confirmationID)
                },
                configuration: { [weak self] in
                    guard let self, let source, !self.isClosed else { throw NativeRuntimeError.cancelled }
                    return try self.currentChatConfiguration(for: source)
                },
                configurationForObservation: { [weak self] in
                    guard let self, let source, !self.isClosed else { throw NativeRuntimeError.cancelled }
                    // Summary calls have no project capability. Observe the
                    // original model and account here; the full grant/catalog
                    // validation runs separately before every durable handoff.
                    return try self.currentChatConfiguration(for: source, checkProjectCatalog: false)
                },
                invalidateContextProof: { [weak self] configuration in
                    guard let self else { return false }
                    // Withdrawal belongs to the captured request, including after
                    // a pane switch or close has stopped presentation.
                    return try await self.invalidateChatContextProof(configuration)
                },
                prepareBranchSelection: { [weak self] in
                    guard let self, !self.isClosed else { throw NativeModelConnectionError.notConfigured }
                    guard let choices = self.chatModelChoices else { return { _ in } }
                    guard let library = self.chatLibrary, let thread = self.chatStoreStorage[id]?.selectedThreadID else {
                        throw NativeModelConnectionError.notConfigured
                    }
                    try choices.initializeLibrary(library)
                    return try choices.prepareBranch(from: .init(ownerID: library.ownerID, threadID: thread))
                },
                workspaceBinding: { [weak self] in
                    guard let self, let chat = source, !self.isClosed, !self.isInputFrozen else { return nil }
                    if self.chatStoreStorage[id] === chat, self.isPreparingChatProjectAccess(paneID: id) {
                        throw NativeRuntimeError.projectAccessPreparing
                    }
                    if let loss = self.lostChatProjectAccess(for: chat) {
                        throw NativeChatProjectSendError(message: loss.message)
                    }
                    guard let projects = self.chatAgentProject(for: chat) else { return nil }
                    let selection = projects.selection
#if FUSION_QA_PROFILE && FUSION_QA_DEVICE_LINK
                    guard NativeDeviceLinkQAEngine.isFixtureProject(selection, under: NativeQAProfile.configuration.root) else { return nil }
#elseif FUSION_CHATSTORE_69E_QA_PROFILE
                    guard NativeQAProfile.isChatstoreFixtureProject(selection) else { return nil }
#endif
                    guard let key = self.chatAccessKey(for: chat),
                          let library = self.chatLibrary else { return nil }
                    let generation = chat.selectionGeneration
                    let threadID = chat.selectedThreadID
                    let reads = self.concurrentChatProject(for: chat)?.reads
                    let access = self.agentAccess(for: chat)
                    return try access.binding(selection: selection) { [weak self, weak projects, weak chat, weak library] in
                        guard let self, let projects, let chat, let library else { return false }
                        let ownsPresentation = self.chatStoreStorage[id] === chat && self.chatAccessKey(for: id) == key
                        let ownsRun = threadID.map { library.runPresentation(threadID: $0) === chat } == true
                        return !self.isClosed && !self.isInputFrozen && self.isCurrentChatProjectOwner(projects) &&
                            (ownsRun || self.chatAgentProject(for: chat) === projects) &&
                            self.chatLibrary === library && (ownsPresentation || ownsRun) &&
                            chat.selectedThreadID == threadID && chat.selectionGeneration == generation &&
                            self.chatAccess.access(for: key, fallback: reads) === access &&
                            projects.selection == selection && projects.phase == .idle &&
                            self.layout.panes.contains { $0.id == id && $0.kind == .chat }
                    }
                },
                claudeAgentFallback: { [weak self] threadID, generation in
                    guard let self, let chat = source,
                          chat.selectedThreadID == threadID, chat.selectionGeneration == generation,
                          let key = self.chatAccessKey(for: chat) else { return }
                    self.chatAccess.disconnect(key)
                },
                browserBinding: { [weak self] in
                    guard let self, let source, self.chatStoreStorage[id] === source,
                          !self.isClosed, !self.isInputFrozen,
                          let owner = self.browserOwner(for: id),
                          let paneID = self.browsers.visibleTab(for: owner, preferred: self.layout.workPanel.selectedTabID,
                                                                isVisible: self.isPaneVisible)
                    else { return nil }
                    return try self.browsers.target(for: paneID, owner: owner, approvalOwner: .init(
                        paneID: id, mode: self.chatApprovalMode(for: id)))
                },
                browserOpening: { [weak self] userMessage, existing in
                    guard let source else { return nil }
                    return self?.browserOpening(from: source, parent: id, text: userMessage, existing: existing)
                },
                browserPanePresent: { [weak self] in
                    self?.layout.panes.contains(where: { $0.kind == .browser }) == true
                },
                library: chatLibrary,
                requiresDurableLibrary: true,
                draftAdmission: { [weak self] text in self?.canAdmitComposerText(text, paneID: id) == true },
                draftDidChange: { [weak self] draft in self?.recordChatDraft(draft, paneID: id) },
                prepareComposerSubmission: { [weak self] submission in
                    guard let self else { throw NativeRuntimeError.cancelled }
                    try await self.prepareComposerSubmission(submission, paneID: id)
                },
                commitComposerSubmission: { [weak self] submission in
                    self?.commitComposerSubmission(submission, paneID: id)
                },
                initialSelection: initialChatSelections.removeValue(forKey: id) ??
                    (isLinkedPhoneWorkspace ? .restored(nil) : .freshDefault),
                selectionDidChange: { [weak self] in self?.chatSelectionDidChange(paneID: id) },
                composerMemoryVaultAccess: composerMemoryVaultAccess
            )
            source = chat
            attachQuietNamedServerLimitRefresh(to: chat)
            chat.queueRetryAfterCleanup = { [weak self, weak chat] replyID in
                guard let self, let chat, self.chatStoreStorage[id] === chat,
                      self.canRetryFocusedChat, chat.canQueueRetryAfterCleanup else { return }
                self.queueChatSend(chat, paneID: id, retry: true, replyID: replyID)
            }
            chat.projectSendBlock = { [weak self, weak chat] in
                guard let self, let chat else { return nil }
                return self.lostChatProjectAccess(for: chat)?.message
            }
            chat.composerAttachmentsDidChange = { [weak self] in
                self?.noteComposerAttachmentsChanged(paneID: id)
            }
            chat.composerAttachmentAdmission = { [weak self] in self?.canAcceptChatDraftMutation == true }
            chat.inputBlockWillBegin = { [weak self, weak chat] in
                guard let self, let chat, self.chatStoreStorage[id] === chat else { return }
                self.clearBrowserInputFocusRequests()
            }
            chat.currentExtensionApprovalMode = { [weak self, weak chat] in
                guard let self, let chat, let library = self.chatLibrary,
                      let threadID = chat.selectedThreadID else { return nil }
                if chat.threadProject != nil { return self.effectiveProjectApprovalMode(for: chat) ?? .askForApproval }
                let key = NativeChatModelSelectionKey(ownerID: library.ownerID, threadID: threadID)
                guard !self.chatAccess.access(for: key).requiresApprovalForSession else { return nil }
                return self.chatApprovalMode(for: key)
            }
            chat.prepareBranchProjectAccess = { [weak self] in
                self?.prepareBranchProjectAccess(paneID: id) ?? { _ in }
            }
            chatStoreStorage[id] = chat
            if let draft = draftStorage[id], !draft.isEmpty { chat.draft = draft }
            chatSelectionDidChange(paneID: id)
        }
        schedulePresentationUpdate()
    }

    private func schedulePresentationUpdate() {
        guard presentationSession != nil, !isClosed, presentationUpdateTask == nil else { return }
        presentationUpdateTask = Task { [weak self] in
            guard let self else { return }
            self.presentationUpdateTask = nil
            self.recordPresentation()
        }
    }

    private func recordPresentation(allowClosed: Bool = false) {
        guard (!isClosed || allowClosed), let presentationSession else { return }
        guard presentationBindingReady else {
            // Loading/owner resolution cannot silently turn an unsaved raw
            // composer into a clean presentation flush. Do not publish guessed
            // selections or identities while the library is unavailable.
            presentationSession.recordUnboundDraft(hasText: !draftStorage.isEmpty || !unrecordedComposerPanes.isEmpty)
            return
        }
        let selections = layout.panes.filter { $0.kind == .chat }.map {
            WorkspaceChatSelection(paneID: $0.id,
                threadID: chatStoreStorage[$0.id]?.selectedThreadID ?? composerTargets[$0.id]?.threadID)
        }
        let admittedGrantID: ProjectGrantID?
        if case let .remembered(grantID, _) = sceneProjectSelection { admittedGrantID = grantID }
        else { admittedGrantID = nil }
        let rememberLayout = admittedGrantID != nil && projects?.selection?.grantID == admittedGrantID &&
            layout.projectArrangement != projectedProjectLayout
        if rememberLayout { projectedProjectLayout = nil }
        let attachmentIDs = Set(composerDrafts.compactMap(\.attachmentSnapshotID))
        pendingAttachmentSnapshots = pendingAttachmentSnapshots.filter { attachmentIDs.contains($0.key) }
        presentationSession.update(layout: layout, chatSelections: selections, composerDrafts: composerDrafts,
                                   attachmentSnapshots: pendingAttachmentSnapshots,
                                   retainedEditorDrafts: retainedEditorDrafts,
                                   projectSelection: sceneProjectSelection, hasUnrecordedDrafts: !unrecordedComposerPanes.isEmpty,
                                   rememberProjectLayout: rememberLayout)
    }

    func openKeptEditorDrafts() {
        guard let projects, canInteractWithWorkPanel else { return }
        for draft in retainedEditorDrafts where !openedEditorDrafts.contains(draft.id) {
            if !layout.panes.contains(where: { $0.kind == .code }) { add(.code) }
            guard let pane = layout.panes.first(where: { $0.id == draft.paneID && $0.kind == .code })
                    ?? layout.panes.first(where: { $0.kind == .code }) else { return }
            do {
                let editor = try projects.editors.ensurePane(paneID: pane.id)
                try editor.insert(draft.makeDocument(), displayName: draft.name)
                openedEditorDrafts.insert(draft.id)
                focus(pane.id)
            } catch {
                errorMessage = "Fusion could not open a kept draft. It is still available to try again."
                return
            }
        }
    }

    @discardableResult
    private func retireOpenedKeptDrafts(_ ids: Set<UUID>) -> [WorkspaceRetainedEditorDraft] {
        guard presentationSession?.canRetireKeptCopies == true else { return [] }
        let consumed = openedEditorDrafts.intersection(ids)
        let removed = retainedEditorDrafts.filter { consumed.contains($0.id) }
        if !removed.isEmpty {
            retainedEditorDrafts.removeAll { consumed.contains($0.id) }
            recordPresentation()
        }
        return removed
    }

    private func keepEditorDrafts() async -> Bool {
        let buffers = projects?.editors.panes.values.flatMap { pane in
            pane.buffers.filter(\.isModified).map { (pane.paneID, $0) }
        } ?? []
        return await keepEditorDrafts(buffers)
    }

    private func keepAndCloseAgentCommandTabs(_ tabs: [NativeAgentCommandTabBlocker], from owner: ProjectWindowStore,
                                             isCurrent: @MainActor () -> Bool) async throws {
        func currentTab(_ target: NativeAgentCommandTabBlocker) throws -> (EditorPaneStore, EditorBufferStore) {
            guard isCurrent(), !isClosed, !isInputFrozen, projects === owner,
                  target.windowID == owner.windowID,
                  let pane = owner.editors.panes[target.paneID],
                  let buffer = pane.buffers.first(where: { $0.id == target.bufferID }),
                  buffer.isModified, buffer.sourceGeneration == target.sourceGeneration,
                  buffer.document.revision == target.revision else {
                throw NativeAgentEditorMutationError.commandTabsChanged
            }
            return (pane, buffer)
        }
        let buffers = try tabs.map { target in
            let (pane, buffer) = try currentTab(target)
            return (pane.paneID, buffer)
        }
        guard await keepEditorDrafts(buffers) else {
            throw NativeAgentEditorMutationError.commandDraftsUnavailable
        }
        for target in tabs {
            let (pane, buffer) = try currentTab(target)
            guard case .confirmationRequired(let closeID) = try pane.requestClose(buffer.id),
                  pane.confirmDiscard(closeID) else { throw NativeAgentEditorMutationError.commandTabsChanged }
            // The exact edited bytes are now durable in Kept Drafts.
            openedEditorDrafts.remove(buffer.id)
        }
    }

    private func keepEditorDrafts(_ buffers: [(UUID, EditorBufferStore)]) async -> Bool {
        guard !buffers.isEmpty else { return true }
        guard let presentationSession, presentationBindingReady else { return false }
        do {
            let updated = try buffers.map { paneID, buffer in
                try WorkspaceRetainedEditorDraft(id: buffer.id, paneID: paneID, name: buffer.displayName,
                    bytes: buffer.document.bytesForExportedCopy(), format: buffer.document.baseline.format)
            }
            let ids = openedEditorDrafts.union(updated.map(\.id))
            let previous = retainedEditorDrafts
            retainedEditorDrafts = previous.filter { !ids.contains($0.id) } + updated
            recordPresentation()
            if await presentationSession.flush() { return true }
            retainedEditorDrafts = previous
            recordPresentation()
        } catch {}
        return false
    }

    func retryPresentationSave() {
        recordPresentation()
        presentationSession?.requestRetrySave()
    }

    func continueWithoutSavingPresentation() { presentationSession?.continueWithoutSaving() }

    private func recordChatDraft(_ draft: String, paneID: UUID) {
        guard canAcceptChatDraftMutation else { return }
        var updated = draftStorage
        if draft.isEmpty { updated.removeValue(forKey: paneID) }
        else { updated[paneID] = draft }
        replaceDraftStorage(updated)
        rememberComposer(paneID: paneID)
        schedulePresentationUpdate()
    }

    private func canAdmitComposerText(_ text: String, paneID: UUID) -> Bool {
        guard canAcceptChatDraftMutation else { return false }
        guard text.utf8.count <= WorkspaceComposerDraft.maximumTextBytes else {
            errorMessage = "The composer recovery limit is 512 KiB. The previous text is unchanged."
            return false
        }
        if !text.isEmpty, let target = composerTargets[paneID],
           !composerDrafts.contains(where: { $0.ownerID == target.ownerID && $0.paneID == paneID && $0.threadID == target.threadID }),
           composerDrafts.count >= WorkspacePresentationDocument.maximumDrafts {
            errorMessage = "This window has reached its saved draft limit. Clear a retained draft before starting another."
            return false
        }
        return true
    }

    private func rememberComposer(paneID: UUID, attachmentsChanged: Bool = false) {
        guard let chat = chatStoreStorage[paneID], let target = composerTargets[paneID] else {
            if !(draftStorage[paneID] ?? "").isEmpty || chatStoreStorage[paneID]?.composerAttachments.isEmpty == false {
                unrecordedComposerPanes.insert(paneID)
            }
            else { unrecordedComposerPanes.remove(paneID) }
            return
        }
        let old = composerDrafts.first { $0.paneID == paneID && $0.ownerID == target.ownerID && $0.threadID == target.threadID }
        let attachments = chat.composerAttachments
        let hasAttachments = !attachments.isEmpty || (!attachmentsChanged && old?.hasAttachments == true)
        do {
            var snapshotID = attachmentsChanged ? nil : old?.attachmentSnapshotID
            if presentationSession != nil, snapshotID == nil, !attachments.isEmpty {
                let id = UUID()
                pendingAttachmentSnapshots[id] = try NativeComposerAttachment.encodeDraft(attachments)
                snapshotID = id
            }
            let record: WorkspaceComposerDraft? = chat.draft.isEmpty && !hasAttachments ? nil : try .init(
                ownerID: target.ownerID, paneID: paneID, threadID: target.threadID, revision: chat.draftRevision,
                text: chat.draft, pendingUserMessageID: old?.revision == chat.draftRevision ? old?.pendingUserMessageID : nil,
                hasAttachments: hasAttachments, attachmentSnapshotID: snapshotID)
            composerDrafts.removeAll { $0.paneID == paneID && $0.ownerID == target.ownerID && $0.threadID == target.threadID }
            if let record { composerDrafts.append(record) }
            unrecordedComposerPanes.remove(paneID)
        } catch {
            unrecordedComposerPanes.insert(paneID)
            errorMessage = "This composer draft exceeds the recovery limit. Keep this window open and shorten or copy the text before closing."
        }
    }

    private func noteComposerAttachmentsChanged(paneID: UUID) {
        guard let chat = chatStoreStorage[paneID] else { return }
        if canAcceptChatDraftMutation { draftRevisions[paneID] = UUID() }
        if let threadID = chat.selectedThreadID {
            if chat.composerAttachments.isEmpty { composerAttachmentsByThread.removeValue(forKey: threadID) }
            else { composerAttachmentsByThread[threadID] = chat.composerAttachments }
        }
        rememberComposer(paneID: paneID, attachmentsChanged: true)
        schedulePresentationUpdate()
    }

    /// All selectedThreadID changes, including branch publication and deletion,
    /// pass through the pane's property observer into this owner-bound transition.
    private func chatSelectionDidChange(paneID: UUID) {
        if let notice = chatActionNotice, notice.scope.paneID == paneID, notice.scope != chatActionScope {
            chatActionNotice = nil
        }
        // Navigation closes an active Side Chat. The last already-closed pane
        // remains cached; Reopen requires returning to its unchanged owner/source.
        if let ownedSide = sideChat, ownedSide.parentPaneID == paneID,
           let parent = chatStoreStorage[paneID],
           parent.selectedThreadID != ownedSide.parentThreadID || parent.selectionGeneration != ownedSide.selectionGeneration {
            closeSideChat()
        }
        if chatModelChooserRequest?.paneID == paneID { chatModelChooserRequest = nil }
        if let owner = chatModelChooserPresentation, owner.paneID == paneID {
            retireChatModelChooserPresentation(owner.id)
        }
        if pendingFullAccessConfirmation?.paneID == paneID { pendingFullAccessConfirmation = nil }
        if fullAccessFolderHandoff?.request.paneID == paneID { fullAccessFolderHandoff = nil }
        guard let chat = chatStoreStorage[paneID], let library = chatLibrary, library.state == .ready else { return }
        guard presentationSession == nil || presentationSession?.ownerID == library.ownerID else {
            if !chat.draft.isEmpty { unrecordedComposerPanes.insert(paneID) }
            errorMessage = "Saved composer drafts belong to a different local library."
            return
        }
        presentationBindingReady = true
        let previous = composerTargets[paneID]
        if previous != nil { rememberComposer(paneID: paneID) }
        let initiallySelected = restoredComposerThreads.removeValue(forKey: paneID)
        let unavailable = chat.selectedThreadID == nil
            ? (chat.unavailableComposerThreadID ?? initiallySelected.flatMap { library.thread(id: $0) == nil ? $0 : nil })
            : nil
        // An unavailable chat anchors only its own retained draft. Empty
        // deletion must still persist an explicit fresh selection, not a
        // deleted UUID with no text to recover.
        let missing = unavailable.flatMap { threadID in
            composerDrafts.contains {
                $0.ownerID == library.ownerID && $0.paneID == paneID && $0.threadID == threadID
            } ? threadID : nil
        }
        let target = ComposerTarget(ownerID: library.ownerID, threadID: missing ?? chat.selectedThreadID)
        composerTargets[paneID] = target
        restoreRememberedProjectAccess(paneID: paneID)
        refreshGitAfterSameProjectChatSelection(paneID: paneID)
        if missing != nil { errorMessage = "This draft's original chat is unavailable. Its text is retained and will not be sent to another chat." }
        if previous == target { schedulePresentationUpdate(); return }
        var recoveredRecord = composerDrafts.first { $0.ownerID == target.ownerID && $0.paneID == paneID && $0.threadID == target.threadID }
        var text = recoveredRecord?.text ?? "", revision = recoveredRecord?.revision ?? UUID()
        if let record = recoveredRecord, let messageID = record.pendingUserMessageID, let threadID = record.threadID,
           let original = library.thread(id: threadID)?.messages.first(where: { $0.id == messageID }),
           original.role == .user,
           original.content.utf8.elementsEqual(record.text.trimmingCharacters(in: .whitespacesAndNewlines).utf8) {
            composerDrafts.removeAll { $0.key == record.key && $0.revision == record.revision }
            text = ""; revision = UUID()
            composerAttachmentsByThread.removeValue(forKey: threadID)
            recoveredRecord = nil
        } else if recoveredRecord == nil, previous == nil, let existing = draftStorage[paneID] {
            text = existing; revision = chat.draftRevision
        }
        chat.restoreComposerDraft(text, revision: revision)
        if missing == nil, let record = recoveredRecord, record.hasAttachments {
            let data = record.attachmentSnapshotID.flatMap { pendingAttachmentSnapshots[$0] ?? presentationSession?.attachmentSnapshot($0) }
            if let data, let attachments = try? NativeComposerAttachment.restoreDraft(data, ownerID: target.ownerID) {
                chat.restoreComposerAttachments(attachments)
            } else if let threadID = target.threadID, let attachments = composerAttachmentsByThread[threadID],
                      record.attachmentSnapshotID == nil {
                chat.restoreComposerAttachments(attachments)
            } else {
                chat.queuedSendMessage = "Fusion kept your draft. Attach its files again before sending."
            }
        } else if recoveredRecord == nil, let threadID = target.threadID, let attachments = composerAttachmentsByThread[threadID] {
            chat.restoreComposerAttachments(attachments)
        }
        var visible = draftStorage
        if text.isEmpty { visible.removeValue(forKey: paneID) } else { visible[paneID] = text }
        replaceDraftStorage(visible)
        rememberComposer(paneID: paneID)
        schedulePresentationUpdate()
    }

    private func transferFreshComposer(paneID: UUID, threadID: UUID) {
        guard let target = composerTargets[paneID], target.threadID == nil,
              let record = composerDrafts.first(where: { $0.ownerID == target.ownerID && $0.paneID == paneID && $0.threadID == nil }),
              let moved = try? WorkspaceComposerDraft(ownerID: target.ownerID, paneID: paneID, threadID: threadID,
                  revision: record.revision, text: record.text, hasAttachments: record.hasAttachments,
                  attachmentSnapshotID: record.attachmentSnapshotID) else { return }
        composerDrafts.removeAll { $0.key == record.key }
        composerDrafts.append(moved)
        // Prevent the selection callback from recreating the old fresh key.
        composerTargets[paneID] = ComposerTarget(ownerID: target.ownerID, threadID: threadID)
    }

    private func prepareComposerSubmission(_ submission: NativeChatPaneStore.ComposerSubmission, paneID: UUID) async throws {
        guard !isClosed, presentationSession == nil || presentationSession?.ownerID == submission.ownerID else {
            throw NativeRuntimeError.cancelled
        }
        if let index = composerDrafts.firstIndex(where: {
            $0.ownerID == submission.ownerID && $0.paneID == paneID && $0.threadID == submission.threadID &&
            $0.revision == submission.revision && $0.text.utf8.elementsEqual(submission.rawText.utf8)
        }) {
            composerDrafts[index] = try .init(ownerID: submission.ownerID, paneID: paneID,
                threadID: submission.threadID, revision: submission.revision, text: submission.rawText,
                pendingUserMessageID: submission.userMessageID,
                hasAttachments: composerDrafts[index].hasAttachments,
                attachmentSnapshotID: composerDrafts[index].attachmentSnapshotID)
        }
        guard let presentationSession else { return }
        recordPresentation()
        guard await presentationSession.flush() else { throw WorkspacePresentationStorageError.unavailable }
    }

    private func commitComposerSubmission(_ submission: NativeChatPaneStore.ComposerSubmission, paneID: UUID) {
        let consumed = composerDrafts.contains {
            $0.ownerID == submission.ownerID && $0.paneID == paneID && $0.threadID == submission.threadID &&
            $0.revision == submission.revision && $0.pendingUserMessageID == submission.userMessageID &&
            $0.text.utf8.elementsEqual(submission.rawText.utf8)
        }
        composerDrafts.removeAll {
            $0.ownerID == submission.ownerID && $0.paneID == paneID && $0.threadID == submission.threadID &&
            $0.revision == submission.revision && $0.pendingUserMessageID == submission.userMessageID &&
            $0.text.utf8.elementsEqual(submission.rawText.utf8)
        }
        if composerTargets[paneID] == ComposerTarget(ownerID: submission.ownerID, threadID: submission.threadID),
           let chat = chatStoreStorage[paneID] {
            // A canonical ACK may reduce the exact reviewed draft to empty
            // during Quit's freeze. Preserve only its loss-review version;
            // the pane's edit revision already advanced. Newer edits, another
            // key, or unproven consumption still invalidate the close receipt.
            let preservesReview = isInputFrozen && consumed && chat.draft.isEmpty &&
                draftStorage[paneID]?.utf8.elementsEqual(submission.rawText.utf8) == true
            var visible = draftStorage
            if chat.draft.isEmpty { visible.removeValue(forKey: paneID) } else { visible[paneID] = chat.draft }
            replaceDraftStorage(visible, preservingAcknowledgedRevision: preservesReview ? paneID : nil)
        } else if consumed, isClosed, draftStorage[paneID]?.utf8.elementsEqual(submission.rawText.utf8) == true {
            var visible = draftStorage; visible.removeValue(forKey: paneID)
            replaceDraftStorage(visible)
        }
        // This is a canonical ACK, not a user edit. Persist consumption even
        // during the global quit freeze or retained closed-window cleanup.
        recordPresentation(allowClosed: true)
    }

    private var canAcceptChatDraftMutation: Bool {
        !isClosed && !isInputFrozen && !isCommittingLoss
    }

    private func chatTarget() -> NativeChatPaneStore? {
        if let target = chatStoreStorage[layout.focusedPaneID] {
            destination = .chat
            return target
        }
        if let pane = layout.panes.first(where: { $0.kind == .chat }),
           let target = chatStoreStorage[pane.id] {
            focus(pane.id)
            return target
        }
        guard canAddPane else {
            errorMessage = "Close a pane before opening a Chat conversation."
            return nil
        }
        add(.chat)
        return chatStoreStorage[layout.focusedPaneID]
    }

    private static func chatMessage(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? "The local chat library could not complete that action."
    }

    private func retireAllChatPanes() -> Task<Void, Never> {
        let preparations = chatRunPresentations.filter(\.isPreparingChatSend)
        for chat in preparations { chat.cancel() }
        let detachedDrains = preparations.filter { chatStoreStorage[$0.paneID] !== $0 }.map { $0.drain() }
        let drains = chatStoreStorage.values.map { $0.closePresentation() } + detachedDrains + [closeSideChat()].compactMap { $0 }
        chatSelectionIntentID = nil
        chatSelectionTask?.cancel()
        let queued = queuedChatSends.values.compactMap(\.task)
        queued.forEach { $0.cancel() }
        queuedChatSends.removeAll()
        let mutations = Array(chatMutationTasks.values) + Array(chatDraftStartTasks.values) +
            queued + (chatSelectionTask.map { [$0] } ?? [])
        chatDraftStartTasks.values.forEach { $0.cancel() }
        chatDraftStartTasks.removeAll(keepingCapacity: false)
        chatDraftStarts.removeAll(keepingCapacity: false)
        chatSelectionTask = nil
        chatStoreStorage.removeAll(keepingCapacity: false)
        return Task {
            for drain in drains { await drain.value }
            for mutation in mutations { await mutation.value }
        }
    }

    func editPreviewCopy(paneID: UUID, previewID: UUID, documentID: UUID) {
        guard !hasPendingConfirmation, !isClosed, nativeCloseIsProtected(), compositionIsClear(),
              layout.panes.contains(where: { $0.id == paneID && $0.kind == .code }),
              let projects, let preview = projects.filePreview else { return }
        do {
            _ = try preview.editCopy(into: projects.editors, previewID: previewID,
                documentID: documentID, paneID: paneID)
            focus(paneID)
        } catch { errorMessage = error.localizedDescription }
    }

    func openPreviewInEditor(paneID: UUID, previewID: UUID, documentID: UUID,
                             isOriginCurrent: @escaping () -> Bool = { true }, sourceLine: Int? = nil) {
        guard isOriginCurrent(), !hasConfirmationBlockingProjectRead, !isInputFrozen, !isClosed, nativeCloseIsProtected(), compositionIsClear(),
              layout.panes.contains(where: { $0.id == paneID && $0.kind == .code }), let projects else { return }
        do {
            let buffer = try projects.openPreviewInEditor(previewID: previewID, documentID: documentID, paneID: paneID) { [weak self, weak projects] in
                guard let self, let projects else { return false }
                return isOriginCurrent() && self.projects === projects && !self.hasConfirmationBlockingProjectRead && !self.isInputFrozen && !self.isClosed &&
                    self.nativeCloseIsProtected() && self.compositionIsClear() &&
                    self.layout.panes.contains(where: { $0.id == paneID && $0.kind == .code })
            }
            if let sourceLine {
                _ = revealSourceLine(sourceLine, buffer: buffer, paneID: paneID, isOriginCurrent: isOriginCurrent)
            }
            guard isOriginCurrent(), self.projects === projects,
                  projects.editors.pane(paneID: paneID)?.selectedBuffer === buffer else { return }
            focus(paneID)
            requestCodeEditorReveal(paneID: paneID)
        } catch { errorMessage = error.localizedDescription }
    }

    func targetCodePaneID() -> UUID? {
        if layout.panes.contains(where: { $0.id == layout.focusedPaneID && $0.kind == .code }),
           isPaneVisible(layout.focusedPaneID) {
            return layout.focusedPaneID
        }
        return layout.panes.first(where: { $0.kind == .code && isPaneVisible($0.id) })?.id
    }

    var canPresentQuickOpen: Bool {
        guard let targetID = targetCodePaneID() else { return false }
        return canPresentQuickOpen(in: targetID)
    }

    var canActivateQuickOpenCommand: Bool {
        if isNewTabPagePresented { return canOpenFilesFromNewTab }
        if targetCodePaneID() != nil { return canPresentQuickOpen }
        return canOpenFilesFromNewTab && nativeCloseIsProtected() && !hasPendingConfirmation &&
            projects?.canRequestFilePreview == true
    }

    func activateQuickOpenCommand() {
        guard canActivateQuickOpenCommand else { return }
        if isNewTabPagePresented || targetCodePaneID() == nil {
            setPanelSideChatPresented(false)
            openFilesFromNewTab()
        } else {
            presentQuickOpen()
        }
    }

    var canOpenFilesFromNewTab: Bool {
        canInteractWithWorkPanel && projects?.selection != nil &&
            (layout.panes.contains { $0.kind == .code } || canAddPane)
    }

    func openFilesFromNewTab() {
        guard canOpenFilesFromNewTab, let owner = projects, let selection = owner.selection else { return }
        setNewTabPagePresented(false)
        if let pane = layout.panes.first(where: { $0.kind == .code }) { focus(pane.id) }
        else { add(.code) }
        guard let target = targetCodePaneID(), layout.focusedPaneID == target else { return }
        if canPresentQuickOpen {
            presentQuickOpen()
            return
        }
        let codePaneIDs = layout.panes.filter { $0.kind == .code }.map(\.id)
        Task { @MainActor [weak self, weak owner] in
            guard let self, let owner else { return }
            let isCurrent = {
                self.projects === owner && owner.selection == selection &&
                    self.layout.focusedPaneID == target && self.isPaneVisible(target) &&
                    self.layout.panes.filter { $0.kind == .code }.map(\.id) == codePaneIDs
            }
            guard isCurrent() else { return }
            // The root view may not have scheduled setup for the new Code pane yet.
            await owner.syncPanes(codePaneIDs)
            let ready = await owner.waitForPaneSetup(paneID: target, selection: selection)
            guard isCurrent() else { return }
            if ready { self.presentQuickOpen() }
            if !self.quickOpen.isPresented {
                self.errorMessage = "The editor is busy. Finish the current action, then try again."
            }
        }
    }

    func canPresentQuickOpen(in targetID: UUID) -> Bool {
        guard !isClosed, nativeInputIsClear, !terminals.hasMarkedText, !isInputFrozen, !hasPendingConfirmation,
              nativeCloseIsProtected(),
              isPaneVisible(targetID),
              layout.panes.contains(where: { $0.id == targetID && $0.kind == .code }),
              let owner = projects,
              let selection = owner.selection,
              owner.phase == .idle,
              owner.canRequestFilePreview,
              let tree = owner.trees[targetID],
              tree.context == ProjectTreeStore.Context(profileID: selection.profileID,
                  grantID: selection.grantID, grantRevision: selection.grantRevision,
                  rootIdentity: selection.rootIdentity),
              !tree.isResetting,
              let pane = owner.editors.pane(paneID: targetID),
              !pane.isRetired, !pane.isEditingSuspended else {
            return false
        }
        return true
    }

    func presentQuickOpen(fileReference: ChatFileReference? = nil, sourceLine: Int? = nil,
                          referenceIsCurrent: @escaping () -> Bool = { true }) {
        guard !quickOpen.isPresented, canPresentQuickOpen, compositionIsClear() else { return }
        if let keyWindow = NSApp?.keyWindow, poppedPaneWindows.values.contains(where: { $0.window === keyWindow }) {
            // The palette and its transient responder live in the workspace window.
            guard let window = sourceSaveWindow, window.isVisible, window.attachedSheet == nil else { return }
            window.makeKeyAndOrderFront(nil)
            guard window.isKeyWindow else { return }
        }
        guard canPresentQuickOpen, compositionIsClear(), let targetID = targetCodePaneID(),
              let owner = projects,
              let selection = owner.selection,
              let tree = owner.trees[targetID] else { return }
        clearBrowserInputFocusRequests()
        quickOpen.present(targetPaneID: targetID, owner: owner, tree: tree, selection: selection, workspace: self)
        if quickOpen.isPresented, let fileReference {
            quickOpen.bindFileReference(fileReference, sourceLine: sourceLine, isCurrent: referenceIsCurrent)
        }
        // SwiftUI mounts the palette after this command returns. Transfer focus
        // to a transient NSTextView now so fast typing does not edit the prior
        // document or lose the first typed characters before the palette mounts.
        if quickOpen.isPresented, let window = sourceSaveWindow, let presentationID = quickOpen.presentationID {
            guard (window.firstResponder as? any NSTextInputClient)?.hasMarkedText() != true else {
                quickOpen.dismiss()
                return
            }
            ensureTransientInputAttached(to: window)
            guard let transient = quickOpenTransientInput else {
                quickOpen.dismiss()
                return
            }
            transient.bind(workspace: self, window: window, presentationID: presentationID, targetPaneID: targetID)
            guard window.makeFirstResponder(transient) else {
                // A palette without an input owner must not silently discard typing.
                transient.unbind()
                quickOpen.dismiss()
                return
            }
        }
    }

    var canCreateNewFile: Bool {
        !hasPendingConfirmation && !isInputFrozen && !isClosed && canChangeWorkPanelPresentation &&
        compositionIsClear() && projects != nil && projects?.editors.isEditingSuspended == false &&
        nativeCloseIsProtected() && (layout.panes.contains { $0.kind == .code } || canAddPane)
    }

    /// A menu targets the focused Code pane, then an existing Code pane. A
    /// content action names its exact pane and cannot recreate a removed owner.
    func createNewFile(paneID requestedPaneID: UUID? = nil) {
        guard canCreateNewFile, admitWorkPanelChange(), let projects else { return }
        let target: UUID
        if let requestedPaneID {
            guard isPaneVisible(requestedPaneID), layout.panes.contains(where: { $0.id == requestedPaneID && $0.kind == .code }) else { return }
            target = requestedPaneID
        } else if layout.panes.contains(where: { $0.id == layout.focusedPaneID && $0.kind == .code }) {
            target = layout.focusedPaneID
        } else if let existing = layout.panes.first(where: { $0.kind == .code }) {
            target = existing.id
        } else {
            add(.code)
            guard let added = layout.panes.first(where: { $0.id == layout.focusedPaneID && $0.kind == .code }) else { return }
            target = added.id
        }
        focus(target)
        guard isPaneVisible(target), layout.focusedPaneID == target else { return }
        do {
            _ = try projects.editors.createUntitledDraft(paneID: target)
            errorMessage = nil
            focus(target)
        } catch { errorMessage = error.localizedDescription }
    }

    var focusedDocumentSaveTitle: String {
        focusedDraftTarget() == nil ? "Save" : "Create File…"
    }

    var swiftFormatAvailability: NativeSwiftFormatAvailability = .shared

    var focusedDocumentFormatUnavailableReason: String? {
        guard isPaneVisible(layout.focusedPaneID),
              layout.panes.contains(where: { $0.id == layout.focusedPaneID && $0.kind == .code }),
              let pane = projects?.editors.pane(paneID: layout.focusedPaneID),
              let buffer = pane.selectedBuffer else { return "Open a code document to format it." }
        guard !isClosed, !isInputFrozen, !hasPendingConfirmation, sourceSaveLossDrainTask == nil,
              !pane.isRetired, !pane.isEditingSuspended, pane.pendingClose == nil,
              buffer.session.permitsEditing, !buffer.session.isComposing else {
            return "Finish the current editor action before formatting."
        }
        return NativeDocumentFormatter.unavailableReason(fileName: buffer.displayName,
                                                        text: buffer.session.document.text,
                                                        availability: swiftFormatAvailability)
    }

    var canFormatFocusedDocument: Bool { focusedDocumentFormatUnavailableReason == nil }

    /// Snapshot the exact selected owner and revision. Formatting never reads or
    /// writes the project; replacement returns through the editor's Undo path.
    func formatFocusedDocument(paneID requestedPaneID: UUID? = nil, bufferID requestedBufferID: UUID? = nil) {
        guard canFormatFocusedDocument, let owner = projects,
              let pane = owner.editors.pane(paneID: layout.focusedPaneID),
              let buffer = pane.selectedBuffer,
              requestedPaneID == nil || requestedPaneID == pane.paneID,
              requestedBufferID == nil || requestedBufferID == buffer.id else { return }
        let revision = buffer.session.document.revision
        let text = buffer.session.document.text
        let fileName = buffer.displayName
        let paneID = pane.paneID
        Task { [weak self, weak owner, weak pane, weak buffer] in
            let outcome = await Task.detached(priority: .userInitiated) {
                Result { try NativeDocumentFormatter.format(text, fileName: fileName) }
            }.value
            guard let self, let owner, let pane, let buffer,
                  self.projects === owner, owner.editors.pane(paneID: paneID) === pane,
                  pane.selectedBuffer === buffer, self.layout.focusedPaneID == paneID,
                  self.canFormatFocusedDocument, buffer.session.document.revision == revision,
                  buffer.session.document.text == text else { return }
            switch outcome {
            case .success(let formatted):
                do { try buffer.session.replaceText(formatted); self.errorMessage = nil }
                catch { self.errorMessage = error.localizedDescription }
            case .failure(let error):
                self.errorMessage = error.localizedDescription
            }
        }
    }

    var canSaveFocusedDocument: Bool {
        if let (owner, pane, buffer) = focusedDraftTarget() {
            return !buffer.copyExport.isBusy && canCreateFocusedDraft(owner: owner, pane: pane, buffer: buffer)
        }
        return canSaveFocusedSource
    }

    /// Cmd-S names the exact focused document once. A nested save panel cannot
    /// retarget creation to a newly selected tab or a replacement project owner.
    func saveFocusedDocument() {
        guard let (owner, pane, buffer) = focusedDraftTarget() else {
            saveFocusedSource()
            return
        }
        guard !buffer.copyExport.isBusy, canCreateFocusedDraft(owner: owner, pane: pane, buffer: buffer) else { return }
        createDraftFile(paneID: pane.paneID, bufferID: buffer.id)
    }

    func createDraftFile(paneID: UUID, bufferID: UUID) {
        guard isPaneVisible(paneID), let owner = projects, let pane = owner.editors.pane(paneID: paneID),
              let buffer = pane.buffers.first(where: { $0.id == bufferID }),
              pane.selectedBuffer === buffer,
              buffer.document.source == nil, !buffer.copyExport.isBusy else { return }
        // A toolbar action names its pane before entering the nested save
        // panel. Revalidate that exact focus and tab after the picker returns.
        recordKeyboardFocus(paneID)
        guard compositionIsClear(), nativeCloseIsProtected() else { return }
        owner.createFileFromDraft(bufferID: bufferID, paneID: paneID) { [weak self, weak owner, weak pane, weak buffer] in
            guard let self, let owner, let pane, let buffer else { return false }
            return !self.isClosed && !self.isInputFrozen && !self.hasPendingConfirmation &&
                self.sourceSaveLossDrainTask == nil && self.projects === owner &&
                self.layout.focusedPaneID == paneID && self.isPaneVisible(paneID) && pane.selectedBuffer === buffer &&
                self.layout.panes.contains(where: { $0.id == paneID && $0.kind == .code }) &&
                owner.editors.pane(paneID: paneID) === pane && !owner.editors.isEditingSuspended &&
                !pane.isRetired && !pane.isEditingSuspended && pane.pendingClose == nil &&
                pane.buffers.contains(where: { $0 === buffer }) &&
                !buffer.session.isClosed && !buffer.session.isEditingSuspended
        }
    }

    private func focusedDraftTarget() -> (ProjectWindowStore, EditorPaneStore, EditorBufferStore)? {
        guard isPaneVisible(layout.focusedPaneID),
              layout.panes.contains(where: { $0.id == layout.focusedPaneID && $0.kind == .code }),
              let owner = projects, let pane = owner.editors.pane(paneID: layout.focusedPaneID),
              let buffer = pane.selectedBuffer, buffer.document.source == nil else { return nil }
        return (owner, pane, buffer)
    }

    private func canCreateFocusedDraft(owner: ProjectWindowStore, pane: EditorPaneStore, buffer: EditorBufferStore) -> Bool {
        guard nativeCloseIsProtected(), compositionIsClear() else { return false }
        // Revalidate after native callbacks, which may synchronously change the
        // workspace while checking responder composition or close protection.
        return !isClosed && !isInputFrozen && !hasPendingConfirmation &&
            sourceSaveLossDrainTask == nil && projects === owner &&
            layout.focusedPaneID == pane.paneID && isPaneVisible(pane.paneID) &&
            layout.panes.contains(where: { $0.id == pane.paneID && $0.kind == .code }) &&
            owner.editors.pane(paneID: pane.paneID) === pane && !owner.editors.isEditingSuspended &&
            pane.selectedBuffer === buffer && !pane.isRetired && !pane.isEditingSuspended &&
            pane.pendingClose == nil && pane.buffers.contains(where: { $0 === buffer }) &&
            buffer.document.source == nil && !buffer.session.isClosed &&
            !buffer.session.isEditingSuspended && !buffer.session.isComposing
    }

    var canSaveFocusedSource: Bool {
        guard let pane = projects?.editors.pane(paneID: layout.focusedPaneID),
              let buffer = pane.selectedBuffer else { return false }
        return canSaveSource(paneID: pane.paneID, bufferID: buffer.id)
    }

    func canSaveSource(paneID: UUID, bufferID: UUID) -> Bool {
        !hasPendingConfirmation && !isInputFrozen && !isClosed && sourceSaveLossDrainTask == nil &&
        nativeCloseIsProtected() && compositionIsClear() &&
        isPaneVisible(paneID) && layout.panes.contains(where: { $0.id == paneID && $0.kind == .code }) &&
        projects?.editors.pane(paneID: paneID)?.selectedBufferID == bufferID &&
        projects?.sourceSaves?.canSave(bufferID: bufferID, paneID: paneID) == true
    }

    func showSourceSaveReview() {
        guard !isClosed, !isInputFrozen, !hasPendingConfirmation, compositionIsClear(),
              let saves = projects?.sourceSaves, let paneID = saves.paneID, let bufferID = saves.bufferID,
              layout.panes.contains(where: { $0.id == paneID && $0.kind == .code }),
              let pane = projects?.editors.pane(paneID: paneID),
              pane.buffers.contains(where: { $0.id == bufferID }) else { return }
        do { try pane.select(bufferID); destination = .code; focus(paneID) }
        catch { errorMessage = "The saved editor is no longer available in this window." }
    }

    func saveFocusedSource() {
        guard let pane = projects?.editors.pane(paneID: layout.focusedPaneID),
              let bufferID = pane.selectedBufferID else { return }
        saveSource(paneID: pane.paneID, bufferID: bufferID)
    }

    func saveSource(paneID: UUID, bufferID: UUID) {
        guard canSaveSource(paneID: paneID, bufferID: bufferID) else { return }
        recordKeyboardFocus(paneID)
        if projects?.sourceSaves?.save(bufferID: bufferID, paneID: paneID) != true {
            errorMessage = "Save could not start. Review the current source and try again."
        }
    }

    /// Admission stops synchronously. Capture a close/discard snapshot only
    /// after the controller has joined its exact approved-root lookup/worker/result lifetime.
    private func drainSourceSaveBeforeLoss(affected: Set<UUID>, bufferID: UUID? = nil, resume: @escaping @MainActor () -> Void) -> Bool {
        guard let projects, let saves = projects.sourceSaves,
              let paneID = saves.paneID, affected.contains(paneID),
              bufferID == nil || bufferID == saves.bufferID else { return false }
        guard !saves.needsReview else { return true }
        guard saves.isBusy else { return false }
        guard sourceSaveLossDrainTask == nil else { return true }
        saves.suspendAndCancel()
        sourceSaveLossDrainTask = Task { [weak self, weak projects] in
            let mayClose = await saves.drain()
            guard let self else { return }
            self.sourceSaveLossDrainTask = nil
            saves.resumeAdmission()
            guard mayClose, !self.isClosed, self.projects === projects, !self.hasPendingConfirmation else { return }
            resume()
        }
        return true
    }

    func requestTabClose(paneID: UUID, bufferID: UUID) {
        guard !hasPendingConfirmation, !isClosed, isPaneVisible(paneID),
              let pane = projects?.editors.pane(paneID: paneID),
              let buffer = pane.buffers.first(where: { $0.id == bufferID }) else { return }
        recordKeyboardFocus(paneID)
        requestChange(.tab(paneID: paneID, bufferID: bufferID), affected: [paneID],
            needsConfirmation: buffer.isModified)
    }

    var canCloseFocusedTab: Bool {
        !hasPendingConfirmation && !isClosed && isPaneVisible(layout.focusedPaneID) &&
        projects?.editors.pane(paneID: layout.focusedPaneID)?.selectedBufferID != nil
    }

    func requestFocusedTabClose() {
        guard canCloseFocusedTab,
              let pane = projects?.editors.pane(paneID: layout.focusedPaneID),
              let id = pane.selectedBufferID else { return }
        requestTabClose(paneID: pane.paneID, bufferID: id)
    }

    func waitForSourceSaveLossDrain() async { await sourceSaveLossDrainTask?.value }

    /// Capture every affected buffer, including clean tabs and absent owners.
    /// Focus may move to the confirmation; pane membership/order must not change.
    private func captureLoss(_ affected: Set<UUID>) -> LossSnapshot? {
        guard !sshCheckTasks.keys.contains(where: affected.contains) else {
            errorMessage = "An SSH connection check is still settling. Wait before closing this terminal."
            return nil
        }
        guard !isClosed, compositionIsClear() else {
            errorMessage = "Finish text composition before closing work."; return nil
        }
        do {
            let editorSnapshot = try projects?.editors.snapshot(paneIDs: affected)
            return LossSnapshot(panes: layout.panes, layout: layout, affectedPaneIDs: affected,
                draftVersions: draftRevisions.filter { affected.contains($0.key) },
                projectOwner: projects, recoveryGeneration: projects?.profileRecoveryGeneration,
                editors: editorSnapshot, terminals: terminals.capture(paneIDs: affected),
                git: git.capture(paneIDs: affected == Set(layout.panes.map(\.id)) ? nil : affected),
                language: projects?.languageServices?.receipt,
                languageRetirementEpoch: languageRetirementEpoch,
                hasUnsavedChanges: affected.contains(where: hasDraft) || editorSnapshot?.hasModifiedBuffers == true)
        } catch { errorMessage = error.localizedDescription; return nil }
    }

    private func matches(_ snapshot: LossSnapshot, checkingTerminals: Bool = true) -> Bool {
        guard !sshCheckTasks.keys.contains(where: snapshot.affectedPaneIDs.contains) else { return false }
        guard !checkingTerminals || terminals.matches(snapshot.terminals) else { return false }
        guard git.matches(snapshot.git) else { return false }
        guard projects?.languageServices?.receipt == snapshot.language,
              languageRetirementEpoch == snapshot.languageRetirementEpoch else { return false }
        guard !isClosed, layout == snapshot.layout, projects === snapshot.projectOwner,
              projects?.profileRecoveryGeneration == snapshot.recoveryGeneration,
              draftRevisions.filter({ snapshot.affectedPaneIDs.contains($0.key) }) == snapshot.draftVersions else { return false }
        if let editors = snapshot.editors { return projects?.editors.matches(editors) == true }
        return projects == nil
    }

    private func requestChange(_ action: PaneChangeAction, affected: Set<UUID>, needsConfirmation: Bool? = nil) {
        let lostBufferID: UUID?
        if case .tab(_, let bufferID) = action { lostBufferID = bufferID } else { lostBufferID = nil }
        if drainSourceSaveBeforeLoss(affected: affected, bufferID: lostBufferID, resume: { [weak self] in
            guard let self else { return }
            let confirmation: Bool?
            if case .tab(let paneID, let bufferID) = action {
                confirmation = self.projects?.editors.pane(paneID: paneID)?.buffers.first(where: { $0.id == bufferID })?.isModified
            } else { confirmation = nil }
            self.requestChange(action, affected: affected, needsConfirmation: confirmation)
        }) { return }
        guard compositionIsClear(), let snapshot = captureLoss(affected) else { return }
        if projects?.isConfirmingFileRead == true {
            // A clean pane removal may cancel its own read consent. It must not
            // replace that sheet with a second destructive confirmation.
            guard !snapshot.requiresConfirmation, let owner = projects?.filePreview?.ownerPaneID,
                  affected.contains(owner) else { return }
        }
        if needsConfirmation ?? snapshot.requiresConfirmation {
            clearBrowserInputFocusRequests()
            pendingChange = PendingPaneChange(action: action, snapshot: snapshot)
            isConfirmingChange = true
        } else { perform(action, snapshot: snapshot) }
    }

    private func perform(_ action: PaneChangeAction, snapshot: LossSnapshot) {
        guard matches(snapshot), compositionIsClear() else { return }
        if snapshot.terminals.hasSessions || (snapshot.git.requiresDrain && !isTabChange(action)) {
            commitTerminalLoss(action, snapshot: snapshot)
            return
        }
        switch action {
        case .window:
            approvedNativeClose = snapshot
            let retry = retryNativeClose; retryNativeClose = nil
            retry?()
            // An original delegate veto does not leave a blanket close permit.
            if !isInputFrozen { approvedNativeClose = nil }
        case .tab(let paneID, let bufferID):
            do {
                guard let pane = projects?.editors.pane(paneID: paneID) else { return }
                if case .confirmationRequired(let id) = try pane.requestClose(bufferID) {
                    guard pane.confirmDiscard(id) else {
                        errorMessage = pane.errorMessage; return
                    }
                }
                retireOpenedKeptDrafts([bufferID])
            } catch { errorMessage = error.localizedDescription }
        case .close(let id):
            commitPaneLoss(snapshot) { close(id) }
        case .preset(let preset):
            commitPaneLoss(snapshot) { apply(preset) }
        }
    }

    private func isTabChange(_ action: PaneChangeAction) -> Bool {
        if case .tab = action { return true }; return false
    }

    private func commitPaneLoss(_ snapshot: LossSnapshot, mutation: () -> Void) {
        guard !isCommittingLoss, !isInputFrozen else { return }
        // Admission closes before Observation publishes the hold. This covers
        // drafts AND editors, including reentry while layout/removal publishes.
        isCommittingLoss = true
        isInputFrozen = true
        projects?.editors.suspendEditing(true)
        var committed = false
        defer {
            projects?.editors.suspendEditing(false)
            isInputFrozen = false
            // The owner store refuses new panes while suspended. Reconcile
            // only after thaw, but before reopening public mutation admission.
            if committed { ensureEditorPanes() }
            isCommittingLoss = false
            // Public focus admission remains closed during the loss commit.
            // Deliver the retained survivor's focus only after owner thaw.
            if committed { focus(layout.focusedPaneID) }
        }
        guard matches(snapshot), compositionIsClear() else {
            errorMessage = "Work changed while closing. Review it and try again."
            return
        }
        if let editors = snapshot.editors, projects?.editors.discard(editors) != true { return }
        mutation()
        committed = true
    }

    /// Hold the complete approved set before Stop, then retain ownership until
    /// actual settlement. A timeout preserves both layout and editable copies.
    private func commitTerminalLoss(_ action: PaneChangeAction, snapshot: LossSnapshot) {
        guard !isCommittingLoss, !isInputFrozen, matches(snapshot), compositionIsClear() else { return }
        if case .tab = action { return } // Terminal panes have no editor tabs.
        let id = UUID()
        isCommittingLoss = true
        guard terminals.freeze(snapshot.terminals, attemptID: id) else {
            _ = terminals.thaw(snapshot.terminals, attemptID: id)
            isCommittingLoss = false
            return
        }
        guard git.freeze(snapshot.git, attemptID: id) else {
            _ = terminals.thaw(snapshot.terminals, attemptID: id)
            isCommittingLoss = false
            return
        }
        isInputFrozen = true
        if case .window = action { chatAccess.disconnectAll() }
        projects?.editors.suspendEditing(true)
        terminalLossTask = Task { [self] in
            var succeeded = false
            if matches(snapshot), compositionIsClear(),
               await terminals.quiesce(snapshot.terminals, attemptID: id),
               matches(snapshot), compositionIsClear() {
                if case .window = action {
                    succeeded = await terminals.stopAndDrain(snapshot.terminals, attemptID: id, detachPersistent: true)
                } else {
                    succeeded = await terminals.stopAndDrain(snapshot.terminals, attemptID: id)
                }
                let gitSettled = await git.drain(snapshot.git, attemptID: id)
                succeeded = succeeded && gitSettled
            }
            succeeded = succeeded && matches(snapshot) && compositionIsClear()
            var mutated = false
            if succeeded {
                switch action {
                case .close, .preset:
                    succeeded = await terminals.removeSettled(snapshot.terminals, attemptID: id)
                    // Removal deliberately changed terminal membership only.
                    succeeded = succeeded && matches(snapshot, checkingTerminals: false) && compositionIsClear()
                    if succeeded, let editors = snapshot.editors {
                        succeeded = projects?.editors.discard(editors) == true
                    }
                    if succeeded {
                        switch action {
                        case .close(let pane): close(pane)
                        case .preset(let preset): apply(preset)
                        default: break
                        }
                        mutated = true
                    }
                case .window: break // Actual native close owns final disposal.
                case .tab: succeeded = false
                }
            }
            await terminals.release(snapshot.terminals, attemptID: id)
            git.thaw(attemptID: id)
            guard terminals.thaw(snapshot.terminals, attemptID: id) else {
                errorMessage = "Terminal cleanup is still held. Keep this window open."
                terminalLossTask = nil
                return
            }
            projects?.editors.suspendEditing(false)
            isInputFrozen = false
            if mutated { ensureEditorPanes() }
            isCommittingLoss = false
            terminalLossTask = nil
            guard succeeded else {
                errorMessage = terminals.issue ?? git.issue ?? "Work changed or could not finish closing. Your remaining work is retained."
                return
            }
            if case .window = action {
                // A normal delegate veto leaves stopped sessions visible. Never
                // keep a blanket close permit or UI freeze after that veto.
                guard matches(snapshot), compositionIsClear() else { return }
                approvedNativeClose = snapshot
                let retry = retryNativeClose; retryNativeClose = nil
                retry?()
                if !isInputFrozen { approvedNativeClose = nil }
            } else { focus(layout.focusedPaneID) }
        }
    }

    func waitForTerminalLoss() async { await terminalLossTask?.value }

    /// Called only after the original native delegate has permitted this exact
    /// attempt. Approval is consumed here; actual willClose owns disposal.
    func requestNativeWindowClose(retry fallbackRetry: @escaping @MainActor () -> Void,
                                  attachment: NativeWindowCloseAttachment? = nil) -> Bool {
        guard !isClosed, !sideChatKeeping, compositionIsClear(), quitReviewID == nil else { return false }
        if let attachment {
            guard attachment.ownerID == ObjectIdentifier(self), attachment.isCurrent(),
                  nativeWindowCloseAttachment?.ownerLeaseID == attachment.ownerLeaseID,
                  nativeWindowCloseAttachment?.isCurrent() == true else { return false }
        }
        if !sshCheckTasks.isEmpty {
            sshCheckTasks.values.forEach { $0.cancel() }
            errorMessage = "Fusion is stopping an SSH connection check. Try Close once it finishes."
            return false
        }
        let originLease = nativeWindowCloseAttachment?.ownerLeaseID
        let retry = nativeWindowCloseContinuation(fallback: fallbackRetry)
        if drainSourceSaveBeforeLoss(affected: Set(layout.panes.map(\.id)), resume: retry) { return false }
        if let approved = approvedNativeClose {
            guard matches(approved) else { approvedNativeClose = nil; return false }
            guard preparePresentationForClose(approved, originLease: originLease, retry: retry) else { return false }
            return freezeForNativeClose(approved, originLease: originLease)
        }
        guard !hasPendingConfirmation, projects == nil || projects?.canPrepareForQuit == true else { return false }
        guard let snapshot = captureLoss(Set(layout.panes.map(\.id))) else { return false }
        if !snapshot.requiresConfirmation {
            // An exited renderer can still have a retained native owner. Join
            // that exact owner before retry, regardless of UI update timing.
            if snapshot.terminals.hasSessions || snapshot.git.requiresDrain {
                retryNativeClose = retry
                commitTerminalLoss(.window, snapshot: snapshot)
                return false
            }
            approvedNativeClose = snapshot
            guard preparePresentationForClose(snapshot, originLease: originLease, retry: retry) else { return false }
            return freezeForNativeClose(snapshot, originLease: originLease)
        }
        retryNativeClose = retry
        clearBrowserInputFocusRequests()
        pendingChange = PendingPaneChange(action: .window, snapshot: snapshot, nativeWindowLeaseID: originLease)
        isConfirmingChange = true
        return false
    }

    private func preparePresentationForClose(_ snapshot: LossSnapshot, originLease: UUID?,
                                             retry: @escaping @MainActor () -> Void) -> Bool {
        guard presentationSession != nil || sideChatNeedsDrain else { return true }
        if let approved = presentationCloseApproval, matches(approved) {
            presentationCloseApproval = nil
            return true
        }
        guard presentationCloseTask == nil, freezeForNativeClose(snapshot, originLease: originLease) else { return false }
        recordPresentation()
        presentationCloseTask = Task { [weak self] in
            guard let self else { return }
            let sideChatSettled = await self.drainSideChatForClose()
            let saved = await self.presentationSession?.flush() ?? true
            self.presentationCloseTask = nil
            guard sideChatSettled, saved, self.matches(snapshot), !self.isClosed else {
                self.approvedNativeClose = nil
                self.projects?.editors.suspendEditing(false)
                self.isInputFrozen = false
                self.errorMessage = sideChatSettled
                    ? "Composer drafts could not finish saving. This window remains open; retry saving."
                    : Self.sideChatCleanupIssue
                return
            }
            self.presentationCloseApproval = snapshot
            self.approvedNativeClose = snapshot
            retry()
            // A delegate veto never leaves a blanket close permit or input hold.
            if self.presentationCloseApproval != nil, !self.isClosed {
                self.presentationCloseApproval = nil
                self.approvedNativeClose = nil
                self.projects?.editors.suspendEditing(false)
                self.isInputFrozen = false
            }
        }
        return false
    }

    private func nativeWindowCloseLeaseIsCurrent(_ originLease: UUID?) -> Bool {
        guard !isClosed else { return false }
        guard let originLease else { return nativeWindowCloseAttachment == nil }
        guard let current = nativeWindowCloseAttachment else { return false }
        return current.ownerID == ObjectIdentifier(self) && current.ownerLeaseID == originLease && current.isCurrent()
    }

    private func freezeForNativeClose(_ snapshot: LossSnapshot, originLease: UUID?) -> Bool {
        isInputFrozen = true
        chatAccess.disconnectAll()
        projects?.editors.suspendEditing(true)
        // Observation callbacks run synchronously. Freezing one editor can
        // change a later editor before its own gate closes. Do not approve that
        // newer work under the earlier receipt, even on a previously clean close.
        // Recheck the originating lease last: synchronous observation can also
        // move this workspace to another window or replace its owner and back.
        // A newer observer order within the same owner lease remains valid.
        guard matches(snapshot), compositionIsClear(), nativeWindowCloseLeaseIsCurrent(originLease) else {
            approvedNativeClose = nil
            presentationCloseApproval = nil
            retryNativeClose = nil
            projects?.editors.suspendEditing(false)
            isInputFrozen = false
            errorMessage = "Work changed while closing. Review it and try again."
            return false
        }
        return true
    }

    @ObservationIgnored private(set) var nativeQuitRefusalReason: String?

    /// Exact process-owned snapshot. Freezing may detach access, so a distinct
    /// post-hold receipt replaces the approved snapshot before the first await.
    func prepareForNativeQuit() -> NativeQuitPreparation? {
        prepareForNativeQuit(forUpdate: false)
    }

    func prepareForNativeUpdate() -> NativeQuitPreparation? {
        prepareForNativeQuit(forUpdate: true)
    }

    private func prepareForNativeQuit(forUpdate: Bool) -> NativeQuitPreparation? {
        nativeQuitRefusalReason = nil
        if sideChatKeeping {
            nativeQuitRefusalReason = "Fusion is keeping the Side Chat. Try Quit once it finishes."
            return nil
        }
        if !sshCheckTasks.isEmpty {
            sshCheckTasks.values.forEach { $0.cancel() }
            nativeQuitRefusalReason = "Fusion is stopping an SSH connection check. Try Quit once it finishes."
            return nil
        }
        if isClosed {
            // A closed window can still own asynchronous read/lease cleanup.
            // Remain a drain-only participant until its exact task completes.
            return NativeQuitPreparation(hasUnsavedChanges: false,
                isCurrent: { [weak self] in self?.isClosed == true }, freeze: { true }, cancel: {},
                drain: { [self] in
                    let settled = await finishClosedWindowCleanup()
                    if !settled { nativeQuitRefusalReason = sideChatNeedsDrain ? Self.sideChatCleanupIssue : terminals.issue }
                    return settled
                })
        }
        guard !hasPendingConfirmation else {
            if let reason = chatAccess.all.compactMap(\.nativeQuitRefusalReason).first {
                nativeQuitRefusalReason = reason
            } else if let reason = projects?.nativeQuitRefusalReason {
                nativeQuitRefusalReason = reason
            } else if isCommittingLoss {
                nativeQuitRefusalReason = "A workspace change is still in progress. Wait for it to finish, then try Quit again."
            } else if quitReviewID != nil || isInputFrozen {
                nativeQuitRefusalReason = "This workspace is already preparing to close. Wait for that Quit attempt to finish or cancel it, then try again."
            } else {
                nativeQuitRefusalReason = "A workspace decision is pending. Cancel or resolve its dialog, then try Quit again."
            }
            return nil
        }
        guard !isClosed, nativeCloseIsProtected() else {
            nativeQuitRefusalReason = "This workspace cannot safely prepare to close. Keep it open, check the window status and report the blocked close if it persists."
            return nil
        }
        guard compositionIsClear() else {
            nativeQuitRefusalReason = "Text composition is active in a workspace. Finish or cancel the composition, then try Quit again."
            return nil
        }
        let quitProjects = [projects].compactMap { $0 } + concurrentChatProjects.values.map(\.owner)
        if let unsettled = quitProjects.first(where: { !$0.canPrepareForQuit }) {
            nativeQuitRefusalReason = unsettled.nativeQuitRefusalReason
            return nil
        }
        guard let initial = captureLoss(Set(layout.panes.map(\.id))) else {
            nativeQuitRefusalReason = "A workspace could not preserve its editor state. Keep this workspace open, check the editor status and report the blocked close if it persists."
            return nil
        }
        clearBrowserInputFocusRequests()
        let id = UUID(); quitReviewID = id
        var receipt = initial
        var kept = false
        var retiredOnQuit: [WorkspaceRetainedEditorDraft] = []
        var stoppedForReview = Set<UUID>()
        func saveForQuit(_ action: PaneChangeAction?) async -> Bool {
            guard quitReviewID == id, !isSavingUnsavedEditors else { return false }
            isSavingUnsavedEditors = true
            defer { isSavingUnsavedEditors = false }
            guard let saved = await saveEditorsBeforeClosing(receipt, action: action, isCurrent: {
                self.quitReviewID == id && !self.isClosed && !self.isInputFrozen
            }) else { return false }
            receipt = saved
            return true
        }
        return NativeQuitPreparation(hasUnsavedChanges: initial.requiresConfirmation,
            isCurrent: { [weak self] in
                guard let self else { return false }
                return self.quitReviewID == id && self.matches(receipt) && self.compositionIsClear()
            }, freeze: { [weak self] in
                guard let self, self.quitReviewID == id, self.matches(receipt),
                      self.compositionIsClear(), self.nativeCloseIsProtected() else { return false }
                guard self.terminals.freeze(initial.terminals, attemptID: id) else { return false }
                guard self.git.freeze(initial.git, attemptID: id) else { return false }
                self.isInputFrozen = true
                self.chatAccess.disconnectAll()
                self.projects?.editors.suspendEditing(true)
                // Only the subsequent controlled source detach may replace the
                // receipt. Never absorb new edits made by a freeze callback.
                guard self.matches(receipt), self.compositionIsClear(),
                      self.nativeCloseIsProtected() else { return false }
                for owner in quitProjects where !owner.beginQuitHold(id) { return false }
                guard let frozen = self.captureLoss(receipt.affectedPaneIDs) else { return false }
                receipt = frozen
                return true
            }, cancel: { [weak self] in
                guard let self, self.quitReviewID == id else { return }
                _ = self.terminals.thaw(initial.terminals, attemptID: id)
                self.git.thaw(attemptID: id)
                guard !self.terminals.isInputFrozen else { return }
                for owner in quitProjects { owner.cancelQuitHold(id) }
                self.projects?.editors.suspendEditing(false)
                self.approvedNativeClose = nil
                self.isInputFrozen = false; self.quitReviewID = nil
            }, drain: { [weak self] in
                guard let self, self.quitReviewID == id else { return false }
                let terminalDrain = await self.terminals.stopAndDrain(initial.terminals, attemptID: id, detachPersistent: !forUpdate)
                if !terminalDrain { self.nativeQuitRefusalReason = self.terminals.issue }
                let gitDrain = await self.git.drain(initial.git, attemptID: id)
                await self.quickOpen.drainDiscovery()
                var projectDrain = true
                for owner in quitProjects { if !(await owner.drainQuitHold(id)) { projectDrain = false } }
                let languageDrain = await self.drainLanguageServices()
                for chat in self.chatStoreStorage.values { await chat.drain().value }
                let sideChatSettled = await self.drainSideChatForClose()
                if !sideChatSettled { self.nativeQuitRefusalReason = Self.sideChatCleanupIssue }
                self.recordPresentation()
                let presentationDrain = await self.presentationSession?.flush() ?? true
                let saved = terminalDrain && gitDrain && projectDrain && languageDrain &&
                    sideChatSettled && presentationDrain && self.matches(receipt)
                if saved { self.approvedNativeClose = receipt }
                return saved
            }, finish: { [weak self] in _ = self?.finishNativeClose() },
            quiesce: { [weak self] in
                guard let self, self.quitReviewID == id else { return false }
                if forUpdate, let session = self.presentationSession {
                    self.recordPresentation()
                    guard await session.flush(), self.matches(receipt) else {
                        self.nativeQuitRefusalReason = "Fusion couldn’t save all drafts for restart. Try Restart to Update again."
                        return false
                    }
                }
                return await self.terminals.quiesce(initial.terminals, attemptID: id)
            }, cancelQuiescence: { [weak self] in
                await self?.terminals.release(initial.terminals, attemptID: id)
                if let self, !retiredOnQuit.isEmpty {
                    self.retainedEditorDrafts.append(contentsOf: retiredOnQuit)
                    self.recordPresentation()
                    _ = await self.presentationSession?.flush()
                }
            }, save: { await saveForQuit(nil) }, keep: { [weak self] in
                guard let self, self.quitReviewID == id, self.matches(receipt) else { return false }
                kept = await self.keepEditorDrafts()
                return kept
            }, commitClose: { [weak self] in
                guard let self, self.quitReviewID == id, !kept, !forUpdate else { return }
                retiredOnQuit = self.retireOpenedKeptDrafts(self.openedEditorDrafts)
                guard !retiredOnQuit.isEmpty else { return }
                if await self.presentationSession?.flush() != true {
                    self.retainedEditorDrafts.append(contentsOf: retiredOnQuit)
                    retiredOnQuit = []
                    self.recordPresentation()
                    _ = await self.presentationSession?.flush()
                }
            }, updateItems: { [weak self] in
                guard forUpdate, let self, self.quitReviewID == id, self.matches(receipt) else { return [] }
                let files = receipt.panes.flatMap { pane in
                    (self.projects?.editors.pane(paneID: pane.id)?.buffers ?? []).filter(\.isModified).map { buffer in
                        let bufferID = buffer.id
                        return NativeUpdateRestartItem(id: bufferID, kind: .file,
                            name: buffer.displayName, detail: self.projectName) {
                            await saveForQuit(.tab(paneID: pane.id, bufferID: bufferID))
                        }
                    }
                }
                let terminalRows = self.terminals.terminalsForUpdate(receipt.terminals).compactMap { binding -> NativeUpdateRestartItem? in
                    guard !stoppedForReview.contains(binding.paneID) else { return nil }
                    let session = self.terminals.sessionForUpdate(binding)
                    let name = binding.sshHostID == nil ? "Terminal" : "SSH Terminal"
                    let project = binding.initialProject?.project?.displayName
                    let shell = session.map { URL(fileURLWithPath: $0.shellPath).lastPathComponent }
                    let fallback = shell ?? (binding.sshHostID == nil ? "Starting shell…" : "ssh")
                    return NativeUpdateRestartItem(id: binding.paneID, kind: .terminal,
                        name: project.map { "\(name) — \($0)" } ?? name, detail: fallback, readDetail: {
                            guard let session else { return nil }
                            let commands = await session.runningCommandNames().sorted()
                            return commands.isEmpty ? nil : commands.joined(separator: ", ")
                        }, perform: { [weak self] in
                            guard let self, self.quitReviewID == id, self.matches(receipt),
                                  await self.terminals.stopForUpdate(binding, receipt: receipt.terminals),
                                  self.matches(receipt) else { return false }
                            stoppedForReview.insert(binding.paneID)
                            return true
                        })
                }
                return files + terminalRows
            })
    }

    /// Only actual native close or accepted application termination calls this.
    /// Never called by a confirmation cancellation or view disappearance.
    @discardableResult
    func finishNativeClose() -> Task<ProjectProfileDrainOutcome, Never>? {
        guard !isClosed else { return nativeCloseTask }
        quickOpen.reset()
        dismissRunLedger()
        dismissDeckChatExport()
        let receipt = approvedNativeClose ?? captureLoss(Set(layout.panes.map(\.id)))
        isCommittingLoss = true
        isInputFrozen = true
        sshCheckTasks.values.forEach { $0.cancel() }
        chatAccess.disconnectAll()
        if quitReviewID == nil, approvedNativeClose != nil { retireOpenedKeptDrafts(openedEditorDrafts) }
        recordPresentation()
        presentationUpdateTask?.cancel()
        presentationUpdateTask = nil
        projects?.sourceSaves?.suspendAndCancel(retiring: true)
        clearBrowserInputFocusRequests()
        browsers.retireAll()
        let chatDrain = retireAllChatPanes()
        isClosed = true; isInputFrozen = false
        composerAttachmentsByThread.removeAll()
        pendingAttachmentSnapshots.removeAll()
        ownedNewEmptyChatIDs.removeAll()
        linkedGitPrimaryPanel?.cancel(nil)
        linkedGitPrimaryPanel = nil
        chatAccess.disconnectAll()
        projects?.prepareForWindowClose()
        let closingProjects = projects
        let closingChatProjects = takeConcurrentChatProjects()
        let task = Task<ProjectProfileDrainOutcome, Never> { [self] in
            await chatDrain.value
            var chatProjectWarning = false
            for owner in closingChatProjects {
                let outcome = await owner.close()
                chatProjectWarning = chatProjectWarning || outcome.nonLanguageCleanupWarning
            }
            await quickOpen.drainDiscovery()
            let presentationDrain = await presentationSession?.flush() ?? true
            if presentationDrain {
                replaceDraftStorage([:])
                presentationSession?.release()
            }
            let terminalDrain = await terminals.finishClosedWindow()
            let gitDrain = await git.finishClosedWindow()
            guard let projects = closingProjects else {
                let languageDrain = await drainLanguageServices()
                return ProjectProfileDrainOutcome(cleanupWarning: !terminalDrain || !gitDrain || !presentationDrain,
                                                  languageServiceCleanupPending: !languageDrain)
            }
            _ = await projects.sourceSaves?.drain()
            if let editorReceipt = receipt?.editors {
                if projects.editors.matches(editorReceipt) {
                    _ = projects.editors.discard(editorReceipt)
                } else if presentationSession == nil, projects.sourceSaves?.state == .saved,
                          let bufferID = projects.sourceSaves?.bufferID,
                          let refreshed = projects.editors.refreshCloseSnapshotAfterVerifiedSave(editorReceipt, bufferID: bufferID) {
                    _ = projects.editors.discard(refreshed)
                }
            }
            let outcome = await projects.close()
            nativeProjectCleanupWarning = outcome.nonLanguageCleanupWarning || chatProjectWarning
            let languageDrain = await drainLanguageServices()
            return ProjectProfileDrainOutcome(cleanupWarning: outcome.nonLanguageCleanupWarning || chatProjectWarning || !terminalDrain || !gitDrain || !presentationDrain,
                                              languageServiceCleanupPending: !languageDrain)
        }
        nativeCloseTask = task
        return task
    }

    private func retireLanguageService(_ owner: ProjectLanguageServiceCoordinator) {
        guard !retiredLanguageServices.contains(where: { $0 === owner }) else { return }
        retiredLanguageServices.removeAll { $0.isSettled }
        // Retain before close enters AppKit and can reenter project replacement.
        retiredLanguageServices.append(owner)
        languageRetirementEpoch = UUID()
        owner.close()
    }

    private func drainLanguageServices() async -> Bool {
        let epoch = languageRetirementEpoch
        let current = projects?.languageServices
        let owners = retiredLanguageServices + (current.map { [$0] } ?? [])
        for owner in owners { _ = await owner.drain() }
        guard epoch == languageRetirementEpoch, projects?.languageServices === current else { return false }
        let settled = owners.allSatisfy { $0.isSettled }
        // Physical settlement removes no authority and must not stale a frozen
        // quit receipt. Only admitting a different retired owner changes epoch.
        retiredLanguageServices.removeAll { $0.isSettled }
        return settled
    }

    /// Called by both the native closed-window registry and later Quit attempts.
    /// A bounded language timeout is pending cleanup, not a permanent failure.
    func finishClosedWindowCleanup() async -> Bool {
        guard isClosed else { return false }
        quickOpenTransientInput?.removeFromSuperview()
        quickOpenTransientInput?.unbind()
        quickOpenTransientInput = nil
        browsers.retireAll()
        _ = await nativeCloseTask?.value
        let terminalsSettled = await terminals.finishClosedWindow()
        let gitSettled = await git.finishClosedWindow()
        let sideChatSettled = await drainSideChatForClose()
        let languageSettled = await drainLanguageServices()
        let presentationSettled = await presentationSession?.flush() ?? true
        if presentationSettled { replaceDraftStorage([:]); presentationSession?.release() }
        return sshCheckTasks.isEmpty && terminalsSettled && gitSettled && sideChatSettled &&
            languageSettled && presentationSettled && !nativeProjectCleanupWarning
    }

    private func close(_ id: UUID) {
        do {
            var next = layout
            try next.close(id: id)
            git.retire(paneIDs: [id])
            browsers.retire(paneIDs: [id])
            projects?.invalidateFilePreview(keepingPaneIDs: Set(next.panes.map(\.id)))
            if maximizedPaneID == id { maximizedPaneID = nil }
            layout = next
            composerDrafts.removeAll { $0.paneID == id }
            composerTargets.removeValue(forKey: id)
            unrecordedComposerPanes.remove(id)
            replaceDraftStorage(draftStorage.filter { $0.key != id })
            ensureChatPanes()
            ensureBrowserPanes()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func apply(_ preset: LayoutPreset) {
        var next = layout
        next.apply(preset: preset)
        let removedIDs = Set(layout.panes.map(\.id)).subtracting(next.panes.map(\.id))
        git.retire(paneIDs: removedIDs)
        browsers.retire(paneIDs: removedIDs)
        projects?.invalidateFilePreview(keepingPaneIDs: Set(next.panes.map(\.id)))
        maximizedPaneID = nil
        layout = next
        let retainedIDs = Set(layout.panes.map(\.id))
        composerDrafts.removeAll { !retainedIDs.contains($0.paneID) }
        composerTargets = composerTargets.filter { retainedIDs.contains($0.key) }
        unrecordedComposerPanes.formIntersection(retainedIDs)
        replaceDraftStorage(draftStorage.filter { retainedIDs.contains($0.key) })
        ensureChatPanes()
        ensureBrowserPanes()
    }
}

struct WorkspaceStoreFocusKey: FocusedValueKey {
    typealias Value = WorkspaceStore
}

extension FocusedValues {
    var workspaceStore: WorkspaceStore? {
        get { self[WorkspaceStoreFocusKey.self] }
        set { self[WorkspaceStoreFocusKey.self] = newValue }
    }
}
