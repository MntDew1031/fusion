import Foundation
import FusionCore
import Observation

/// Picker/consent transactions are window-scoped; tree presentation is pane-scoped.
/// Existing selection is preserved until the replacement has passed validation.
@MainActor
@Observable
final class ProjectWindowStore {
    enum Phase: Equatable { case idle, picking, awaitingConsent, opening, acknowledging, forgetting, closing, closed, recoveringProfile, profileRecoveryFailed, preparingQuit }
    enum ProfileStatus: Equatable { case current, conflict }
    let windowID: UUID
    let filePreview: ProjectFilePreviewStore?
    let sourceSaves: ProjectSourceSaveController?
    let editors: EditorWindowStore
    let languageServices: ProjectLanguageServiceCoordinator?
    var agentMutationHold = false {
        didSet {
            if agentMutationHold && !oldValue { invalidateRepositoryIndexActionScopes(paneIDs: nil) }
        }
    }
    private(set) var phase: Phase = .idle {
        didSet {
            if phase != oldValue && phase != .idle {
                retireQuickOpenDiscoveries()
                invalidateLanguageServiceReadScope()
                invalidateRepositoryReadScopes()
                agentAccessInvalidated()
            }
        }
    }
    @ObservationIgnored var quickOpenInvalidated: @MainActor (Set<UUID>?) -> Void = { _ in }
    @ObservationIgnored var agentAccessInvalidated: @MainActor () -> Void = {}
    @ObservationIgnored var makeChatProjectWindow: @MainActor () -> ProjectWindowStore? = { nil }
    @ObservationIgnored var inputBlockWillBegin: @MainActor () -> Void = {}
    @ObservationIgnored var keepAndCloseAgentCommandTabs:
        (@MainActor ([NativeAgentCommandTabBlocker], @escaping @MainActor () -> Bool) async throws -> Void)?
    @ObservationIgnored var projectOpened: @MainActor (URL, ProjectSelectionContext) -> Void = { _, _ in }
    @ObservationIgnored var ownerProjectOpened: @MainActor (ProjectSelectionContext) -> Void = { _ in }
    @ObservationIgnored var projectSelectionInvalidated: @MainActor () -> Void = {}
    @ObservationIgnored var reviewedFileCheckpoints: NativeProjectCheckpointStore?
    /// A rolled-back project selection is a candidate for independent
    /// revalidation. The callback supplies no URL or filesystem authority.
    @ObservationIgnored var projectSelectionRolledBack: @MainActor (ProjectSelectionContext?) -> Void = { _ in }
    /// Invoked only after an acknowledged project transaction. A fresh open
    /// reuses its exact picker URL; remembered restoration reuses only the URL
    /// resolved and identity-validated by the device-owned bookmark service.
    /// Chat metadata alone can never supply this URL or mint filesystem access.
    @ObservationIgnored var agentReadAccessRequested: @MainActor (URL, ProjectSelectionContext, @escaping @MainActor () -> Bool) -> Void = { _, _, _ in }
    @ObservationIgnored private var openedProjectURL: (url: URL, selection: ProjectSelectionContext)?

    func workingFolderURL(for expected: ProjectSelectionContext) -> URL? {
        guard phase == .idle, selection == expected, expected.allowsWorkingAgentAccess,
              expected.agentAccessIsCurrent, openedProjectURL?.selection == expected else { return nil }
        return openedProjectURL?.url
    }

    private(set) var selection: ProjectSelectionContext? {
        didSet {
            if oldValue != selection {
                linkedGitPrimary = nil
                retireQuickOpenDiscoveries()
                invalidateLanguageServiceReadScope()
                invalidateRepositoryReadScopes()
                agentAccessInvalidated()
                projectSelectionInvalidated()
                editors.detachSources()
                if sourceSaves?.state == .needsProjectAccess { sourceSaves?.dismissStatus() }
            }
        }
    }
    @ObservationIgnored private var linkedGitPrimary: (selection: ProjectSelectionContext, url: URL)?

    func linkedGitPrimaryURL(for selection: ProjectSelectionContext) -> URL? {
        guard self.selection == selection, linkedGitPrimary?.selection == selection else { return nil }
        return linkedGitPrimary?.url
    }

    func reviewedFileWriteURL(for selection: ProjectSelectionContext) async throws -> URL {
        guard phase == .idle, self.selection == selection, let service = access as? ProjectAccessService else {
            throw ProjectAccessError.staleSelection
        }
        let url = try await service.reviewedFileWriteURL(for: selection)
        guard phase == .idle, self.selection == selection else { throw ProjectAccessError.staleSelection }
        return url
    }

    func rememberedAgentProject(for selection: ProjectSelectionContext) async -> RememberedAgentProject? {
        guard phase == .idle, self.selection == selection, let service = access as? ProjectAccessService,
              let project = try? await service.rememberedAgentProject(for: selection),
              phase == .idle, self.selection == selection, project.isCurrent else { return nil }
        return project
    }

    func restoredProject(_ selection: ProjectSelectionContext) -> Bool {
        self.selection == selection && completedRestorationID == selection.requestID
    }

    private func recoverReviewedFiles(_ selection: ProjectSelectionContext) async {
        guard self.selection == selection,
              let service = access as? ProjectAccessService else { return }
        do {
            let url = try await service.reviewedFileWriteURL(for: selection)
            guard self.selection == selection, phase == .acknowledging, !agentMutationHold,
                  !Task.isCancelled else { return }
            if let root = try? AgentWorkspaceRoot(url: url, recoveryLocation: .applicationSupport),
               (try? ProjectDescriptorIdentity.read(root.descriptor.value).fileIdentity) == selection.rootIdentity,
               (try? NativeAgentProtectedPaths.fusionPrivateStorage.validateGrantRoot(url,
                   openedRootDescriptor: root.descriptor.value)) != nil,
               let fence = try? NativeWorkspacePublicationFence(grantID: selection.requestID.uuidString.lowercased(),
                   projectLiveness: selection.agentLiveness) {
                defer { fence.revoke() }
                try? root.cleanLegacyRecovery(authorization: fence, grantID: fence.grantID) { item in
                    try FileManager.default.trashItem(at: item, resultingItemURL: nil)
                }
            }
            guard let reviewedFileCheckpoints else { return }
            let transaction = try NativeReviewedFileTransactionSession(url: url, selection: selection,
                store: reviewedFileCheckpoints)
            defer { transaction.fence.revoke() }
            let recovered = try await transaction.recoverPending()
            if !recovered.isEmpty { NativeGitSession.workingTreeChanged(root: selection.rootIdentity) }
        } catch ProjectAccessError.writeUpgradeRequired {
            return
        } catch {
            if self.selection == selection { errorMessage = error.localizedDescription }
        }
    }

    @discardableResult
    func authorizeLinkedGitPrimary(_ url: URL, selection: ProjectSelectionContext) -> Bool {
        guard repositoryReadOwnerIsAvailable, self.selection == selection else { return false }
        invalidateRepositoryReadScopes()
        guard repositoryReadOwnerIsAvailable, self.selection == selection else { return false }
        linkedGitPrimary = (selection, url)
        return true
    }

    private(set) var remembered: [ProjectGrantRecord] = []
    private(set) var trees: [UUID: ProjectTreeStore] = [:]
    @ObservationIgnored private var quickOpenDiscoveries: [UUID: ProjectQuickOpenDiscovery] = [:]
    private(set) var requestID: UUID?
    private(set) var consentURL: URL?
    private(set) var showHidden = false
    private(set) var profileStatus: ProfileStatus = .current
    private(set) var profileRecoveryGeneration = UUID()
    var isChoosingFolder = false
    var isShowingConsent = false
    var rememberAccess = false
    var errorMessage: String?
    private var hasDeferredOwnerProjectRequest: Bool {
        guard phase == .idle, let requestID else { return false }
        return directOpenProjectRequestID == requestID
    }
    var canChooseFolder: Bool {
        !hasDeferredOwnerProjectRequest && !agentMutationHold && !agentReadPromotionInProgress && phase == .idle && recoveryID == nil && recoveryConfirmationID == nil && quitHoldID == nil && !isClosed && !isConfirmingFileRead && sourceSaves?.isBusy != true
    }
    var isConfirmingProfileRecovery: Bool { recoveryConfirmationID != nil }
    var isConfirmingFileRead: Bool { filePreview?.hasPendingConsent == true }
    var canRequestFilePreview: Bool { canChooseFolder && filePreview?.state == .idle }
    var nativeQuitRefusalReason: String? {
        if agentMutationHold {
            return "Project editing remains paused because an agent operation or command cleanup is unfinished. Stop any running response and wait for cleanup. If no response is running, keep Fusion open and report the blocked cleanup."
        }
        if isClosed { return "A project window is still closing. Wait for its cleanup, then try Quit again." }
        if quitHoldID != nil { return "A project is already preparing to close. Wait for that Quit attempt to finish or cancel it, then try again." }
        if recoveryConfirmationID != nil { return "Project recovery is awaiting a decision. Cancel or resolve its confirmation, then try Quit again." }
        if isConfirmingFileRead { return "A file preview is awaiting consent. Cancel or resolve its consent dialog, then try Quit again." }
        if phase == .picking || phase == .awaitingConsent || hasDeferredOwnerProjectRequest {
            return "Project selection is awaiting a decision. Cancel or finish selecting the folder, then try Quit again."
        }
        if !canPrepareForQuit {
            return "A project change or recovery operation is still in progress. Wait for it to finish, then try Quit again."
        }
        return nil
    }

    var canPrepareForQuit: Bool {
        !hasDeferredOwnerProjectRequest && !agentMutationHold && !isClosed && quitHoldID == nil && recoveryConfirmationID == nil && !isConfirmingFileRead &&
            ((phase == .idle && recoveryID == nil) || (phase == .profileRecoveryFailed && recoveryID != nil))
    }

    /// Rechecks admission after freezing without exposing private close/recovery state.
    var canContinueHeldAgentCommand: Bool {
        agentMutationHold && !agentReadPromotionInProgress && !isClosed && quitHoldID == nil &&
            recoveryConfirmationID == nil && !isConfirmingFileRead && phase == .idle && recoveryID == nil &&
            editors.isEditingSuspended && sourceSaves?.isBusy != true && sourceSaves?.needsReview != true
    }

    @ObservationIgnored private let access: any ProjectAccessServing
    @ObservationIgnored private var reader: any ProjectDirectoryReading
    @ObservationIgnored private let budget: ProjectResourceBudget
    @ObservationIgnored private let cleanupIssue: @MainActor (String) -> Void
    @ObservationIgnored private let profileConflict: @MainActor (UUID) -> Void
    @ObservationIgnored private let windowClosing: @MainActor (UUID) -> Void
    @ObservationIgnored private let windowClosed: @MainActor (UUID) -> Void
    @ObservationIgnored private var openingTask: Task<Void, Never>?
    @ObservationIgnored private var agentReadPromotionInProgress = false
    @ObservationIgnored private var agentReadPromotionTask: Task<Bool, Never>?
    @ObservationIgnored private var restoringReference: NativeChatProjectReference?
    @ObservationIgnored private var requiredPickerProject: NativeChatProjectReference?
    @ObservationIgnored private var completedRestorationID: UUID?
    @ObservationIgnored private var isClosed = false
    @ObservationIgnored private var wantedPanes: Set<UUID> = []
    /// Action-only panes can request a repository reader without fabricating a
    /// hidden Explorer tree. Their scope remains pane-local and is revoked as
    /// soon as the action pane closes, the project changes, or the window
    /// retires.
    @ObservationIgnored private var localWorkerPanes: Set<UUID> = []
    @ObservationIgnored private var repositoryReadScopes: [UUID: WeakProjectRepositoryReadScope] = [:]
    @ObservationIgnored private weak var languageServiceReadScope: ProjectLanguageServiceReadScope?
    @ObservationIgnored private var languageServiceRegistrationInProgress = false
    @ObservationIgnored private var languageServiceInvalidationDepth = 0
    @ObservationIgnored private var languageServiceInvalidationEpoch = UUID()
    @ObservationIgnored private var repositoryIndexActionScopes: [UUID: WeakProjectRepositoryIndexActionScope] = [:]
    @ObservationIgnored private var repositoryIndexInvalidationDepth = 0
    @ObservationIgnored private var repositoryReadsRetired = false
    @ObservationIgnored private var repositoryReadRegistrationInProgress = false
    @ObservationIgnored private var repositoryReadInvalidationEpoch = UUID()
    @ObservationIgnored private var hiddenPreferenceEpoch = UUID()
    @ObservationIgnored private var recentsEpoch = UUID()
    @ObservationIgnored private var authorityEpoch = UUID()
    @ObservationIgnored private var operations: Set<UUID> = []
    @ObservationIgnored private var operationWaiters: [CheckedContinuation<Void, Never>] = []
    private var recoveryConfirmationID: UUID? {
        willSet { if newValue != nil { inputBlockWillBegin() } }
    }
    @ObservationIgnored private var recoveryID: UUID?
    @ObservationIgnored private var recoveryTrees: [ProjectTreeStore] = []
    @ObservationIgnored private var recoveryDrainTask: Task<ProjectProfileDrainOutcome, Never>?
    @ObservationIgnored private var recoveryReaderBound = false
    @ObservationIgnored private var cleanupFailed = false
    @ObservationIgnored private var closeTask: Task<ProjectProfileDrainOutcome, Never>?
    @ObservationIgnored private var quitHoldID: UUID?
    @ObservationIgnored private var quitDrainTask: Task<Bool, Never>?
    @ObservationIgnored private var quitPriorPhase: Phase?
    @ObservationIgnored private var quitPriorRecoveryID: UUID?

    init(windowID: UUID = UUID(), access: any ProjectAccessServing, reader: any ProjectDirectoryReading,
         budget: ProjectResourceBudget, filePreview: ProjectFilePreviewStore? = nil,
         sourceSaves: ProjectSourceSaveController? = nil,
         languageServicePrepare: NativeLanguageServiceRegistry.Prepare? = nil,
         cleanupIssue: @escaping @MainActor (String) -> Void = { _ in },
         profileConflict: @escaping @MainActor (UUID) -> Void = { _ in },
         windowClosing: @escaping @MainActor (UUID) -> Void = { _ in },
         windowClosed: @escaping @MainActor (UUID) -> Void = { _ in }) {
        self.windowID = windowID; self.access = access; self.reader = reader
        self.filePreview = filePreview
        self.sourceSaves = sourceSaves
        self.editors = EditorWindowStore(windowID: windowID, budget: budget)
        self.languageServices = languageServicePrepare.map {
            ProjectLanguageServiceCoordinator(windowID: windowID, prepare: $0)
        }
        self.budget = budget; self.cleanupIssue = cleanupIssue
        self.profileConflict = profileConflict; self.windowClosing = windowClosing; self.windowClosed = windowClosed
        filePreview?.inputBlockWillBegin = { [weak self] in self?.inputBlockWillBegin() }
        sourceSaves?.bind(owner: self)
        languageServices?.bind(to: self)
        editors.languageBindingsWillChange = { [weak languageServices] paneID in
            languageServices?.invalidateBindings(paneID: paneID)
        }
        editors.languageBindingsDidChange = { [weak languageServices] _ in
            languageServices?.reconcileBindings()
        }
    }

    func makeFileAssistanceStore(paneID: UUID) -> NativeFileAssistanceStore {
        NativeFileAssistanceStore(windowID: windowID, paneID: paneID, budget: budget)
    }

    /// A separate metadata tree shares the native budget/reader, never the
    /// visible Explorer's cursor scope. This creates no additional folder grant.
    func makeQuickOpenDiscovery(paneID: UUID,
                                purpose: ProjectQuickOpenDiscovery.Purpose = .quickOpen) -> ProjectQuickOpenDiscovery? {
        quickOpenDiscoveries = quickOpenDiscoveries.filter { !$0.value.isSettled }
        let purposeIsBusy = quickOpenDiscoveries.values.contains {
            $0.purpose == purpose && (purpose == .quickOpen || $0.targetPaneID == paneID)
        }
        let visibleTree = trees[paneID]
        guard let selection, !purposeIsBusy else { return nil }
        if purpose == .composerReference {
            guard canChooseFolder else { return nil }
        } else {
            guard canRequestFilePreview, wantedPanes.contains(paneID),
                  visibleTree?.isResetting == false else { return nil }
        }
        let epoch = authorityEpoch
        let hiddenEpoch = hiddenPreferenceEpoch
        let access = access
        let current: @MainActor () -> Bool = { [weak self, weak visibleTree] in
            guard let self, !self.isClosed, self.phase == .idle, self.recoveryID == nil,
                  self.recoveryConfirmationID == nil, self.quitHoldID == nil,
                  self.authorityEpoch == epoch, self.hiddenPreferenceEpoch == hiddenEpoch,
                  self.selection == selection else { return false }
            if purpose == .composerReference { return self.canChooseFolder }
            return visibleTree != nil && self.wantedPanes.contains(paneID) && self.trees[paneID] === visibleTree
        }
        let provider: ProjectTreeStore.LeaseProvider = {
            guard await current() else { throw ProjectError.cancelled }
            return try await access.childLease(grantID: selection.grantID, windowID: selection.windowID)
        }
        let tree = ProjectTreeStore(windowID: windowID, paneID: UUID(), reader: reader, budget: budget)
        let discovery = ProjectQuickOpenDiscovery(owner: self, selection: selection, targetPaneID: paneID,
            tree: tree, showHidden: visibleTree?.showHidden ?? showHidden, leaseProvider: provider,
            purpose: purpose, repositoryBudget: budget, repositoryService: access as? any ProjectRepositoryReadServing,
            ownerIsCurrent: current)
        quickOpenDiscoveries[tree.paneID] = discovery
        return discovery
    }

    private func retireQuickOpenDiscoveries() {
        quickOpenInvalidated(nil)
        for discovery in quickOpenDiscoveries.values { discovery.retire() }
    }

    private func drainQuickOpenDiscoveries() async {
        let captured = quickOpenDiscoveries
        for discovery in captured.values { await discovery.retire().value }
        for (id, discovery) in captured where quickOpenDiscoveries[id] === discovery {
            quickOpenDiscoveries.removeValue(forKey: id)
        }
    }

    func ownsDiscovery(_ discovery: ProjectQuickOpenDiscovery) -> Bool {
        discovery.owner === self && quickOpenDiscoveries[discovery.tree.paneID] === discovery &&
            discovery.selection == selection && discovery.isCurrent
    }

    func containsDiscoveredFile(_ entry: ProjectEntry, discovery: ProjectQuickOpenDiscovery) -> Bool {
        ownsDiscovery(discovery) && discovery.contains(entry)
    }

    func containsRepositorySearchHit(_ hit: ProjectRepositorySearch.Hit, discovery: ProjectQuickOpenDiscovery) -> Bool {
        ownsDiscovery(discovery) && discovery.contains(hit)
    }

    /// Native selection from this owner's current search result. Once accepted,
    /// the bounded preview owns the exact file intent; dismissing search does not
    /// revoke that intent. Fresh content-lease/identity checks still run normally.
    @discardableResult
    func requestDiscoveredFileInEditor(_ entry: ProjectEntry, discovery: ProjectQuickOpenDiscovery,
                                      onReadReady: @escaping (UUID, UUID) -> Void) -> Bool {
        let paneID = discovery.targetPaneID
        guard canRequestFilePreview, containsDiscoveredFile(entry, discovery: discovery),
              let selection, let visibleTree = trees[paneID], wantedPanes.contains(paneID),
              let pane = editors.pane(paneID: paneID), !pane.isRetired, !pane.isEditingSuspended,
              let filePreview, filePreview.windowID == windowID else { return false }
        let epoch = authorityEpoch
        return filePreview.requestApprovedFile(selection: selection, entry: entry, paneID: paneID,
            authorityEpoch: epoch, onReadReady: onReadReady) { [weak self, weak visibleTree, weak pane] in
                guard let self, let visibleTree, let pane else { return false }
                return !self.isClosed && self.phase == .idle && self.recoveryID == nil &&
                    self.recoveryConfirmationID == nil && self.quitHoldID == nil &&
                    self.authorityEpoch == epoch && self.selection == selection &&
                    self.wantedPanes.contains(paneID) && self.trees[paneID] === visibleTree &&
                    self.editors.pane(paneID: paneID) === pane && !pane.isRetired && !pane.isEditingSuspended
            }
    }

    var canLocateGitRecovery: Bool { selection == nil || openedProjectURL?.selection == selection }

    func makeGitRecoveryOperation(request: NativeGitRecoveryOperation.Request) -> NativeGitRecoveryOperation {
        let repository = openedProjectURL.flatMap { opened -> NativeGitIndexRecoveryLocation.Repository? in
            guard opened.selection == selection else { return nil }
            return .init(url: opened.url, identity: opened.selection.rootIdentity)
        }
        return NativeGitRecoveryOperation(rootURL: NativeGitIndexRecoveryLocation.rootURL, request: request,
                                          budget: budget, repository: repository)
    }

    func gitDiscardHasClearEditor(path: Data? = nil) -> Bool {
        guard sourceSaves?.isBusy != true, sourceSaves?.needsReview != true,
              let selection else { return false }
        let components = path?.split(separator: 47).map { Data($0) }
        return !editors.panes.values.contains { pane in
            pane.buffers.contains { buffer in
                guard buffer.isModified, let source = buffer.document.source,
                      source.rootIdentity == selection.rootIdentity else { return false }
                return components == nil || source.relativePath.components.map(\.bytes) == components
            }
        }
    }

    func makeGitSession(paneID: UUID, gitJournalRoot: URL? = nil,
                        commitIdentityHomeForTesting: URL? = nil) -> NativeGitSession? {
        guard let service = access as? any ProjectRepositoryReadServing,
              let scope = ProjectRepositoryReadScope.request(in: self, paneID: paneID) else { return nil }
        let budget = self.budget
        let linkedPrimaryURL = linkedGitPrimaryURL(for: scope.selection)
        let writer = access as? any ProjectRepositoryIndexWriteServing
        let makeMutation: NativeGitSession.MakeMutationOperation?
        let makeRepositoryMutation: NativeGitSession.MakeRepositoryMutation?
        if let service = writer {
            makeMutation = { [weak self] anchor, intent, id, generation, current in
                guard let self,
                      let actionScope = ProjectRepositoryIndexActionScope.request(in: self, paneID: paneID,
                        intent: intent, anchorIsCurrent: { [weak self] in
                            guard current(), let self else { return false }
                            return (intent.action != .discard && intent.action != .resolve) ||
                                self.gitDiscardHasClearEditor(path: intent.rawPath)
                        }) else { throw ProjectAccessError.staleSelection }
                let authorization = try actionScope.authorizeOperation()
                if intent.action == .commit {
                    var commitHooks = NativeGitCommitOperation.TestHooks()
#if DEBUG && !FUSION_RELEASE_BUILD
                    commitHooks.identityHome = commitIdentityHomeForTesting
#endif
                    let operation = NativeGitCommitOperation(authorization: authorization, actionScope: actionScope,
                        service: service, operationID: id, generation: generation, budget: budget,
                        hooksForTesting: commitHooks)
                    _ = actionScope.onRevocation { [weak operation] in operation?.cancel() }
                    return operation
                }
                let operation = NativeGitIndexMutationOperation(authorization: authorization,
                    actionScope: actionScope, anchor: anchor, service: service,
                    journalRoot: gitJournalRoot ?? NativeGitIndexRecoveryLocation.rootURL,
                    discardCheckpoints: self.reviewedFileCheckpoints,
                    operationID: id, generation: generation, budget: budget)
                _ = actionScope.onRevocation { [weak operation] in operation?.cancel() }
                return operation
            }
            makeRepositoryMutation = { [weak self] intent, id, generation, destination, current in
                guard linkedPrimaryURL == nil, let self, let actionScope = ProjectRepositoryIndexActionScope.request(in: self,
                    paneID: paneID, intent: intent, anchorIsCurrent: { [weak self] in
                        guard current(), let self else { return false }
                        return intent.action != .switchBranch || self.gitDiscardHasClearEditor()
                    }) else { throw ProjectAccessError.staleSelection }
                let authorization = try actionScope.authorizeOperation()
                if intent.branch != nil {
                    let operation = NativeGitBranchMutationOperation(authorization: authorization, actionScope: actionScope,
                        service: service, operationID: id, generation: generation, budget: budget)
                    _ = actionScope.onRevocation { [weak operation] in operation?.cancel() }
                    return operation
                }
                guard intent.worktree != nil, let destination else { throw ProjectAccessError.staleSelection }
                let operation = NativeGitWorktreeOperation(authorization: authorization, actionScope: actionScope,
                    service: service, destination: destination, budget: budget, operationID: id, generation: generation)
                _ = actionScope.onRevocation { [weak operation] in operation?.cancel() }
                return operation
            }
        } else { makeMutation = nil; makeRepositoryMutation = nil }
        return NativeGitSession(scope: scope, makePreviewOperation: { authorization, id, generation, deadline, anchor in
            let lease = try await service.repositoryReadLease(authorization: authorization)
            // The preview receives fresh authority; its status anchor is data.
            // Adopt a late lease immediately, just as for a status read.
            return NativeGitReadOperation(lease: lease, request: .selectedFile(anchor),
                operationID: id, generation: generation, deadline: deadline, budget: budget, linkedPrimaryURL: linkedPrimaryURL)
        }, makeMutationOperation: makeMutation, makeRepositoryRead: { authorization, id, generation, deadline, request in
            let lease = try await service.repositoryReadLease(authorization: authorization)
            return NativeGitReadOperation(lease: lease, request: request, operationID: id, generation: generation,
                deadline: deadline, budget: budget, linkedPrimaryURL: linkedPrimaryURL)
        }, makeRepositoryMutation: makeRepositoryMutation) { authorization, id, generation, deadline in
            let lease = try await service.repositoryReadLease(authorization: authorization)
            // There is no cancellation check/await between receiving this lease
            // and constructing its owner, including when the mint returns late.
            return NativeGitReadOperation(lease: lease, operationID: id, generation: generation,
                                          deadline: deadline, budget: budget, linkedPrimaryURL: linkedPrimaryURL)
        }
    }

    func makeGitWorktreeDestination(_ picked: NativeGitWorktreeDestinationSelection) throws -> NativeGitWorktreeDestinationGrant {
        try NativeGitWorktreeDestinationGrant(selection: picked, budget: budget)
    }

    /// Mints one retained source lease for Local Worker provisioning. The
    /// caller must construct its exact native operation immediately after this
    /// returns; this method never returns a path or a reusable project grant.
    func makeLocalWorkerProvisioningSource(paneID: UUID) async throws -> NativeLocalWorkerProvisioningSource {
        guard let service = access as? any ProjectRepositoryReadServing,
              let scope = ProjectRepositoryReadScope.request(in: self, paneID: paneID) else {
            throw ProjectAccessError.staleSelection
        }
        let authorization = try scope.authorizeRetainedOperation()
        let lease = try await service.repositoryReadLease(authorization: authorization)
        return NativeLocalWorkerProvisioningSource(scope: scope, lease: lease)
    }

    /// Mints fresh, non-persisted source authority for one explicit Local
    /// Worker Start/Resume action. The pane registry, not a task record or its
    /// stored approval-mode label, admits this request. No Explorer tree is
    /// created for the action-only pane.
    func makeLocalWorkerRuntimeSource(paneID: UUID) async throws -> NativeLocalWorkerRuntimeSource {
        guard localWorkerPanes.contains(paneID),
              let service = access as? any ProjectRepositoryReadServing,
              let scope = ProjectRepositoryReadScope.request(in: self, paneID: paneID) else {
            throw ProjectAccessError.staleSelection
        }
        let authorization = try scope.authorizeRetainedOperation()
        let lease = try await service.repositoryReadLease(authorization: authorization)
        return NativeLocalWorkerRuntimeSource(scope: scope, lease: lease)
    }

    func registerRepositoryReadScope(_ scope: ProjectRepositoryReadScope) -> Bool {
        guard repositoryReadOwnerIsAvailable, recoveryConfirmationID == nil,
              !repositoryReadRegistrationInProgress,
              scope.selection == selection, scope.selection.windowID == windowID,
              repositoryReadPaneIsActive(scope.paneID) else { return false }
        repositoryReadRegistrationInProgress = true
        defer { repositoryReadRegistrationInProgress = false }
        let epoch = repositoryReadInvalidationEpoch
        // One retained native read scope per pane. Other panes keep theirs.
        invalidateRepositoryReadScopes(paneIDs: [scope.paneID], advancingEpoch: false, invalidatingIndexActions: false)
        guard repositoryReadInvalidationEpoch == epoch, repositoryReadOwnerIsAvailable,
              recoveryConfirmationID == nil, scope.selection == selection,
              repositoryReadPaneIsActive(scope.paneID) else { return false }
        repositoryReadScopes = repositoryReadScopes.filter { $0.value.value != nil }
        repositoryReadScopes[scope.id] = WeakProjectRepositoryReadScope(scope)
        return true
    }

    func registerLanguageServiceReadScope(_ scope: ProjectLanguageServiceReadScope) -> Bool {
        guard languageServiceOwnerIsAvailable, recoveryConfirmationID == nil, !languageServiceRegistrationInProgress,
              scope.selection == selection, scope.selection.windowID == windowID else { return false }
        languageServiceRegistrationInProgress = true
        defer { languageServiceRegistrationInProgress = false }
        let epoch = languageServiceInvalidationEpoch
        let previous = languageServiceReadScope
        languageServiceReadScope = nil
        previous?.revoke()
        // A revocation callback can reenter the picker/recovery/close paths,
        // including returning to idle with the same selection. Epochs catch it.
        guard languageServiceInvalidationEpoch == epoch, languageServiceOwnerIsAvailable, recoveryConfirmationID == nil,
              scope.selection == selection, scope.selection.windowID == windowID else { return false }
        languageServiceReadScope = scope
        return true
    }

    func isLanguageServiceReadScopeCurrent(_ scope: ProjectLanguageServiceReadScope) -> Bool {
        languageServiceOwnerIsAvailable && scope.selection == selection &&
            scope.selection.windowID == windowID && languageServiceReadScope === scope
    }

    private var languageServiceOwnerIsAvailable: Bool {
        !isClosed && !repositoryReadsRetired && languageServiceInvalidationDepth == 0 && phase == .idle && recoveryID == nil &&
            quitHoldID == nil && profileStatus == .current
    }

    private func invalidateLanguageServiceReadScope() {
        languageServiceInvalidationDepth += 1
        defer { languageServiceInvalidationDepth -= 1 }
        languageServiceInvalidationEpoch = UUID()
        languageServices?.invalidate()
        let scope = languageServiceReadScope
        languageServiceReadScope = nil
        scope?.revoke()
    }

    func isRepositoryReadScopeCurrent(_ scope: ProjectRepositoryReadScope) -> Bool {
        repositoryReadOwnerIsAvailable && scope.selection == selection &&
            scope.selection.windowID == windowID && repositoryReadPaneIsActive(scope.paneID) &&
            repositoryReadScopes[scope.id]?.value === scope
    }

    private func repositoryReadPaneIsActive(_ paneID: UUID) -> Bool {
        (wantedPanes.contains(paneID) && trees[paneID] != nil) || localWorkerPanes.contains(paneID)
    }

    private var repositoryReadOwnerIsAvailable: Bool {
        !isClosed && !repositoryReadsRetired && phase == .idle && recoveryID == nil &&
            quitHoldID == nil && profileStatus == .current
    }

    func registerRepositoryIndexActionScope(_ scope: ProjectRepositoryIndexActionScope) -> Bool {
        guard repositoryIndexOwnerIsAvailable, repositoryIndexInvalidationDepth == 0,
              scope.selection == selection, scope.selection.windowID == windowID,
              wantedPanes.contains(scope.paneID), trees[scope.paneID] != nil else { return false }
        repositoryIndexActionScopes = repositoryIndexActionScopes.filter {
            $0.value.value.map { !$0.isRevoked } == true
        }
        // A second explicit click cannot replace the first action's owner.
        // Actual repository occupancy/cleanup is separately held by the writer
        // registry, including after a scope is revoked.
        guard !repositoryIndexActionScopes.values.contains(where: { $0.value?.paneID == scope.paneID }) else {
            return false
        }
        repositoryIndexActionScopes[scope.id] = WeakProjectRepositoryIndexActionScope(scope)
        return true
    }

    func isRepositoryIndexActionScopeCurrent(_ scope: ProjectRepositoryIndexActionScope) -> Bool {
        repositoryIndexOwnerIsAvailable && repositoryIndexInvalidationDepth == 0 &&
            scope.selection == selection && scope.selection.windowID == windowID &&
            wantedPanes.contains(scope.paneID) && trees[scope.paneID] != nil &&
            repositoryIndexActionScopes[scope.id]?.value === scope
    }

    private var repositoryIndexOwnerIsAvailable: Bool {
        repositoryReadOwnerIsAvailable && recoveryConfirmationID == nil && !agentMutationHold
    }

    private func invalidateRepositoryIndexActionScopes(paneIDs: Set<UUID>?) {
        repositoryIndexInvalidationDepth += 1
        defer { repositoryIndexInvalidationDepth -= 1 }
        let removed = repositoryIndexActionScopes.filter { _, reference in
            guard let scope = reference.value else { return true }
            return paneIDs == nil || paneIDs!.contains(scope.paneID)
        }
        for id in removed.keys { repositoryIndexActionScopes.removeValue(forKey: id) }
        for reference in removed.values { reference.value?.revoke() }
    }

    private func invalidateRepositoryReadScopes(paneIDs: Set<UUID>? = nil, advancingEpoch: Bool = true,
                                              invalidatingIndexActions: Bool = true) {
        if advancingEpoch { repositoryReadInvalidationEpoch = UUID() }
        if invalidatingIndexActions { invalidateRepositoryIndexActionScopes(paneIDs: paneIDs) }
        let removed = repositoryReadScopes.filter { _, reference in
            guard let scope = reference.value else { return true }
            return paneIDs == nil || paneIDs!.contains(scope.paneID)
        }
        // Remove registration before invoking callbacks, which may reenter.
        for id in removed.keys { repositoryReadScopes.removeValue(forKey: id) }
        for reference in removed.values { reference.value?.revoke() }
    }

    func loadRecents() async {
        guard let operation = beginOperation() else { return }
        defer { endOperation(operation.id) }
        let epoch = UUID(); recentsEpoch = epoch
        do {
            _ = try await access.loadProfile()
            guard isCurrent(operation.epoch) else { return }
            let records = try await access.rememberedGrants()
            if isCurrent(operation.epoch), recentsEpoch == epoch { remembered = records }
        } catch {
            if isCurrent(operation.epoch), recentsEpoch == epoch {
                noteProfileConflict(error)
                errorMessage = "Saved projects are unavailable. Existing project files have not been changed."
            }
        }
    }

    var isRestoringProject: Bool { restoringReference != nil }

    /// Restore only through the device-owned remembered grant. A chat reference
    /// remains inert metadata; selection is not published until the service has
    /// resolved and validated the matching bookmark.
    @discardableResult
    func restoreProject(_ reference: NativeChatProjectReference, grantID: ProjectGrantID? = nil) async -> Bool {
        if isRestoringProject {
            if phase == .opening { await cancelOpening() }
            else { await openingTask?.value }
        }
        guard !Task.isCancelled, canChooseFolder, !isClosed else { return false }
        filePreview?.closePreview()
        let id = UUID()
        requestID = id; restoringReference = reference; completedRestorationID = nil
        consentURL = nil; phase = .opening; errorMessage = nil
        let task = Task<Void, Never> { [weak self] in await self?.restore(reference: reference, grantID: grantID, request: id) }
        openingTask = task
        await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
        return !Task.isCancelled && completedRestorationID == id && phase == .idle
    }

    func cancelProjectRestoration() async {
        guard isRestoringProject else { return }
        if phase == .opening { await cancelOpening() }
        else { await openingTask?.value }
    }

    private(set) var isChatAgentFolderConsent = false
    @ObservationIgnored private var directOpenProjectRequestID: UUID?

    @discardableResult
    func chooseFolder(forAgentChat: Bool = false, requiringProject: NativeChatProjectReference? = nil,
                      ownerOpenProject: Bool = false) -> UUID? {
        guard canChooseFolder, !isClosed else { return nil }
        let id = UUID()
        isChatAgentFolderConsent = forAgentChat
        requiredPickerProject = requiringProject
        directOpenProjectRequestID = ownerOpenProject && !forAgentChat && requiringProject == nil ? id : nil
        let keepCurrentProject = directOpenProjectRequestID == id && selection != nil
        requestID = id
        if !keepCurrentProject {
            filePreview?.closePreview()
            phase = .picking
            errorMessage = nil
        }
        consentURL = nil; rememberAccess = true
        isChoosingFolder = true
        return id
    }

    /// A currently loaded metadata row is only an observation. The separate
    /// broker presents one-file consent before any content lease can be minted.
    @discardableResult
    func requestFilePreview(_ entry: ProjectEntry, paneID: UUID, opensInEditor: Bool = false,
                            onReadReady: ((UUID, UUID) -> Void)? = nil) -> Bool {
        guard canRequestFilePreview, let filePreview, filePreview.windowID == windowID,
              let selection, let tree = trees[paneID], wantedPanes.contains(paneID),
              tree.containsCurrent(entry), tree.context == ProjectTreeStore.Context(profileID: selection.profileID,
                grantID: selection.grantID, grantRevision: selection.grantRevision, rootIdentity: selection.rootIdentity) else { return false }
        let epoch = authorityEpoch, generation = tree.generation
        let accepted = filePreview.request(selection: selection, entry: entry, paneID: paneID, authorityEpoch: epoch,
            opensInEditor: opensInEditor, onReadReady: onReadReady) { [weak self, weak tree] in
            guard let self, let tree else { return false }
            return !self.isClosed && self.phase == .idle && self.recoveryID == nil && self.recoveryConfirmationID == nil &&
                self.authorityEpoch == epoch && self.selection == selection && self.wantedPanes.contains(paneID) &&
                self.trees[paneID] === tree && tree.generation == generation && tree.containsCurrent(entry)
        }
        if !accepted, let message = filePreview.errorMessage { errorMessage = message }
        return accepted
    }

    /// A native Explorer activation is the user's exact file-read intent under
    /// the already selected project. The preview store keeps the same bounded
    /// reader and exact source transfer without presenting another read sheet.
    @discardableResult
    func requestFileInEditor(_ entry: ProjectEntry, paneID: UUID,
                             onReadReady: @escaping (UUID, UUID) -> Void) -> Bool {
        guard canRequestFilePreview, let filePreview, filePreview.windowID == windowID,
              let selection, let tree = trees[paneID], wantedPanes.contains(paneID),
              tree.containsCurrent(entry), tree.context == ProjectTreeStore.Context(profileID: selection.profileID,
                grantID: selection.grantID, grantRevision: selection.grantRevision, rootIdentity: selection.rootIdentity) else { return false }
        let epoch = authorityEpoch, generation = tree.generation
        let accepted = filePreview.requestApprovedFile(selection: selection, entry: entry, paneID: paneID,
            authorityEpoch: epoch, onReadReady: onReadReady) { [weak self, weak tree] in
            guard let self, let tree else { return false }
            return !self.isClosed && self.phase == .idle && self.recoveryID == nil && self.recoveryConfirmationID == nil &&
                self.authorityEpoch == epoch && self.selection == selection && self.wantedPanes.contains(paneID) &&
                self.trees[paneID] === tree && tree.generation == generation && tree.containsCurrent(entry)
        }
        if !accepted, let message = filePreview.errorMessage { errorMessage = message }
        return accepted
    }

    func canOpenPreviewInEditor(paneID: UUID) -> Bool {
        guard !isClosed, phase == .idle, recoveryID == nil, recoveryConfirmationID == nil,
              quitHoldID == nil, wantedPanes.contains(paneID), let selection,
              let consent = filePreview?.consent, filePreview?.state == .preview else { return false }
        return consent.selection == selection && consent.source.paneID == paneID &&
            consent.source.authorityEpoch == authorityEpoch
    }

    func openPreviewInEditor(previewID: UUID, documentID: UUID, paneID: UUID,
                             isCurrent: @escaping () -> Bool) throws -> EditorBufferStore {
        guard canOpenPreviewInEditor(paneID: paneID), let filePreview else { throw EditorPaneError.stalePreview }
        return try filePreview.openInEditor(into: editors, previewID: previewID, documentID: documentID, paneID: paneID) { [weak self] in
            self?.canOpenPreviewInEditor(paneID: paneID) == true && isCurrent()
        }
    }

    /// Equality-only observation for verified creation during close. This UUID
    /// carries no write capability or permission to adopt a source by itself.
    var createdFileAuthorityEpoch: UUID { authorityEpoch }

    /// Retain the draft's actual window/pane/project identity across the save
    /// panel and asynchronous creation. A different selected project cannot
    /// inherit the newly-created source's Save eligibility.
    func createFileFromDraft(bufferID: UUID, paneID: UUID, isCurrent: @escaping () -> Bool) {
        guard canChooseFolder, let pane = editors.pane(paneID: paneID),
              let buffer = pane.buffers.first(where: { $0.id == bufferID }),
              buffer.document.source == nil, isCurrent() else { return }
        let selected = selection, epoch = authorityEpoch, generation = buffer.sourceGeneration
        let ownerCurrent = { [weak self, weak pane, weak buffer] in
            guard let self, let pane, let buffer else { return false }
            return !self.isClosed && self.phase == .idle && self.quitHoldID == nil &&
                !self.agentMutationHold && self.selection == selected && self.authorityEpoch == epoch &&
                self.editors.pane(paneID: paneID) === pane && pane.buffers.contains(where: { $0 === buffer }) &&
                buffer.sourceGeneration == generation && !buffer.session.isClosed && isCurrent()
        }
        buffer.createFile(isCurrent: ownerCurrent) { [weak self, weak pane, weak buffer] receipt in
            guard let self, let pane, let buffer, let selected,
                  receipt.relativePath(in: selected.rootIdentity) != nil else { return }
            if ownerCurrent() {
                _ = pane.adoptCreatedFile(receipt, bufferID: buffer.id, selection: selected,
                    authorityEpoch: epoch, ownerIsCurrent: ownerCurrent)
            }
            self.refreshMetadataAfterCreatedFile(receipt, selection: selected)
        }
    }

    /// Metadata refresh is independent of editor adoption and close approval.
    /// A successful file remains visible if a later save is cancelled.
    func refreshMetadataAfterCreatedFile(_ receipt: VerifiedCreatedFile, selection selected: ProjectSelectionContext) {
        guard !isClosed, selection == selected,
              let relativePath = receipt.relativePath(in: selected.rootIdentity) else { return }
        for tree in trees.values {
            Task { [weak self, weak tree] in
                guard let self, !self.isClosed, self.selection == selected, let tree else { return }
                await tree.refresh(relativePath.parent ?? .root)
            }
        }
    }

    /// Production Save admission must use this retained-owner check. Merely
    /// constructing a source binding or a low-level test ticket is insufficient.
    func isSourceSaveEligible(bufferID: UUID, paneID: UUID) -> Bool {
        guard !isClosed, phase == .idle, recoveryID == nil, recoveryConfirmationID == nil,
              quitHoldID == nil, wantedPanes.contains(paneID), let selection,
              editors.isSourceSaveEligible(bufferID: bufferID, paneID: paneID),
              let source = editors.pane(paneID: paneID)?.buffers.first(where: { $0.id == bufferID })?.document.source else { return false }
        return source.profileID == selection.profileID && source.windowID == windowID && source.paneID == paneID &&
            source.grantID == selection.grantID && source.grantRevision == selection.grantRevision &&
            source.rootIdentity == selection.rootIdentity && source.authorityEpoch == authorityEpoch
    }

    /// The retained project owner, not a disposable view or supplied document,
    /// enrolls the exact prepared operation for eventual private reconciliation.
    func enrollSourceSaveReconciliation(operation: ProjectFileWriteOperation,
                                        bufferID: UUID, paneID: UUID) -> Bool {
        guard isSourceSaveEligible(bufferID: bufferID, paneID: paneID),
              operation.key.accessKey.context.selection == selection else { return false }
        let selection = operation.key.accessKey.context.selection
        return editors.enrollSourceSaveReconciliation(operation: operation,
            bufferID: bufferID, paneID: paneID) { [weak self] in
            guard let self else { return false }
            return self.isSourceSaveEligible(bufferID: bufferID, paneID: paneID) &&
                self.selection == selection
        }
    }

    /// Workspace layout changes call this before scheduling async tree cleanup.
    /// A late consent/read result cannot occupy a removed pane in that gap.
    func invalidateFilePreview(keepingPaneIDs: Set<UUID>) {
        if let owner = filePreview?.ownerPaneID, !keepingPaneIDs.contains(owner) { filePreview?.closePreview() }
    }

    /// Called by the synchronous native will-close callback, before its Task can
    /// run. The later async close remains responsible for joining real cleanup.
    func prepareForWindowClose() {
        agentReadPromotionTask?.cancel()
        retireQuickOpenDiscoveries()
        languageServices?.close()
        repositoryReadsRetired = true
        invalidateLanguageServiceReadScope()
        invalidateRepositoryReadScopes()
        sourceSaves?.suspendAndCancel(retiring: true)
        filePreview?.retire()
    }

    /// Nonterminal retirement of access only. Editable copies and undo survive
    /// a refused Quit. This deliberately does not call close() or recovery.
    func beginQuitHold(_ id: UUID) -> Bool {
        guard canPrepareForQuit else { return false }
        agentReadPromotionTask?.cancel()
        languageServices?.freeze()
        sourceSaves?.suspendAndCancel()
        quitPriorPhase = phase; quitPriorRecoveryID = recoveryID
        quitHoldID = id; quitDrainTask = nil; phase = .preparingQuit
        authorityEpoch = UUID(); recentsEpoch = UUID(); hiddenPreferenceEpoch = UUID()
        filePreview?.closePreview()
        // Detach once before the caller captures its internal frozen receipt.
        selection = nil
        editors.detachSources()
        return true
    }

    func drainQuitHold(_ id: UUID) async -> Bool {
        guard quitHoldID == id, !isClosed else { return false }
        if let quitDrainTask {
            let base = await quitDrainTask.value
            let language = await languageServices?.drain() ?? true
            return base && language && quitHoldID == id && !isClosed
        }
        let task = Task { @MainActor [self] in
            var succeeded = await sourceSaves?.drain() ?? true
            await filePreview?.drain()
            await drainQuickOpenDiscoveries()
            do { try await access.closeWindow(windowID) }
            catch { succeeded = false; reportCleanupFailure() }
            await openingTask?.value
            await waitForOperations()
            if let recoveryDrainTask { _ = await recoveryDrainTask.value }
            for tree in Array(trees.values) + recoveryTrees { await tree.close() }
            guard quitHoldID == id, !isClosed, phase == .preparingQuit,
                  recoveryID == quitPriorRecoveryID else { return false }
            trees.removeAll()
            return succeeded
        }
        quitDrainTask = task
        let base = await task.value
        let language = await languageServices?.drain() ?? true
        return base && language && quitHoldID == id && !isClosed
    }

    func cancelQuitHold(_ id: UUID) {
        guard quitHoldID == id, !isClosed else { return }
        if phase == .preparingQuit, recoveryID == quitPriorRecoveryID {
            phase = quitPriorPhase ?? .idle
        }
        quitHoldID = nil; quitDrainTask = nil; quitPriorPhase = nil; quitPriorRecoveryID = nil
        sourceSaves?.resumeAdmission()
        languageServices?.thaw()
        // Access is not silently reacquired. Copies remain usable; the user can
        // select a folder again through normal consent.
    }

    /// Only the SwiftUI file importer calls this entry point. Programmatic
    /// results keep the separate consent step, even for a matching request ID.
    func userPickerCompleted(_ result: Result<[URL], Error>, request expected: UUID) {
        completePicker(result, request: expected, fromUserPicker: true)
    }

    func pickerCompleted(_ result: Result<[URL], Error>, request expected: UUID) {
        completePicker(result, request: expected, fromUserPicker: false)
    }

    private func completePicker(_ result: Result<[URL], Error>, request expected: UUID,
                                fromUserPicker: Bool) {
        guard requestID == expected, consentURL == nil,
              phase == .picking || hasDeferredOwnerProjectRequest, !isClosed else { return }
        let keptCurrentProject = hasDeferredOwnerProjectRequest
        isChoosingFolder = false
        switch result {
        case .success(let urls):
            guard urls.count == 1, let url = urls.first, url.isFileURL else {
                finishRequest(); errorMessage = "Choose one local folder."; return
            }
            if let requiredPickerProject,
               NativeChatProjectReference.forFolder(url, displayName: requiredPickerProject.displayName)?.key != requiredPickerProject.key {
                finishRequest()
                errorMessage = "Choose this chat’s project folder. A different folder cannot restore its access."
                return
            }
            if fromUserPicker, directOpenProjectRequestID == expected,
               !isChatAgentFolderConsent, requiredPickerProject == nil {
                // The owner's exact picker choice is the consent for this folder.
                if keptCurrentProject {
                    filePreview?.closePreview()
                    errorMessage = nil
                }
                phase = .opening
                openingTask = Task { [weak self] in
                    await self?.open(url: url, request: expected, persistence: .rememberedWithAgentReading)
                }
            } else {
                consentURL = url; rememberAccess = true
                if !keptCurrentProject { phase = .awaitingConsent }
                isShowingConsent = true
            }
        case .failure:
            finishRequest(); errorMessage = "The folder could not be selected. Your previous project is still open."
        }
    }

    func pickerCancelled(request expected: UUID) {
        guard requestID == expected, consentURL == nil,
              phase == .picking || hasDeferredOwnerProjectRequest else { return }
        finishRequest()
    }

    /// Sheet dismissal may precede a button action. The presentation Boolean
    /// alone never removes the pending URL/transaction.
    func cancelConsent() {
        guard consentURL != nil, phase == .awaitingConsent || hasDeferredOwnerProjectRequest else { return }
        finishRequest()
    }

    func confirmConsent() {
        guard phase == .awaitingConsent || hasDeferredOwnerProjectRequest,
              let requestID, let url = consentURL, !isClosed else { return }
        if hasDeferredOwnerProjectRequest {
            filePreview?.closePreview()
            errorMessage = nil
        }
        let persistence: ProjectGrantPersistence
        if rememberAccess {
            persistence = .rememberedWithAgentReading
        } else {
            persistence = .sessionOnly
        }
        phase = .opening; isShowingConsent = false
        openingTask = Task { [weak self] in
            await self?.open(url: url, request: requestID, persistence: persistence)
        }
    }

    /// The Agent Access panel supplies a fresh human-selected URL. Persist only
    /// the read-consent portion for an already remembered project; editing and
    /// command hosts remain owned by the current window session.
    func rememberAgentReading(pickerURL: URL, for expected: ProjectSelectionContext) async -> Bool {
        guard canChooseFolder, selection == expected, expected.persistence == .remembered,
              let operation = beginOperation() else {
            return expected.allowsAgentReading && selection == expected
        }
        agentReadPromotionInProgress = true
        defer {
            agentReadPromotionTask = nil
            agentReadPromotionInProgress = false
            endOperation(operation.id)
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return false }
            do {
                try await access.rememberAgentReading(pickerURL: pickerURL, current: expected)
                try Task.checkCancellation()
                guard isCurrent(operation.epoch), selection == expected else { return false }
                await loadRecents()
                return !Task.isCancelled && isCurrent(operation.epoch) && selection == expected
            } catch {
                // Cleanup uncertainty is durable state, so latch and disclose it
                // even when the originating window has already retired.
                if error as? ProjectAccessError == .cleanupFailed {
                    reportCleanupFailure()
                }
                guard selection == expected, !isClosed else { return false }
                if error as? ProjectAccessError != .cleanupFailed {
                    errorMessage = "Agent access is active for this window, but it could not be remembered."
                }
                return false
            }
        }
        agentReadPromotionTask = task
        return await withTaskCancellationHandler(
            operation: { await task.value },
            onCancel: { task.cancel() }
        )
    }

    func cancelOpening() async {
        guard phase == .opening, let id = requestID, let operation = beginOperation() else { return }
        defer { endOperation(operation.id) }
        // Keep this window unavailable to another picker until exact cleanup
        // finishes. Acknowledging publication is a short non-cancellable phase.
        phase = .closing
        openingTask?.cancel()
        do { try await access.cancelSelection(requestID: id, windowID: windowID) }
        catch { reportCleanupFailure() }
        await openingTask?.value
        if isCurrent(operation.epoch), requestID == id { finishRequest() }
    }

    func syncPanes(_ paneIDs: [UUID]) async {
        guard !isClosed, quitHoldID == nil else { return }
        let removedPaneIDs = wantedPanes.subtracting(paneIDs)
        wantedPanes = Set(paneIDs)
        if !removedPaneIDs.isEmpty { quickOpenInvalidated(removedPaneIDs) }
        let retiringDiscoveries = quickOpenDiscoveries.filter { removedPaneIDs.contains($0.value.targetPaneID) }
        for discovery in retiringDiscoveries.values { discovery.retire() }
        if !removedPaneIDs.isEmpty { invalidateRepositoryReadScopes(paneIDs: removedPaneIDs) }
        invalidateFilePreview(keepingPaneIDs: wantedPanes)
        if recoveryID != nil { recoveryReaderBound = false }
        guard let operation = beginOperation() else { return }
        defer { endOperation(operation.id) }
        for discovery in retiringDiscoveries.values { await discovery.retire().value }
        for (id, discovery) in retiringDiscoveries where quickOpenDiscoveries[id] === discovery {
            quickOpenDiscoveries.removeValue(forKey: id)
        }
        let removed = trees.filter { !wantedPanes.contains($0.key) }
        for (id, old) in removed {
            // A previous close can suspend while another layout keeps this ID.
            // Never remove a newly retained/replaced pane from that older batch.
            guard isCurrent(operation.epoch) else { return }
            guard !wantedPanes.contains(id), trees[id] === old else { continue }
            trees.removeValue(forKey: id)
            await old.close()
        }
        guard isCurrent(operation.epoch) else { return }
        for id in paneIDs where wantedPanes.contains(id) && trees[id] == nil {
            guard isCurrent(operation.epoch) else { return }
            let tree = ProjectTreeStore(windowID: windowID, paneID: id, reader: reader, budget: budget)
            trees[id] = tree
            await configure(tree, for: selection, epoch: operation.epoch)
        }
    }

    /// Local Worker panes need a retained read scope for a single provisioning
    /// operation, but have no visible directory tree. Keep their lifecycle
    /// separate so adding the worker never performs an implicit folder scan.
    func syncLocalWorkerPanes(_ paneIDs: [UUID]) {
        guard !isClosed, quitHoldID == nil else { return }
        let incoming = Set(paneIDs)
        let removed = localWorkerPanes.subtracting(incoming)
        localWorkerPanes = incoming
        if !removed.isEmpty { invalidateRepositoryReadScopes(paneIDs: removed) }
    }

    /// Join retained project operations, including a pane configuration started
    /// by another layout caller. A tree's presence alone does not mean it is ready.
    func waitForPaneSetup(paneID: UUID, selection expected: ProjectSelectionContext) async -> Bool {
        let epoch = authorityEpoch
        await waitForOperations()
        guard isCurrent(epoch), selection == expected, wantedPanes.contains(paneID),
              let tree = trees[paneID], !tree.isResetting else { return false }
        return tree.context == ProjectTreeStore.Context(profileID: expected.profileID,
            grantID: expected.grantID, grantRevision: expected.grantRevision, rootIdentity: expected.rootIdentity)
    }

    func setShowHidden(_ visible: Bool) async {
        guard !isClosed else { return }
        showHidden = visible
        if recoveryID != nil { recoveryReaderBound = false }
        let epoch = UUID(); hiddenPreferenceEpoch = epoch
        retireQuickOpenDiscoveries()
        guard let operation = beginOperation() else { return }
        defer { endOperation(operation.id) }
        await drainQuickOpenDiscoveries()
        for tree in Array(trees.values) {
            guard isCurrent(operation.epoch), hiddenPreferenceEpoch == epoch else { return }
            await tree.setShowHidden(visible)
        }
    }

    func forget(_ record: ProjectGrantRecord, expectedProfileRecoveryGeneration: UUID? = nil) async {
        guard expectedProfileRecoveryGeneration == nil || expectedProfileRecoveryGeneration == profileRecoveryGeneration,
              canChooseFolder, let operation = beginOperation() else { return }
        defer { endOperation(operation.id) }
        // Promotion preserves the original browse grant and creates an
        // agent-readable sibling with a new ID. The access service revokes that
        // exact family together, so presentation must also detach a selected
        // sibling when either row initiated Forget Access.
        let rememberedFamilyIDs = Set(remembered.lazy.filter {
            self.sameSavedProjectAuthority($0, record)
        }.map(\.id))
        let selectedFamilyWillBeRevoked = selection.map {
            $0.persistence == .remembered && rememberedFamilyIDs.contains($0.grantID)
        } ?? false
        filePreview?.closePreview()
        editors.detachSources()
        phase = .forgetting
        defer { if isCurrent(operation.epoch) { phase = .idle } }
        do {
            try await access.forget(record)
            guard isCurrent(operation.epoch) else { return }
            if selection?.grantID == record.id || selectedFamilyWillBeRevoked {
                selection = nil
                for tree in Array(trees.values) {
                    guard isCurrent(operation.epoch) else { return }
                    await tree.setContext(nil, leaseProvider: nil)
                }
            }
            await loadRecents()
        } catch {
            if !(error is CancellationError), error as? ProjectError != .cancelled { cleanupFailed = true }
            if isCurrent(operation.epoch) {
                noteProfileConflict(error)
                errorMessage = "Saved access could not be forgotten. Project files have not been deleted."
            }
        }
    }

    /// Closes the open Project in this window. Its folder and saved access stay.
    func closeSelection() async {
        guard selection != nil, canChooseFolder, let operation = beginOperation() else { return }
        defer { endOperation(operation.id) }
        filePreview?.closePreview()
        editors.detachSources()
        phase = .forgetting
        defer { if isCurrent(operation.epoch) { phase = .idle } }
        try? await access.closeWindow(windowID)
        guard isCurrent(operation.epoch) else { return }
        selection = nil
        for tree in Array(trees.values) {
            guard isCurrent(operation.epoch) else { return }
            await tree.setContext(nil, leaseProvider: nil)
        }
    }

    func hasSavedAccess(to project: NativeChatProjectReference) async -> Bool {
        ((try? await access.rememberedGrants(for: project)) ?? []).isEmpty == false
    }

    /// Forgets every saved approval for one Project's folder.
    func forgetAccess(to project: NativeChatProjectReference) async {
        let failure = "“\(project.displayName)” was removed, but its saved folder access could not be forgotten. Its files have not been changed."
        guard canChooseFolder, let operation = beginOperation() else { errorMessage = failure; return }
        defer { endOperation(operation.id) }
        phase = .forgetting
        defer { if isCurrent(operation.epoch) { phase = .idle } }
        do {
            // One call forgets a whole family of approvals, so ask again after each.
            while let record = try await access.rememberedGrants(for: project).first { try await access.forget(record) }
        } catch {
            if isCurrent(operation.epoch) {
                noteProfileConflict(error)
                errorMessage = failure
            }
        }
        await loadRecents()
    }

    private func sameSavedProjectAuthority(_ lhs: ProjectGrantRecord,
                                           _ rhs: ProjectGrantRecord) -> Bool {
        lhs.ownerID == rhs.ownerID && lhs.mode == rhs.mode &&
        lhs.bookmark == rhs.bookmark && lhs.displayName == rhs.displayName
    }

    @discardableResult
    func close() async -> ProjectProfileDrainOutcome {
        if let closeTask { return await observingLanguageCleanup(await closeTask.value) }
        agentReadPromotionTask?.cancel()
        languageServices?.close()
        sourceSaves?.suspendAndCancel(retiring: true)
        isClosed = true; phase = .closed
        filePreview?.retire()
        authorityEpoch = UUID(); recentsEpoch = UUID(); hiddenPreferenceEpoch = UUID()
        recoveryConfirmationID = nil
        isChoosingFolder = false; isShowingConsent = false
        requestID = nil; consentURL = nil; restoringReference = nil; requiredPickerProject = nil; completedRestorationID = nil
        directOpenProjectRequestID = nil
        openingTask?.cancel()
        windowClosing(windowID)
        let task = Task { @MainActor in
            var warning = await sourceSaves?.drain() == false
            await filePreview?.drain()
            await drainQuickOpenDiscoveries()
            if let recoveryID {
                let recovered = await drainProfileRecovery(recoveryID: recoveryID)
                warning = warning || recovered.nonLanguageCleanupWarning
            } else {
                do { try await access.closeWindow(windowID) }
                catch { reportCleanupFailure() }
            }
            // Cancellation is not completion: an opening transaction may still
            // be validating/acknowledging or rolling back its exact saved record.
            await openingTask?.value
            await waitForOperations()
            if let quitDrainTask { _ = await quitDrainTask.value }
            for tree in Array(trees.values) + recoveryTrees { await tree.close() }
            // Recovery may have started while normal close awaited an actor.
            if let recoveryID {
                let outcome = await drainProfileRecovery(recoveryID: recoveryID)
                warning = warning || outcome.nonLanguageCleanupWarning
            }
            trees.removeAll(); wantedPanes.removeAll(); selection = nil
            windowClosed(windowID)
            return ProjectProfileDrainOutcome(cleanupWarning: warning || cleanupFailed)
        }
        closeTask = task
        return await observingLanguageCleanup(await task.value)
    }

    private func observingLanguageCleanup(_ base: ProjectProfileDrainOutcome) async -> ProjectProfileDrainOutcome {
        let settled = await languageServices?.drain() ?? true
        return ProjectProfileDrainOutcome(cleanupWarning: base.nonLanguageCleanupWarning,
                                          languageServiceCleanupPending: !settled)
    }

    func waitForOpening() async { await openingTask?.value }

    private func open(url: URL, request: UUID, persistence: ProjectGrantPersistence) async {
        guard let operation = beginOperation() else { return }
        defer { endOperation(operation.id) }
        let priorSelection = selection
        do {
            await filePreview?.drain()
            try check(request)
            let candidate = try await access.prepareSelection(pickerURL: url, windowID: windowID,
                requestID: request, persistence: persistence)
            try check(request)
            let published = try await access.publishSelection(candidate)
            try check(request)
            // Publish the exact new selection on MainActor before acknowledging
            // it. Views must show a loading state until each tree context matches.
            selection = published; phase = .acknowledging
            do { try await access.acknowledgeSelection(published) }
            catch { if isCurrent(operation.epoch), requestID == request { selection = priorSelection }; throw error }
            await recoverReviewedFiles(published)
            guard isCurrent(operation.epoch), requestID == request else { return }
            for tree in Array(trees.values) {
                guard isCurrent(operation.epoch), requestID == request else { return }
                await configure(tree, for: published, epoch: operation.epoch)
            }
            guard isCurrent(operation.epoch), requestID == request else { return }
            openedProjectURL = (url, published)
            let ownerChoseProject = directOpenProjectRequestID == request
            finishRequest()
            projectOpened(url, published)
            if ownerChoseProject { ownerProjectOpened(published) }
            agentReadAccessRequested(url, published) { [weak self] in
                guard let self else { return false }
                return self.isCurrent(operation.epoch) && self.phase == .idle && self.selection == published
            }
            await loadRecents()
        } catch {
            // C cancels exact request/window ownership only. It never removes a
            // newer record or another window's selection.
            var cleanupFailed = false
            do { try await access.cancelSelection(requestID: request, windowID: windowID) }
            catch { cleanupFailed = true; reportCleanupFailure() }
            if isCurrent(operation.epoch), requestID == request {
                noteProfileConflict(error)
                if phase != .closing, !cleanupFailed { errorMessage = Self.message(error) }
                finishRequest()
                if !cleanupFailed, phase == .idle, selection == priorSelection {
                    projectSelectionRolledBack(priorSelection)
                }
            }
        }
    }

    private func restore(reference: NativeChatProjectReference, grantID: ProjectGrantID?, request: UUID) async {
        guard let operation = beginOperation() else { return }
        defer { endOperation(operation.id) }
        let priorSelection = selection
        do {
            await filePreview?.drain()
            try check(request)
            let candidate = try await access.prepareRememberedSelection(project: reference, grantID: grantID,
                windowID: windowID, requestID: request)
            try check(request)
            let published = try await access.publishSelection(candidate)
            try check(request)
            let url = try await access.projectURL(for: published)
            try check(request)
            selection = published; phase = .acknowledging
            do { try await access.acknowledgeSelection(published) }
            catch { if isCurrent(operation.epoch), requestID == request { selection = priorSelection }; throw error }
            await recoverReviewedFiles(published)
            guard isCurrent(operation.epoch), requestID == request else { return }
            for tree in Array(trees.values) {
                guard isCurrent(operation.epoch), requestID == request else { return }
                await configure(tree, for: published, epoch: operation.epoch)
            }
            guard isCurrent(operation.epoch), requestID == request else { return }
            completedRestorationID = request
            openedProjectURL = (url, published)
            finishRequest()
            projectOpened(url, published)
            if published.allowsWorkingAgentAccess {
                agentReadAccessRequested(url, published) { [weak self] in
                    guard let self else { return false }
                    return self.isCurrent(operation.epoch) && self.phase == .idle && self.selection == published
                }
            }
            await loadRecents()
        } catch {
            var cleanupFailed = false
            do { try await access.cancelSelection(requestID: request, windowID: windowID) }
            catch { cleanupFailed = true; reportCleanupFailure() }
            if isCurrent(operation.epoch), requestID == request {
                if selection != priorSelection { selection = priorSelection }
                noteProfileConflict(error)
                if phase != .closing, !cleanupFailed {
                    errorMessage = Self.restorationMessage(
                        error,
                        project: reference,
                        isSceneRestore: grantID != nil,
                        hasRetainedProject: selection != nil
                    )
                }
                finishRequest()
                if !cleanupFailed, phase == .idle, selection == priorSelection {
                    projectSelectionRolledBack(priorSelection)
                }
            }
        }
    }

    private func check(_ request: UUID) throws {
        try Task.checkCancellation()
        guard !isClosed, recoveryID == nil, requestID == request, phase == .opening else { throw ProjectError.cancelled }
    }

    private func configure(_ tree: ProjectTreeStore, for selection: ProjectSelectionContext?, epoch: UUID) async {
        guard isCurrent(epoch), wantedPanes.contains(tree.paneID), trees[tree.paneID] === tree else { return }
        let context = selection.map { ProjectTreeStore.Context(profileID: $0.profileID, grantID: $0.grantID,
            grantRevision: $0.grantRevision, rootIdentity: $0.rootIdentity) }
        let access = access
        let provider: ProjectTreeStore.LeaseProvider?
        if let selected = selection {
            provider = { @Sendable in try await access.childLease(grantID: selected.grantID, windowID: selected.windowID) }
        } else { provider = nil }
        await tree.setContext(context, leaseProvider: provider)
        if isCurrent(epoch), trees[tree.paneID] === tree { await tree.setShowHidden(showHidden) }
    }

    private func finishRequest() {
        let cancelledSelection = phase == .picking || phase == .awaitingConsent ? selection : nil
        requestID = nil; consentURL = nil
        restoringReference = nil
        requiredPickerProject = nil
        directOpenProjectRequestID = nil
        isChoosingFolder = false; isShowingConsent = false
        rememberAccess = false
        if !isClosed, recoveryID == nil {
            phase = .idle
            if let cancelledSelection { projectSelectionRolledBack(cancelledSelection) }
        }
    }

    private func reportCleanupFailure() {
        cleanupFailed = true
        let message = "A saved folder may still be remembered. Review saved projects and use Forget Access; no project files were deleted."
        errorMessage = message; cleanupIssue(message)
    }

    private func noteProfileConflict(_ error: Error) {
        guard error as? ProjectError == .profileConflict else { return }
        profileStatus = .conflict
        invalidateLanguageServiceReadScope()
        profileConflict(windowID)
    }

    private func beginOperation() -> (id: UUID, epoch: UUID)? {
        guard !isClosed, recoveryID == nil, quitHoldID == nil else { return nil }
        let id = UUID(); operations.insert(id); return (id, authorityEpoch)
    }
    private func endOperation(_ id: UUID) {
        operations.remove(id)
        if operations.isEmpty {
            let waiters = operationWaiters; operationWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
    }
    private func waitForOperations() async {
        if !operations.isEmpty { await withCheckedContinuation { operationWaiters.append($0) } }
    }
    private func isCurrent(_ epoch: UUID) -> Bool { !isClosed && recoveryID == nil && quitHoldID == nil && authorityEpoch == epoch }

    var isClosedForProfileRecovery: Bool { isClosed }
    func holdProfileRecoveryConfirmation(_ id: UUID) -> Bool {
        guard canChooseFolder else { return false }
        recoveryConfirmationID = id
        invalidateRepositoryIndexActionScopes(paneIDs: nil)
        return true
    }
    func ownsProfileRecoveryConfirmation(_ id: UUID) -> Bool { !isClosed && recoveryConfirmationID == id }
    func releaseProfileRecoveryConfirmation(_ id: UUID) {
        if recoveryConfirmationID == id { recoveryConfirmationID = nil }
    }

    /// A nonterminal window suspension; WorkspaceStore and desired pane IDs are
    /// deliberately outside the retired tree state. No asynchronous work starts.
    func beginProfileRecovery(recoveryID: UUID) {
        guard self.recoveryID != recoveryID else { return }
        sourceSaves?.suspendAndCancel()
        self.recoveryID = recoveryID; recoveryReaderBound = false; recoveryDrainTask = nil
        filePreview?.closePreview()
        editors.detachSources()
        profileRecoveryGeneration = UUID()
        authorityEpoch = UUID(); recentsEpoch = UUID(); hiddenPreferenceEpoch = UUID()
        recoveryConfirmationID = nil
        requestID = nil; consentURL = nil; rememberAccess = false
        restoringReference = nil; requiredPickerProject = nil; completedRestorationID = nil
        directOpenProjectRequestID = nil
        isChoosingFolder = false; isShowingConsent = false
        openingTask?.cancel()
        recoveryTrees = Array(trees.values); trees.removeAll(); selection = nil; remembered = []
        if !isClosed { phase = .recoveringProfile }
    }

    func drainProfileRecovery(recoveryID: UUID) async -> ProjectProfileDrainOutcome {
        guard self.recoveryID == recoveryID else { return ProjectProfileDrainOutcome(cleanupWarning: true) }
        if let recoveryDrainTask { return await observingLanguageCleanup(await recoveryDrainTask.value) }
        let task = Task { @MainActor in
            let savesDrained = await sourceSaves?.drain() ?? true
            await filePreview?.drain()
            await drainQuickOpenDiscoveries()
            do { try await access.closeWindow(windowID) }
            catch { reportCleanupFailure() }
            await openingTask?.value
            await waitForOperations()
            for tree in recoveryTrees { await tree.close() }
            recoveryTrees.removeAll()
            return ProjectProfileDrainOutcome(cleanupWarning: cleanupFailed || !savesDrained)
        }
        recoveryDrainTask = task
        return await observingLanguageCleanup(await task.value)
    }

    func bindProfileRecovery(recoveryID: UUID, reader: any ProjectDirectoryReading,
                             snapshot: ProjectProfileSnapshot) async {
        guard self.recoveryID == recoveryID, !isClosed else { return }
        self.reader = reader
        // A retry may replace an already empty reader generation. These trees
        // have no context/lease provider, but still close their prior generation.
        for tree in Array(trees.values) { await tree.close() }
        guard self.recoveryID == recoveryID, !isClosed else { return }
        trees.removeAll()
        while true {
            guard self.recoveryID == recoveryID, !isClosed else { return }
            for id in Array(trees.keys) where !wantedPanes.contains(id) {
                let old = trees.removeValue(forKey: id)
                await old?.close()
            }
            for id in wantedPanes {
                guard self.recoveryID == recoveryID, !isClosed else { return }
                if trees[id] == nil {
                    trees[id] = ProjectTreeStore(windowID: windowID, paneID: id, reader: reader, budget: budget)
                }
                await trees[id]?.setShowHidden(showHidden)
            }
            if Set(trees.keys) == wantedPanes, trees.values.allSatisfy({ $0.showHidden == showHidden }) { break }
        }
        guard self.recoveryID == recoveryID, !isClosed else { return }
        remembered = snapshot.remembered; profileStatus = .current
        recoveryReaderBound = true
    }

    func isBoundForProfileRecovery(_ id: UUID) -> Bool { isClosed || (recoveryID == id && recoveryReaderBound) }
    func finishProfileRecovery(_ id: UUID) {
        guard recoveryID == id, recoveryReaderBound, !isClosed else { return }
        recoveryID = nil; recoveryDrainTask = nil; recoveryReaderBound = false
        cleanupFailed = false; errorMessage = nil; phase = .idle
        sourceSaves?.resumeAdmission()
    }
    func failProfileRecovery(_ id: UUID) {
        if recoveryID == id, !isClosed { phase = .profileRecoveryFailed }
    }
    func retryProfileRecovery(_ id: UUID) {
        if recoveryID == id, !isClosed { phase = .recoveringProfile; recoveryReaderBound = false }
    }

    private static func message(_ error: Error) -> String {
        if error is CancellationError || error as? ProjectError == .cancelled { return "Opening the Project was cancelled." }
        if let error = error as? ProjectError { return error.localizedDescription }
        if error as? ProjectAccessError == .cleanupFailed {
            return "A saved folder may still be remembered. Review saved projects and use Forget Access."
        }
        return "The Project could not be opened. Your previous Project is still selected. No project files were changed."
    }

    private static func restorationMessage(
        _ error: Error,
        project: NativeChatProjectReference,
        isSceneRestore: Bool,
        hasRetainedProject: Bool
    ) -> String {
        if error is CancellationError || error as? ProjectError == .cancelled {
            return "Restoring \(project.displayName) was cancelled."
        }
        if error as? ProjectAccessError == .grantUnavailable {
            let retained = hasRetainedProject ? " Your previous project is still selected." : ""
            if isSceneRestore { return "Reconnect \(project.displayName) to open this project.\(retained)" }
            return "Reconnect \(project.displayName) to open this chat's project.\(retained)"
        }
        if error as? ProjectAccessError == .cleanupFailed {
            return "A saved folder may still be remembered. Review saved projects and use Forget Access."
        }
        let retained = hasRetainedProject ? "; your previous project is still selected." : "."
        return "\(project.displayName) could not be restored. Reconnect its folder to continue\(retained)"
    }
}
