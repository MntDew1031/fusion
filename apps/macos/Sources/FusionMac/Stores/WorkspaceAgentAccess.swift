import AppKit
import CryptoKit
import Darwin
import Foundation
import FusionCore
import Observation

/// Local, request-scoped cancellation intent. Fence revocation alone is not
/// evidence of user cancellation: protocol failures revoke publication too.
final class NativeWorkspaceRunCancellationIntent: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}

/// Optional Local Worker persistence hook. It is injected only for a managed
/// worker run; ordinary chat keeps this nil and retains its existing behavior.
/// The supervisor commits a native outcome before its final continuation fence,
/// then resolves delivered/revoked/uncertain after the write decision.
struct NativeWorkspaceToolPublicationBridge: Sendable {
    let commit: @Sendable (_ call: NativeWorkspaceToolCall, _ result: NativeWorkspaceToolResult,
                           _ commandExecuted: Bool) async throws -> NativeLocalWorkerTaskStore.ReceiptReference
    let resolve: @Sendable (_ reference: NativeLocalWorkerTaskStore.ReceiptReference,
                            _ delivery: NativeLocalWorkerTaskStore.Delivery) async throws -> Void
}

/// Ordinary-chat history belongs to the reserved execution, independent of the
/// Local Worker receipt store. A durable request must precede native dispatch.
enum NativeChatToolPublicationStage: Sendable { case writeStarted, handedOff }

struct NativeChatToolHistoryBridge: Sendable {
    let begin: @Sendable (NativeWorkspaceToolCall) async throws -> Void
    let commit: @Sendable (NativeWorkspaceToolCall, NativeWorkspaceToolResult, Bool) async throws -> Void
    let resolve: @Sendable (String, NativeChatToolDelivery) async throws -> Void
    var review: NativeChatToolReviewBridge? = nil
    var notePublication: @Sendable (String, NativeChatToolPublicationStage) throws -> Void = { _, _ in }
}

struct NativeWorkspaceRunBinding: Sendable {
    let configuration: NativeWorkspaceConfiguration
    let handler: NativeWorkspaceToolHandler
    let publicationFence: NativeWorkspacePublicationFence
    let cancellationIntent: NativeWorkspaceRunCancellationIntent
    let publicationBridge: NativeWorkspaceToolPublicationBridge?
    let chatHistoryBridge: NativeChatToolHistoryBridge?

    init(configuration: NativeWorkspaceConfiguration, projectLiveness: ProjectFileWriteLivenessLeaf? = nil,
         handler: @escaping NativeWorkspaceToolHandler) throws {
        self.configuration = configuration
        let fence = try NativeWorkspacePublicationFence(grantID: configuration.grantId, projectLiveness: projectLiveness)
        publicationFence = fence
        cancellationIntent = .init()
        publicationBridge = nil
        chatHistoryBridge = nil
        self.handler = { call, context in
            let result = await handler(call, context.withPublicationFence(fence))
            return .init(success: result.success, output: result.output, publicationFence: fence,
                selectedMutation: result.selectedMutation, nativeRemovalPath: result.nativeRemovalPath)
        }
    }

    /// Observe native settlement without replacing its result, handler, grant or
    /// publication fence. The observer is synchronous and cannot grant approval.
    func observingResults(_ observe: @escaping @Sendable (NativeWorkspaceToolCall, NativeWorkspaceToolResult) -> Void) -> Self {
        let original = handler
        return .init(configuration: configuration, publicationFence: publicationFence,
                     cancellationIntent: cancellationIntent, publicationBridge: publicationBridge,
                     chatHistoryBridge: chatHistoryBridge,
                     handler: { call, context in
            let result = await original(call, context)
            observe(call, result)
            return result
        })
    }

    func withPublicationBridge(_ bridge: NativeWorkspaceToolPublicationBridge) -> Self {
        .init(configuration: configuration, publicationFence: publicationFence,
              cancellationIntent: cancellationIntent, publicationBridge: bridge,
              chatHistoryBridge: chatHistoryBridge, handler: handler)
    }

    func withChatHistoryBridge(_ bridge: NativeChatToolHistoryBridge) -> Self {
        .init(configuration: configuration, publicationFence: publicationFence,
              cancellationIntent: cancellationIntent, publicationBridge: publicationBridge,
              chatHistoryBridge: bridge, handler: handler)
    }

    /// Adds a task-owned admission check before the native workspace handler
    /// runs.  This is deliberately part of the binding rather than a
    /// post-result observer: a Local Worker must reject a path or command that
    /// falls outside its immutable task scope *before* it can reach a native
    /// syscall.  The rejected result retains this binding's fence so a managed
    /// worker can durably record the fact that no native operation ran.
    func restrictingCalls(
        _ validate: @escaping @Sendable (NativeWorkspaceToolCall) throws -> Void
    ) -> Self {
        let original = handler
        let fence = publicationFence
        return .init(configuration: configuration, publicationFence: publicationFence,
                     cancellationIntent: cancellationIntent, publicationBridge: publicationBridge,
                     chatHistoryBridge: chatHistoryBridge,
                     handler: { call, context in
            do {
                try validate(call)
                return await original(call, context)
            } catch {
                return .init(success: false,
                             output: NativeLocalWorkerExecution.scopeDeniedOutput,
                             publicationFence: fence)
            }
        })
    }

    private init(configuration: NativeWorkspaceConfiguration, publicationFence: NativeWorkspacePublicationFence,
                 cancellationIntent: NativeWorkspaceRunCancellationIntent,
                 publicationBridge: NativeWorkspaceToolPublicationBridge?,
                 chatHistoryBridge: NativeChatToolHistoryBridge?,
                 handler: @escaping NativeWorkspaceToolHandler) {
        self.configuration = configuration
        self.publicationFence = publicationFence
        self.cancellationIntent = cancellationIntent
        self.publicationBridge = publicationBridge
        self.chatHistoryBridge = chatHistoryBridge
        self.handler = handler
    }
}

private final class WeakWorkspacePublicationFence {
    weak var value: NativeWorkspacePublicationFence?
    init(_ value: NativeWorkspacePublicationFence) { self.value = value }
}

/// Native access owns both domains: exact process cleanup and the actual editor
/// lease. Pending/lost ownership survives every external owner being dropped.
/// Only this file can mint a handle; neither receipt JSON nor an adapter can
/// release its lease or mark it confirmed.
final class NativeAgentCommandAccessSettlement: @unchecked Sendable {
    let call: NativeWorkspaceToolCall
    let publicationFence: NativeWorkspacePublicationFence
    private let process: NativeAgentCommandProcessSettlement
    private let lock = NSLock()
    private var observedState: NativeAgentCommandSettlementState = .pending
    private var waiters: [CheckedContinuation<Bool, Never>] = []
    @MainActor private var lease: NativeAgentEditorMutationLease?
    @MainActor private var retainedSelf: NativeAgentCommandAccessSettlement?
    @MainActor private var onSettlement: (@MainActor (NativeAgentCommandSettlementState) -> Void)?

    @MainActor init(call: NativeWorkspaceToolCall, publicationFence: NativeWorkspacePublicationFence,
                    process: NativeAgentCommandProcessSettlement, lease: NativeAgentEditorMutationLease,
                    onSettlement: @escaping @MainActor (NativeAgentCommandSettlementState) -> Void) {
        self.call = call; self.publicationFence = publicationFence; self.process = process
        self.lease = lease; self.onSettlement = onSettlement
        retainedSelf = self
        observeInitialProcessState()
    }

    /// A Local Worker checkout has no editor lease to release, but it still
    /// needs the same opaque native-process settlement retained by the runtime
    /// before a command result can be continued to the model.
    @MainActor init(call: NativeWorkspaceToolCall, publicationFence: NativeWorkspacePublicationFence,
                    process: NativeAgentCommandProcessSettlement) {
        self.call = call; self.publicationFence = publicationFence; self.process = process
        retainedSelf = self
        observeInitialProcessState()
    }

    @MainActor private func observeInitialProcessState() {
        switch process.state {
        case .confirmed: finish(confirmed: true)
        case .lost: finish(confirmed: false)
        case .pending:
            Task { @MainActor [self] in
                finish(confirmed: await process.waitForSettlement())
            }
        }
    }

    var state: NativeAgentCommandSettlementState { lock.withLock { observedState } }
    func cancel() { process.cancel() }

    /// Exact observation, not a public drain timeout. Callers needing a bounded
    /// drain inspect state and retain an independently owned observer instead.
    func waitForSettlement() async -> Bool {
        await withCheckedContinuation { continuation in
            let value: Bool? = lock.withLock {
                if observedState != .pending { return observedState == .confirmed }
                waiters.append(continuation); return nil
            }
            if let value { continuation.resume(returning: value) }
        }
    }

    @MainActor private func finish(confirmed: Bool) {
        if confirmed { lease?.release(); lease = nil }
        let terminal: NativeAgentCommandSettlementState = confirmed ? .confirmed : .lost
        onSettlement?(terminal)
        onSettlement = nil
        // Publication occurs only after MainActor editor/status settlement.
        let pending = lock.withLock {
            observedState = terminal
            let result = waiters; waiters = []; return result
        }
        if confirmed { retainedSelf = nil }
        pending.forEach { $0.resume(returning: confirmed) }
    }
}

/// Latest command presentation only. A missing receipt is not proof that a
/// command succeeded, failed, or physically settled.
enum NativeAgentCommandOutputStatus: Equatable {
    case running, completed, failed, cancelled, resultUnverified
}

/// A new human-granted, session-only read capability. Existing metadata consent
/// never becomes agent content access implicitly.
@MainActor
@Observable
final class NativeAgentWorkspaceAccessStore {
    let approvalSettings: NativeAgentApprovalSettings
    private(set) var requiresApprovalForSession = false
    private(set) var chatApprovalMode: NativeAgentApprovalMode?
    @ObservationIgnored private var chatApprovalRevision = UUID()
    var approvalMode: NativeAgentApprovalMode {
        if requiresApprovalForSession { return .askForApproval }
        if let phone = linkedPhoneReview { return phone.mode }
        if let chatApprovalMode { return chatApprovalMode }
        // A saved default is a preference, never per-chat Full access consent.
        return approvalSettings.mode == .fullAccess ? .approveForMe : approvalSettings.mode
    }
    private(set) var displayName: String?
    private(set) var isChoosing = false
    private(set) var errorMessage: String?
    private var editingGranted = false
    private var commandsGranted = false
    private var restoredProject: RememberedAgentProject?
    @ObservationIgnored private var restoredAuthorization: (@MainActor (RememberedAgentProject) -> Bool)?
    private var isRestoringProjectAccess = false
    private var hasCurrentProjectAuthorization: Bool {
        guard selection?.agentAccessIsCurrent == true else { return false }
        guard let restoredProject else { return true }
        return restoredProject.isCurrent && restoredAuthorization?(restoredProject) == true
    }
    var allowsEditing: Bool { editingGranted && hasCurrentProjectAuthorization }
    var allowsCommands: Bool { commandsGranted && hasCurrentProjectAuthorization }
    private var allowsDirectFullAccess: Bool {
        approvalMode == .fullAccess && hasCurrentProjectAuthorization && linkedPhoneReview?.isCurrent() != false
    }
    struct LinkedPhoneReview {
        let id: String
        let mode: NativeAgentApprovalMode
        var allowsReviewedDelete = false
        let isCurrent: @MainActor () -> Bool
        let decideLocally: @MainActor (UUID, Bool) -> Bool
        let event: @MainActor (NativePhoneRunEvent) -> Void
    }
    @ObservationIgnored var linkedPhoneReview: LinkedPhoneReview?
    private var pendingReadSelection: ProjectSelectionContext?
    @ObservationIgnored private var pendingReadID: UUID?
    private(set) var pendingCommandReview: NativeAgentCommandReview? {
        willSet { if newValue != nil { inputBlockWillBegin() } }
        didSet {
            guard let review = pendingCommandReview, let phone = linkedPhoneReview else { return }
            let action: String
            if review.gitCommitMessage != nil {
                action = "Open Git Changes on the Mac to review staged changes."
            } else if review.initializesGitRepository {
                action = "Initialize a Git repository in this project."
            } else if let request = review.networkRequest {
                action = "Allow one \(request.method) request to \(request.destination). \(request.riskReason)"
            } else if let network = review.shellNetwork {
                action = "Allow outbound network access for this command. \(network.reason)"
            } else if phone.mode == .fullAccess {
                action = "Run with Full access, including network access."
            } else {
                action = "Run in this project."
            }
            let tabs = review.tabBlockers.isEmpty ? "" : " Fusion will preserve drafts and close \(review.tabBlockers.count) affected tabs."
            phone.event(.approval(review.id, "\(action)\(tabs) \(review.command)"))
        }
    }
    private(set) var pendingExternalActionReview: NativeAgentDockerActionReview? {
        willSet { if newValue != nil { inputBlockWillBegin() } }
        didSet {
            guard let review = pendingExternalActionReview else { return }
            linkedPhoneReview?.event(.approval(review.id,
                "Run in Docker Desktop. Stopping the client can leave containers running. \(review.approvalReason) \(review.command)"))
        }
    }
    private(set) var lastCommandOutput: String?
    private(set) var lastCommand: String?
    private(set) var lastVerifiedChangeSummary: String?
    private(set) var lastCommandStatus: NativeAgentCommandOutputStatus?
    private(set) var lastCommandOutputID: UUID?
    private(set) var commandOutputOwner: NativeChatCommandOutputOwner?
    private var commandOutputSelection: ProjectSelectionContext?
    @ObservationIgnored private weak var commandOutputPublication: NativeWorkspacePublicationFence?
    @ObservationIgnored var acquireCommandLease: (@MainActor (ProjectSelectionContext) throws -> NativeAgentEditorMutationLease)?
    @ObservationIgnored var commandEditorControls: NativeAgentCommandEditorControls?
    @ObservationIgnored var openGitCommitReview: (@MainActor (UUID, ProjectSelectionContext, String) -> Bool)?
    @ObservationIgnored private var commandHost: NativeAgentCommandHost?
    @ObservationIgnored private var dockerHost: NativeAgentDockerActionHost?
    @ObservationIgnored private var reviewOperationID: UUID?
    @ObservationIgnored private var activeCommandID: UUID?
    @ObservationIgnored private var commandSettlementID: UUID?

    /// Notification only: no approval, continuation or grant state is changed.
    @ObservationIgnored var inputBlockWillBegin: @MainActor () -> Void = {}
    private(set) var pendingReview: NativeAgentMutationReview? {
        willSet { if newValue != nil { inputBlockWillBegin() } }
        didSet {
            guard let review = pendingReview, let linkedPhoneReview else { return }
            if let delete = review.deleteReview {
                let target = String(reflecting: review.path)
                linkedPhoneReview.event(.approval(review.id,
                    "Move \(target) to the Trash (\(delete.fileCount) files, \(delete.directoryCount) folders)."))
            } else {
                let names = review.affectedPaths.map { URL(fileURLWithPath: $0).lastPathComponent }
                linkedPhoneReview.event(.approval(review.id, "Change project files: \(names.joined(separator: ", "))"))
            }
        }
    }
    private(set) var pendingHunkPlan: NativeAgentMutationHunkPlan?
    private enum HunkChoice { case selected(Set<Int>), approved(Set<Int>), rejected }
    @ObservationIgnored private var hunkChoice: CheckedContinuation<HunkChoice?, Never>?
    @ObservationIgnored private var hunkTimeout: Task<Void, Never>?
    private(set) var isApplying = false {
        willSet { if newValue { inputBlockWillBegin() } }
    }
    private(set) var mutationStatus: String?
    @ObservationIgnored var acquireMutationLease: (@MainActor (ProjectSelectionContext, NativeAgentMutationReview) throws -> NativeAgentEditorMutationLease)?
    @ObservationIgnored var checkpointStore: NativeProjectCheckpointStore?
    /// Where file changes keep their recovery records. Only tests use another folder.
    @ObservationIgnored var recoveryLocation: NativeAgentRecoveryLocation = .applicationSupport
    @ObservationIgnored var mutationDidSettle: @MainActor (ProjectFileIdentity) -> Void = { _ in }
    @ObservationIgnored private var approvalContinuation: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private var durableApprovalContinuation: CheckedContinuation<DurableReviewResult, Never>?
    private(set) var isSavingReviewDecision = false
    @ObservationIgnored private var durableReview: DurableReview?
    var pendingChatReviewNotification: (id: UUID, ownerID: LocalProfileID, threadID: UUID)? {
        guard let live = durableReview, live.isCurrent(), ContinuousClock.now < live.deadline,
              pendingReview?.id == live.saved.id || pendingCommandReview?.id == live.saved.id else { return nil }
        return (live.saved.id, live.saved.binding.profileID, live.saved.binding.threadID)
    }

    private enum DurableReviewResult: Equatable {
        case accepted, declined, unavailable, expired, cancelled

        var refusalReason: String {
            switch self {
            case .accepted: ""
            case .declined: "The action was declined."
            case .unavailable: "The review is unavailable."
            case .expired: "The review expired."
            case .cancelled: "The review was cancelled."
            }
        }
    }

    @MainActor private final class DurableReview {
        let saved: NativeChatToolReview
        let bridge: NativeChatToolReviewBridge
        let deadline: ContinuousClock.Instant
        let isCurrent: @MainActor () -> Bool
        var decisionReserved = false
        var timeout: Task<Void, Never>?

        init(saved: NativeChatToolReview, bridge: NativeChatToolReviewBridge, deadline: ContinuousClock.Instant,
             isCurrent: @escaping @MainActor () -> Bool) {
            self.saved = saved; self.bridge = bridge; self.deadline = deadline; self.isCurrent = isCurrent
        }
    }
    @ObservationIgnored private var reviewPublication: (id: UUID, fence: NativeWorkspacePublicationFence)?
    @ObservationIgnored private var host: NativeAgentWorkspaceHost?
    @ObservationIgnored private var selection: ProjectSelectionContext?
    @ObservationIgnored private var epoch = UUID()
    @ObservationIgnored private var panel: NSOpenPanel?
    @ObservationIgnored private var choosingSelection: ProjectSelectionContext?
    @ObservationIgnored var outsideEditWindow: (@MainActor () -> NSWindow?)?
    @ObservationIgnored var outsideEditChoiceOverride: (@MainActor (URL, @escaping @MainActor (URL?) -> Void) -> Void)?
    @ObservationIgnored private var outsideEditChoice: (id: UUID, continuation: CheckedContinuation<URL?, Never>)?
    /// Synthetic tests supply only a folder-picker response. All identity,
    /// ownership and grant creation checks below remain the production path.
    @ObservationIgnored var folderChoiceOverride: (@MainActor (@escaping @MainActor (URL?) -> Void) -> Void)?
    @ObservationIgnored private var publications: [WeakWorkspacePublicationFence] = []

    init(approvalSettings: NativeAgentApprovalSettings? = nil) {
        let approvalSettings = approvalSettings ?? NativeAgentApprovalSettings()
        self.approvalSettings = approvalSettings
        approvalSettings.observe(owner: self) { [weak self] in self?.approvalModeChanged() }
    }

    private func approvalModeChanged() {
        guard chatApprovalMode == nil else { return }
        // Neither an upgrade nor a downgrade may approve previously captured work.
        resolveReview(approved: false)
        revokePublications()
        epoch = UUID()
        finishPreparingReadAccess()
        cancelFolderChoice()
    }

    func selectChatApprovalMode(_ mode: NativeAgentApprovalMode) {
        guard chatApprovalMode != mode else { return }
        if restoredProject != nil || isRestoringProjectAccess { disconnect() }
        if isChoosing {
            epoch = UUID()
            cancelFolderChoice()
        }
        // A running tool projection cannot cross the Full access boundary.
        if approvalMode == .fullAccess || mode == .fullAccess { revokePublications() }
        chatApprovalMode = mode
        chatApprovalRevision = UUID()
        requiresApprovalForSession = false
        resolveReview(approved: false)
    }

    var nativeQuitRefusalReason: String? {
        if pendingReview != nil || pendingCommandReview != nil || pendingExternalActionReview != nil || outsideEditChoice != nil {
            return "An agent action is awaiting your decision. Cancel or resolve its review, then try Quit again."
        }
        guard isApplying else { return nil }
        if commandSettlementID != nil {
            if lastCommandStatus == .running {
                return "An agent command is still running. Project editing remains paused. Stop its response or wait for the command to finish, then try Quit again."
            }
            return "Command cleanup has not been verified. Project editing remains paused. Keep Fusion open until cleanup is confirmed; report the blocked cleanup if no command is running."
        }
        return "An agent action is still being applied. Project editing remains paused. Wait for it to finish, then try Quit again."
    }

    /// A one-way restriction on this grant, never a persisted policy change.
    func requireApprovalForSession() {
        guard host != nil, !isApplying, !requiresApprovalForSession else { return }
        requiresApprovalForSession = true
        chatApprovalRevision = UUID()
        resolveReview(approved: false)
        revokePublications()
        epoch = UUID()
        finishPreparingReadAccess()
        cancelFolderChoice()
    }

    deinit {
        for publication in publications { publication.value?.revoke() }
        let retainedHost = host
        let retainedCommands = commandHost
        let retainedDocker = dockerHost
        Task { await retainedHost?.revoke(); await retainedCommands?.revoke(); await retainedDocker?.revoke() }
    }

    /// Project ownership is retained through asynchronous restore and picker
    /// work. Invalidating another window must not revoke this chat's hosts.
    func belongs(to windowID: UUID) -> Bool {
        selection?.windowID == windowID || pendingReadSelection?.windowID == windowID ||
            choosingSelection?.windowID == windowID
    }

    func isEnabled(for current: ProjectSelectionContext?) -> Bool {
        host != nil && selection == current && hasCurrentProjectAuthorization
    }

    /// Read-only preflight for a settled grant. Reopens only the captured root
    /// pathname without following links and compares its native identity. This
    /// neither starts a security scope nor restores any missing authorization.
    func hasCurrentRootIdentity(for current: ProjectSelectionContext?) -> Bool {
        guard let host, isEnabled(for: current), let current else { return false }
        do {
            let root = try AgentWorkspaceRoot.openAbsoluteDirectory(host.rootURL.path)
            var metadata = stat()
            guard Darwin.fstat(root.value, &metadata) == 0 else { return false }
            let identity = try ProjectDescriptorIdentity(metadata: metadata).fileIdentity
            return identity == host.rootIdentity && identity == current.rootIdentity
        } catch { return false }
    }

    /// Captures only equality for a queued send. This cannot create a host,
    /// restore a grant, approve work, or transfer authority to another chat.
    func captureSendAuthority() -> @MainActor () -> Bool {
        let capturedEpoch = epoch, revision = chatApprovalRevision
        let capturedHost = host, commands = commandHost, docker = dockerHost
        let selected = selection, mode = approvalMode
        return { [weak self] in
            guard let self else { return false }
            return self.epoch == capturedEpoch && self.chatApprovalRevision == revision &&
                self.host === capturedHost && self.commandHost === commands && self.dockerHost === docker &&
                self.selection == selected && self.approvalMode == mode &&
                (capturedHost == nil || self.hasCurrentProjectAuthorization)
        }
    }

    struct BranchAccess {
        fileprivate let url: URL
        fileprivate let selection: ProjectSelectionContext
        let mode: NativeAgentApprovalMode
        fileprivate let editing: Bool
        fileprivate let commands: Bool
        fileprivate let docker: Bool
        fileprivate let requiresSessionApproval: Bool
        let isCurrent: @MainActor () -> Bool

        var projectKey: String? { NativeChatProjectReference.forFolder(url, displayName: selection.displayName)?.key }
    }

    /// Capture scope, not a transferable host or Full access consent.
    func branchAccess(for selected: ProjectSelectionContext, mode: NativeAgentApprovalMode) -> BranchAccess? {
        guard let host, isEnabled(for: selected), !isApplying, !isChoosing,
              !isPreparingProjectAccess else { return nil }
        let capturedEpoch = epoch, revision = chatApprovalRevision
        return BranchAccess(url: host.rootURL, selection: selected,
            mode: requiresApprovalForSession ? .askForApproval : mode,
            editing: allowsEditing, commands: allowsCommands, docker: dockerHost != nil,
            requiresSessionApproval: requiresApprovalForSession,
            isCurrent: { [weak self] in
                guard let self else { return false }
                return self.epoch == capturedEpoch && self.chatApprovalRevision == revision &&
                    self.host === host && self.isEnabled(for: selected)
            })
    }

    /// All admission checks and new host publication occur before the first
    /// suspension. The branch owns fresh hosts; cancellation cannot reuse its parent.
    func inheritBranchAccess(_ source: BranchAccess, isCurrent: @MainActor () -> Bool) async {
        guard !Task.isCancelled, source.isCurrent(), isCurrent(), host == nil,
              !isApplying, !isChoosing, !isPreparingProjectAccess else { return }
        do {
            let candidate = try NativeAgentWorkspaceHost(rootURL: source.url, allowsEditing: source.editing,
                recoveryLocation: recoveryLocation)
            guard candidate.rootIdentity == source.selection.rootIdentity else {
                await candidate.revoke()
                return
            }
            do {
                let commands = source.commands ? try NativeAgentCommandHost(rootURL: source.url,
                    grantID: candidate.grantID, expectedRootIdentity: source.selection.rootIdentity) : nil
                let docker = source.docker ? try NativeAgentDockerActionHost(rootURL: source.url,
                    grantID: candidate.grantID) : nil
                guard !Task.isCancelled, source.isCurrent(), isCurrent() else {
                    await candidate.revoke(); await commands?.revoke(); await docker?.revoke()
                    return
                }
                selectChatApprovalMode(source.mode == .fullAccess ? .approveForMe : source.mode)
                await replaceHost(candidate, selection: source.selection, commands: commands, docker: docker,
                    requiresSessionApproval: source.requiresSessionApproval)
            } catch {
                await candidate.revoke()
                errorMessage = "Project access could not be inherited. Use Agent Access to select the folder again."
            }
        } catch {
            errorMessage = "Project access could not be inherited. Use Agent Access to select the folder again."
        }
    }

    /// Presentation provenance survives disconnect; this does not grant tools.
    func hasCommandOutput(for current: ProjectSelectionContext?) -> Bool {
        current != nil && commandOutputSelection == current && lastCommandOutput != nil
    }

    func hasCommandOutput(for current: ProjectSelectionContext?, publication: NativeWorkspacePublicationFence?) -> Bool {
        guard let publication else { return false }
        return commandOutputPublication === publication && hasCommandOutput(for: current)
    }

    func isPreparingReadAccess(for current: ProjectSelectionContext?) -> Bool {
        current != nil && pendingReadSelection == current
    }

    var isPreparingProjectAccess: Bool { pendingReadSelection != nil || isChoosing }

    private func finishPreparingReadAccess(id: UUID? = nil) {
        if let id, pendingReadID != id { return }
        pendingReadID = nil
        pendingReadSelection = nil
        isRestoringProjectAccess = false
    }

    func adoptSelectedFolder(url: URL, selection selected: ProjectSelectionContext,
                             chatMode: NativeAgentApprovalMode? = nil,
                             capabilities: NativeChatProjectGrantCapabilities? = nil,
                             beforeGrant: @escaping @MainActor () async -> Void = {},
                             commitGrant: @escaping @MainActor () async -> Bool = { true },
                             isCurrent: @escaping @MainActor () -> Bool) {
        prepareSelectedFolder(selected, chatMode: chatMode,
                              capabilities: capabilities ?? (chatMode == nil ? .readOnly : .readWriteCommands),
                              restoring: false, resolve: { (url, nil) }, isCurrent: isCurrent,
                              beforeGrant: beforeGrant, commitGrant: commitGrant)
    }

    func restoreFullAccess(selection: ProjectSelectionContext,
                           resolve: @escaping @MainActor () async -> RememberedAgentProject?,
                           authorizationIsCurrent: @escaping @MainActor (RememberedAgentProject) -> Bool,
                           isCurrent: @escaping @MainActor () -> Bool) {
        restoreProjectAccess(selection: selection, mode: .fullAccess, capabilities: .readWriteCommands,
            resolve: resolve, authorizationIsCurrent: authorizationIsCurrent, isCurrent: isCurrent)
    }

    func restoreProjectAccess(selection: ProjectSelectionContext, mode: NativeAgentApprovalMode,
                              capabilities: NativeChatProjectGrantCapabilities,
                              resolve: @escaping @MainActor () async -> RememberedAgentProject?,
                              authorizationIsCurrent: @escaping @MainActor (RememberedAgentProject) -> Bool,
                              isCurrent: @escaping @MainActor () -> Bool,
                              onUnavailable: @escaping @MainActor () -> Void = {}) {
        prepareSelectedFolder(selection, chatMode: mode, capabilities: capabilities, restoring: true, resolve: {
            guard let project = await resolve(), authorizationIsCurrent(project) else { return nil }
            return (project.url, project)
        }, isCurrent: isCurrent, beforeGrant: {}, commitGrant: { true }, restoredAuthorization: authorizationIsCurrent,
           onUnavailable: onUnavailable)
    }

    private func prepareSelectedFolder(_ selected: ProjectSelectionContext, chatMode: NativeAgentApprovalMode?,
                                       capabilities: NativeChatProjectGrantCapabilities, restoring: Bool,
                                       resolve: @escaping @MainActor () async -> (URL, RememberedAgentProject?)?,
                                       isCurrent: @escaping @MainActor () -> Bool,
                                       beforeGrant: @escaping @MainActor () async -> Void,
                                       commitGrant: @escaping @MainActor () async -> Bool,
                                       restoredAuthorization: (@MainActor (RememberedAgentProject) -> Bool)? = nil,
                                       onUnavailable: @escaping @MainActor () -> Void = {}) {
        guard capabilities.isValid, !isApplying, !isChoosing, isCurrent() else { return }
        if let chatMode { selectChatApprovalMode(chatMode) }
        // Repeated restoration of this exact live selection must not replace
        // an already-authorized editing/command host with a read-only host.
        guard !isEnabled(for: selected), !isPreparingReadAccess(for: selected) else { return }
        // Publish admission synchronously: a send in this same actor turn must
        // not capture a chat-only request before the queued host task starts.
        let expectedEpoch = UUID()
        epoch = expectedEpoch
        pendingReadID = expectedEpoch
        pendingReadSelection = selected
        isRestoringProjectAccess = restoring
        errorMessage = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.finishPreparingReadAccess(id: expectedEpoch) }
            guard self.epoch == expectedEpoch, !self.isApplying, !self.isChoosing, isCurrent() else { return }
            let resolved = await resolve()
            guard self.epoch == expectedEpoch, !self.isApplying, !self.isChoosing, isCurrent() else { return }
            guard let (url, project) = resolved, project?.isCurrent != false else {
                self.finishPreparingReadAccess(id: expectedEpoch)
                onUnavailable()
                return
            }
            do {
                let candidate = try NativeAgentWorkspaceHost(rootURL: url, allowsEditing: capabilities.editing,
                    recoveryLocation: self.recoveryLocation)
                guard candidate.rootIdentity == selected.rootIdentity, self.epoch == expectedEpoch, isCurrent() else {
                    if self.epoch == expectedEpoch, isCurrent() {
                        self.errorMessage = "The project opened, but agent reading could not start. Use Agent Access to try again."
                    }
                    await candidate.revoke()
                    return
                }
                let commands = capabilities.commands ? try NativeAgentCommandHost(rootURL: url,
                    grantID: candidate.grantID, expectedRootIdentity: selected.rootIdentity) : nil
                let docker = capabilities.commands ? try NativeAgentDockerActionHost(rootURL: url,
                    grantID: candidate.grantID) : nil
                await beforeGrant()
                guard await commitGrant() else {
                    await candidate.revoke(); await commands?.revoke(); await docker?.revoke()
                    if self.epoch == expectedEpoch, isCurrent() {
                        self.disconnect()
                        self.errorMessage = "Project access could not be saved. Grant access again to continue."
                    }
                    return
                }
                guard self.epoch == expectedEpoch, isCurrent() else {
                    await candidate.revoke(); await commands?.revoke(); await docker?.revoke()
                    return
                }
                await self.replaceHost(candidate, selection: selected, commands: commands, docker: docker,
                    restoredProject: project, restoredAuthorization: restoredAuthorization)
            } catch {
                guard self.epoch == expectedEpoch, isCurrent() else { return }
                self.errorMessage = (error as? NativeAgentProtectedPathFailure)?.errorDescription
                    ?? "The project opened, but agent reading could not start. Use Agent Access to try again."
            }
        }
    }

    func choose(window: NSWindow?, selection selected: ProjectSelectionContext, allowEditing: Bool = false, allowCommands: Bool = false,
                rememberAgentReading: @escaping @MainActor (URL, ProjectSelectionContext) async -> Bool = { _, selection in selection.allowsAgentReading },
                beforeGrant: @escaping @MainActor () async -> Void = {},
                commitGrant: @escaping @MainActor () async -> Bool = { true },
                isCurrent: @escaping @MainActor () -> Bool) {
        guard !isChoosing, !isApplying, isCurrent(), window != nil || folderChoiceOverride != nil else { return }
        let choice = UUID(); epoch = choice
        finishPreparingReadAccess()
        isChoosing = true; choosingSelection = selected; errorMessage = nil
        let completed: @MainActor (URL?) -> Void = { [weak self] url in
            Task { @MainActor in
                guard let self, self.epoch == choice else { return }
                self.panel = nil
                defer { if self.epoch == choice { self.isChoosing = false; self.choosingSelection = nil } }
                guard let url, isCurrent() else { return }
                do {
                    let shouldRememberReading = selected.persistence == .remembered && !selected.allowsAgentReading
                    let rememberedReading: Bool
                    if shouldRememberReading {
                        rememberedReading = await rememberAgentReading(url, selected)
                    } else {
                        rememberedReading = true
                    }
                    guard self.epoch == choice, isCurrent() else { return }
                    let candidate = try NativeAgentWorkspaceHost(rootURL: url, allowsEditing: allowEditing || allowCommands,
                        recoveryLocation: self.recoveryLocation)
                    guard candidate.rootIdentity == selected.rootIdentity, isCurrent() else {
                        await candidate.revoke()
                        self.errorMessage = "Select the currently open project folder."
                        return
                    }
                    let commands = allowCommands ? try NativeAgentCommandHost(rootURL: url, grantID: candidate.grantID) : nil
                    let docker = allowCommands ? try NativeAgentDockerActionHost(rootURL: url, grantID: candidate.grantID) : nil
                    await beforeGrant()
                    guard await commitGrant() else {
                        await candidate.revoke(); await commands?.revoke(); await docker?.revoke()
                        if self.epoch == choice, isCurrent() {
                            self.disconnect()
                            self.errorMessage = "Project access could not be saved. Grant access again to continue."
                        }
                        return
                    }
                    guard self.epoch == choice, isCurrent() else {
                        await candidate.revoke(); await commands?.revoke(); await docker?.revoke()
                        return
                    }
                    // replaceHost publishes synchronously before awaiting old-host
                    // cleanup, so the next send cannot capture the former read grant.
                    self.isChoosing = false; self.choosingSelection = nil
                    await self.replaceHost(candidate, selection: selected, commands: commands, docker: docker)
                    if shouldRememberReading && !rememberedReading {
                        self.errorMessage = "Agent access is active for this window, but it could not be remembered."
                    }
                } catch {
                    guard self.epoch == choice, isCurrent() else { return }
                    self.errorMessage = (error as? NativeAgentProtectedPathFailure)?.errorDescription
                        ?? "Agent access could not be opened. Select the project folder again."
                }
            }
        }
        if let folderChoiceOverride {
            folderChoiceOverride(completed)
            return
        }
        guard let window else { isChoosing = false; return }
        let panel = NSOpenPanel()
        WorkspaceAgentAccessPicker.configure(panel, projectName: selected.displayName,
                                             allowEditing: allowEditing, allowCommands: allowCommands,
                                             approvalMode: approvalMode,
                                             remembersAgentReading: selected.persistence == .remembered)
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.allowsMultipleSelection = false; panel.canCreateDirectories = false
        panel.resolvesAliases = false
        self.panel = panel
        panel.beginSheetModal(for: window) { response in
            completed(response == .OK ? panel.url : nil)
        }
    }

    private func cancelFolderChoice() {
        let activePanel = panel
        panel = nil; isChoosing = false; choosingSelection = nil
        if let choice = outsideEditChoice {
            outsideEditChoice = nil
            choice.continuation.resume(returning: nil)
        }
        activePanel?.cancel(nil)
    }

    private func chooseOutsideEditFolder(_ folder: URL, paths: [String], operation: String, reason: String) async -> URL? {
        let window = outsideEditWindow?()
        guard !isChoosing, window?.attachedSheet == nil, window != nil || outsideEditChoiceOverride != nil else { return nil }
        let choiceID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: nil); return }
                isChoosing = true
                outsideEditChoice = (choiceID, continuation)
                inputBlockWillBegin()
                let completed: @MainActor (URL?) -> Void = { [weak self] selected in
                    guard let self, let choice = self.outsideEditChoice, choice.id == choiceID else { return }
                    self.outsideEditChoice = nil
                    self.panel = nil; self.isChoosing = false
                    choice.continuation.resume(returning: selected)
                }
                if let outsideEditChoiceOverride { outsideEditChoiceOverride(folder, completed); return }
                guard let window else { completed(nil); return }
                let panel = NSOpenPanel()
                WorkspaceAgentAccessPicker.configureOutsideEdit(panel, folder: folder, paths: paths,
                                                               operation: operation, reason: reason)
                self.panel = panel
                panel.beginSheetModal(for: window) { response in
                    completed(response == .OK ? panel.url : nil)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.outsideEditChoice?.id == choiceID else { return }
                self.cancelFolderChoice()
            }
        }
    }

    // Internal injection seam uses the same identity check as the real picker.
    func replaceHost(_ candidate: NativeAgentWorkspaceHost, selection selected: ProjectSelectionContext,
                     commands: NativeAgentCommandHost? = nil, docker: NativeAgentDockerActionHost? = nil,
                     restoredProject: RememberedAgentProject? = nil, requiresSessionApproval: Bool = false,
                     restoredAuthorization: (@MainActor (RememberedAgentProject) -> Bool)? = nil) async {
        guard !isApplying, candidate.rootIdentity == selected.rootIdentity, selected.agentAccessIsCurrent,
              restoredProject == nil || restoredProject?.liveness === selected.agentLiveness,
              restoredProject.map({ $0.isCurrent && restoredAuthorization?($0) == true }) ?? true,
              commands == nil || (commands?.rootIdentity == candidate.rootIdentity && commands?.grantID == candidate.grantID && candidate.enabledToolNames.contains("createFile")),
              docker == nil || (docker?.rootIdentity == candidate.rootIdentity && docker?.grantID == candidate.grantID && candidate.enabledToolNames.contains("createFile")) else {
            await candidate.revoke(); await commands?.revoke(); await docker?.revoke(); return
        }
        let previous = host
        let previousCommands = commandHost
        let previousDocker = dockerHost
        resolveReview(approved: false)
        if outsideEditChoice != nil { cancelFolderChoice() }
        revokePublications()
        epoch = UUID(); host = candidate; selection = selected
        requiresApprovalForSession = requiresSessionApproval
        finishPreparingReadAccess()
        displayName = candidate.displayName; errorMessage = nil
        self.restoredProject = restoredProject
        self.restoredAuthorization = restoredAuthorization
        editingGranted = candidate.enabledToolNames.contains("createFile")
        commandHost = commands; dockerHost = docker; commandsGranted = commands != nil
        lastCommandOutput = nil
        lastCommand = nil
        lastVerifiedChangeSummary = nil
        lastCommandStatus = nil
        lastCommandOutputID = nil
        commandOutputSelection = nil
        commandOutputPublication = nil
        commandOutputOwner = nil
        await previous?.revoke(); await previousCommands?.revoke(); await previousDocker?.revoke()
    }

    func disconnect() {
        resolveReview(approved: false)
        revokePublications()
        epoch = UUID()
        finishPreparingReadAccess()
        cancelFolderChoice()
        let previous = host
        let previousCommands = commandHost
        let previousDocker = dockerHost
        host = nil; selection = nil; displayName = nil; errorMessage = nil; editingGranted = false
        restoredProject = nil
        restoredAuthorization = nil
        requiresApprovalForSession = false
        commandHost = nil; dockerHost = nil; commandsGranted = false
        Task { await previous?.revoke(); await previousCommands?.revoke(); await previousDocker?.revoke() }
    }

    func binding(selection current: ProjectSelectionContext?,
                 isCurrent: @escaping @MainActor @Sendable () -> Bool) throws -> NativeWorkspaceRunBinding? {
        if (isChoosing || isPreparingReadAccess(for: current)), isCurrent() {
            throw NativeRuntimeError.projectAccessPreparing
        }
        guard let host else { return nil }
        // A stale caller can be an old presentation of the same chat. Reject
        // that request without discarding the current owner's valid grant.
        guard isCurrent() else { return nil }
        guard isEnabled(for: current) else { disconnect(); return nil }
        let capturedEpoch = epoch
        let commands = commandHost
        let docker = dockerHost
        let phoneRunID = linkedPhoneReview?.id
        let configuration = try currentToolConfiguration(host: host)
        // Recheck canonical per-chat confirmation and the exact saved folder
        // binding at every admission and after each asynchronous review boundary.
        // Native hosts additionally verify the open root and pathname identities.
        let admissionIsCurrent: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.isEnabled(for: current) && self.linkedPhoneReview?.id == phoneRunID &&
                self.linkedPhoneReview?.isCurrent() != false && isCurrent()
        }
        let binding = try NativeWorkspaceRunBinding(configuration: configuration, projectLiveness: selection?.agentLiveness,
                                                    handler: { [weak self] call, context in
            guard let owner = self, let fence = context.publicationFence else {
                return .init(success: false, output: "Project access is no longer available.")
            }
            let (permitted, fullAccess, allowOutside) = await MainActor.run {
                let fullAccess = owner.allowsDirectFullAccess
                return (
                    owner.epoch == capturedEpoch && owner.host === host && admissionIsCurrent(),
                    fullAccess,
                    fullAccess && owner.allowsEditing
                )
            }
            guard permitted, !Task.isCancelled, fence.authorize(grantID: host.grantID) else {
                return .init(success: false, output: "Project access is no longer available for this response.")
            }
            do { try call.validate(configuration: configuration) }
            catch { return .init(success: false, output: "This action is outside the current project tool grant.") }
            if call.toolName == "runCommand" {
                guard let commands else { return .init(success: false, output: "Command access has not been granted.") }
                guard let command = call.arguments.command else { return .init(success: false, output: "The command is invalid.") }
                if NativeAgentDockerCommandPolicy.recognizes(command: command) {
                    guard phoneRunID == nil || fullAccess else {
                        return .init(success: false, output: "Linked phones can only run commands inside the granted project.")
                    }
                    guard let docker else { return .init(success: false, output: "External Docker actions require command access for this project.") }
                    return await owner.performDockerAction(host: docker, call: call, context: context,
                                                           epoch: capturedEpoch, isCurrent: admissionIsCurrent)
                }
                if let removal = NativeAgentSimpleRemove.parse(call), await MainActor.run(body: {
                    owner.approvalMode == .approveForMe && owner.canOfferReviewedDelete
                }) {
                    let result = await owner.performDelete(host: host, call: removal.call, context: context,
                        epoch: capturedEpoch, isCurrent: admissionIsCurrent, commandRemoval: removal)
                    return .init(success: result.success, output: result.output,
                                 nativeRemovalPath: result.success ? removal.call.arguments.path : nil)
                }
                return await owner.performCommand(host: commands, call: call, context: context, epoch: capturedEpoch, isCurrent: admissionIsCurrent)
            }
            if call.toolName == "trashPath" {
                return await owner.performDelete(host: host, call: call, context: context,
                                                 epoch: capturedEpoch, isCurrent: admissionIsCurrent)
            }
            if NativeAgentMutationOperation.toolNames.contains(call.toolName) {
                return await owner.performMutation(host: host, call: call, context: context, epoch: capturedEpoch, isCurrent: admissionIsCurrent)
            }
            let result = await host.execute(call, allowOutsidePaths: allowOutside)
            let stillPermitted = await MainActor.run {
                owner.epoch == capturedEpoch && owner.host === host && admissionIsCurrent()
            }
            guard stillPermitted, !Task.isCancelled, fence.authorize(grantID: host.grantID) else {
                return .init(success: false, output: "Project access changed before the result could be shared.")
            }
            return result
        })
        publications.removeAll { $0.value == nil }
        publications.append(WeakWorkspacePublicationFence(binding.publicationFence))
        return binding
    }

    /// Snapshot the same tool projection as binding, without minting a
    /// publication fence or preparing any action.
    func composerToolConfiguration(selection current: ProjectSelectionContext?) throws -> NativeWorkspaceConfiguration? {
        if isChoosing || isPreparingReadAccess(for: current) { throw NativeRuntimeError.projectAccessPreparing }
        guard let host, isEnabled(for: current) else { return nil }
        return try currentToolConfiguration(host: host)
    }

    private func currentToolConfiguration(host: NativeAgentWorkspaceHost) throws -> NativeWorkspaceConfiguration {
        let full = allowsDirectFullAccess
        let fullFileAccess = full && allowsEditing
        let allowsDocker = dockerHost != nil && commandHost != nil && (linkedPhoneReview == nil || full)
        return try NativeWorkspaceConfiguration(grantID: host.grantID,
            tools: host.enabledToolNames.filter { $0 != "trashPath" || canOfferReviewedDelete }
                + (commandHost == nil ? [] : ["runCommand"]),
            projectName: Self.projectLabel(selection?.displayName ?? host.displayName),
            allowsOutsidePaths: fullFileAccess ? true : nil,
            allowsOutsideEdits: allowsEditing && !fullFileAccess && linkedPhoneReview == nil ? true : nil,
            dockerApprovalMode: allowsDocker ? dockerApprovalMode : nil)
    }

    private var dockerApprovalMode: NativeAgentApprovalMode {
        approvalMode
    }

    private func revokePublications() {
        for publication in publications { publication.value?.revoke() }
        publications.removeAll()
    }

    private static func projectLabel(_ name: String) -> String {
        var result = ""
        for scalar in name.unicodeScalars {
            guard !CharacterSet.controlCharacters.contains(scalar) else { continue }
            let next = String(scalar)
            if result.utf8.count + next.utf8.count > 256 { break }
            result += next
        }
        return result.isEmpty ? "Selected project" : result
    }

    func resolveReview(id: UUID? = nil, approved: Bool, linkedPhoneAuthorized: Bool = false) {
        let pendingID = pendingReview?.id ?? pendingCommandReview?.id ?? pendingExternalActionReview?.id
        guard id == nil || id == pendingID else { return }
        if let phone = linkedPhoneReview, let id {
            guard phone.isCurrent() else { finishReview(approved: false); return }
            guard linkedPhoneAuthorized || phone.decideLocally(id, approved) else { return }
        }
        guard let live = durableReview else { finishReview(approved: approved); return }
        // Scope revocation and dismissal remain immediate while a decision write is suspended.
        if !approved && (id == nil || live.decisionReserved) { finishReview(approved: false); return }
        guard id == live.saved.id, !live.decisionReserved else { return }
        live.decisionReserved = true
        isSavingReviewDecision = true
        Task { @MainActor [weak self, live] in
            do {
                guard let self, self.durableReview === live else { return }
                guard live.isCurrent() else { self.finishReview(approved: false); return }
                guard ContinuousClock.now < live.deadline else {
                    self.finishReview(approved: false, durableResult: .expired); return
                }
                try await live.bridge.decide(live.saved, approved ? .acceptedForThisAttempt : .declined)
                guard self.durableReview === live else { return }
                guard !Task.isCancelled, live.isCurrent() else {
                    self.finishReview(approved: false); return
                }
                guard ContinuousClock.now < live.deadline else {
                    self.finishReview(approved: false, durableResult: .expired); return
                }
                self.finishReview(approved: approved, durableResult: approved ? .accepted : .declined)
            } catch {
                guard let self, self.durableReview === live else { return }
                self.mutationStatus = "The review decision could not be saved. No action was started."
                self.finishReview(approved: false, durableResult: .unavailable)
            }
        }
    }

    func resolveHunkReview(id: UUID, hunkIDs: Set<Int>?) {
        guard pendingReview?.id == id, let plan = pendingHunkPlan, hunkChoice != nil else { return }
        if let hunkIDs {
            guard !hunkIDs.isEmpty, hunkIDs.isSubset(of: Set(plan.hunks.map(\.id))) else { return }
        }
        finishReview(approved: false, hunkResult: hunkIDs.map(HunkChoice.selected) ?? .rejected)
    }

    /// One explicit Apply on the displayed selection. The durable exact-byte
    /// receipt is still prepared and accepted before the writer is admitted.
    func approveHunkReview(id: UUID, hunkIDs: Set<Int>) {
        guard pendingReview?.id == id, let plan = pendingHunkPlan, hunkChoice != nil,
              !hunkIDs.isEmpty, hunkIDs.isSubset(of: Set(plan.hunks.map(\.id))) else { return }
        finishReview(approved: false, hunkResult: .approved(hunkIDs))
    }

    private func finishReview(approved: Bool, durableResult: DurableReviewResult? = nil,
                              hunkResult: HunkChoice? = nil) {
        let continuation = approvalContinuation
        let durableContinuation = durableApprovalContinuation
        let selected = hunkChoice
        let id = pendingReview?.id ?? pendingCommandReview?.id ?? pendingExternalActionReview?.id
        hunkChoice = nil; hunkTimeout?.cancel(); hunkTimeout = nil; pendingHunkPlan = nil
        durableReview?.timeout?.cancel(); durableReview = nil; isSavingReviewDecision = false
        approvalContinuation = nil; durableApprovalContinuation = nil; reviewPublication = nil; pendingReview = nil; pendingCommandReview = nil; pendingExternalActionReview = nil
        continuation?.resume(returning: approved)
        durableContinuation?.resume(returning: durableResult ?? (approved ? .accepted : .cancelled))
        selected?.resume(returning: hunkResult)
        if let id { linkedPhoneReview?.event(.approvalEnded(id, approved)) }
    }

    private func cancelReview(id: UUID) {
        guard pendingReview?.id == id || pendingCommandReview?.id == id || pendingExternalActionReview?.id == id else { return }
        finishReview(approved: false)
    }

    private func awaitDurableReview(call: NativeWorkspaceToolCall, request: NativeChatToolReviewRequest,
                                    bridge: NativeChatToolReviewBridge, fence: NativeWorkspacePublicationFence,
                                    deadline: ContinuousClock.Instant, isCurrent: @escaping @MainActor () -> Bool,
                                    declineOnPrepare: Bool = false, autoApprove: Bool = false,
                                    present: @MainActor () -> Void) async -> DurableReviewResult {
        do {
            let saved = try await bridge.prepare(call, request)
            guard !Task.isCancelled, isCurrent() else { return .cancelled }
            guard ContinuousClock.now < deadline else { return .expired }
            guard saved.disposition == .awaitingDecision, saved.id == request.id,
                  saved.callID.utf8.elementsEqual(call.callID.utf8), saved.action == request.action,
                  saved.approvalMode == request.approvalMode.rawValue, saved.reason == request.reason,
                  saved.binding.profileID == request.selection.profileID,
                  saved.binding.windowID == request.selection.windowID,
                  saved.binding.projectGrantID == request.selection.grantID,
                  saved.binding.projectGrantRevision == request.selection.grantRevision,
                  saved.binding.rootIdentitySHA256 == Data(SHA256.hash(data: request.selection.rootIdentity.bytes)),
                  saved.binding.hostGrantID == call.grantID, saved.binding.sessionEpoch == request.sessionEpoch else {
                return .unavailable
            }
            let wallNow = Int64(Date().timeIntervalSince1970 * 1_000)
            guard saved.expiresAtMilliseconds > wallNow else { return .expired }
            let effectiveDeadline = min(deadline, ContinuousClock.now.advanced(by:
                .milliseconds(saved.expiresAtMilliseconds - max(wallNow, saved.preparedAtMilliseconds))))
            if autoApprove {
                guard isCurrent(), ContinuousClock.now < effectiveDeadline else { return .cancelled }
                try await bridge.decide(saved, .acceptedForThisAttempt)
                guard !Task.isCancelled, isCurrent() else { return .cancelled }
                return ContinuousClock.now < effectiveDeadline ? .accepted : .expired
            }
            if declineOnPrepare {
                guard isCurrent(), ContinuousClock.now < effectiveDeadline else { return .cancelled }
                try await bridge.decide(saved, .declined)
                return .declined
            }
            let live = DurableReview(saved: saved, bridge: bridge, deadline: effectiveDeadline, isCurrent: isCurrent)
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    guard !Task.isCancelled, isCurrent() else {
                        continuation.resume(returning: .cancelled); return
                    }
                    guard ContinuousClock.now < effectiveDeadline else {
                        continuation.resume(returning: .expired); return
                    }
                    durableReview = live
                    reviewPublication = (request.id, fence)
                    durableApprovalContinuation = continuation
                    present()
                    live.timeout = Task { @MainActor [weak self, weak live] in
                        do { try await Task.sleep(until: effectiveDeadline, clock: .continuous) }
                        catch { return }
                        guard let self, let live, self.durableReview === live else { return }
                        self.mutationStatus = "The review expired. No action was started."
                        self.finishReview(approved: false, durableResult: .expired)
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.cancelReview(id: request.id) }
            }
        } catch {
            mutationStatus = "The review could not be saved. No action was started."
            return Task.isCancelled || !isCurrent() ? .cancelled : .unavailable
        }
    }

    private func awaitHunkChoice(_ plan: NativeAgentMutationHunkPlan, for review: NativeAgentMutationReview,
                                 fence: NativeWorkspacePublicationFence, deadline: ContinuousClock.Instant,
                                 isCurrent: @escaping @MainActor @Sendable () -> Bool) async -> HunkChoice? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled, isCurrent(), ContinuousClock.now < deadline else {
                    continuation.resume(returning: nil); return
                }
                hunkChoice = continuation
                reviewPublication = (review.id, fence)
                pendingHunkPlan = plan
                pendingReview = review
                hunkTimeout = Task { @MainActor [weak self] in
                    do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                    self?.cancelReview(id: review.id)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelReview(id: review.id) }
        }
    }

    /// Stop the response that owns this exact review, not whichever pane is focused.
    /// Revoke/cancel the run before releasing its declined approval continuation.
    @discardableResult
    func stopReview(id: UUID, cancelRun: (NativeWorkspacePublicationFence) -> Bool) -> Bool {
        guard pendingReview?.id == id || pendingCommandReview?.id == id || pendingExternalActionReview?.id == id,
              let publication = reviewPublication, publication.id == id,
              cancelRun(publication.fence) else { return false }
        cancelReview(id: id)
        return true
    }

    private func performDockerAction(host: NativeAgentDockerActionHost,
                                     call: NativeWorkspaceToolCall, context: NativeWorkspaceToolExecutionContext,
                                     epoch captured: UUID,
                                     isCurrent: @escaping @MainActor @Sendable () -> Bool) async -> NativeWorkspaceToolResult {
        guard reviewOperationID == nil, pendingReview == nil, pendingCommandReview == nil, pendingExternalActionReview == nil,
              !isApplying, allowsCommands, dockerHost === host, let selected = selection, let fence = context.publicationFence,
              isCurrent(), linkedPhoneReview == nil || allowsDirectFullAccess else {
            return .init(success: false, output: "External Docker actions are unavailable or another operation is awaiting review.")
        }
        let operationID = UUID(); reviewOperationID = operationID
        let policyRevision = chatApprovalRevision
        let actionMode = dockerApprovalMode
        defer { if reviewOperationID == operationID { reviewOperationID = nil } }
        var review: NativeAgentDockerActionReview?
        var executionStarted = false
        var nativeResult: NativeWorkspaceToolResult?
        do {
            try call.arguments.validate(tool: "runCommand")
            guard call.grantID == host.grantID else { throw NativeAgentDockerActionFailure.inactive }
            let prepared = try await host.prepare(command: call.arguments.command ?? "", workingDirectory: call.arguments.path,
                                                  timeoutSeconds: call.arguments.timeoutSeconds ?? 120,
                                                  approvalMode: actionMode)
            guard let prepared else { throw NativeAgentDockerActionFailure.unsupported }
            review = prepared
            try Task.checkCancellation()
            guard epoch == captured, chatApprovalRevision == policyRevision, dockerHost === host,
                  selection == selected, isCurrent(), fence.authorize(grantID: host.grantID) else {
                throw NativeRuntimeError.cancelled
            }
            try await context.beginApproval()
            let accepted: Bool
            let required = requiresApprovalForSession || prepared.requiresApproval(in: actionMode)
            let automaticReason = !required && actionMode == .approveForMe ? prepared.automaticApprovalReason : nil
            if !required {
                accepted = true
            } else {
                accepted = await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        guard !Task.isCancelled, epoch == captured, chatApprovalRevision == policyRevision, isCurrent()
                        else { continuation.resume(returning: false); return }
                        reviewPublication = (prepared.id, fence)
                        approvalContinuation = continuation
                        pendingExternalActionReview = prepared
                    }
                } onCancel: {
                    Task { @MainActor [weak self] in self?.cancelReview(id: prepared.id) }
                }
            }
            try await context.endApproval()
            try Task.checkCancellation()
            guard accepted else {
                await host.cancelPending(reviewID: prepared.id)
                return .init(success: false, output: "The external Docker action was declined. No external action was launched.")
            }
            guard epoch == captured, chatApprovalRevision == policyRevision,
                  dockerHost === host, selection == selected, isCurrent(), fence.authorize(grantID: host.grantID)
            else { throw NativeRuntimeError.cancelled }
            isApplying = true
            defer { if !executionStarted { isApplying = false } }
            try await context.beginExecution()
            if Task.isCancelled || epoch != captured || chatApprovalRevision != policyRevision ||
                dockerHost !== host || selection != selected || !isCurrent() || !fence.authorize(grantID: host.grantID) {
                await host.cancelPending(reviewID: prepared.id)
            }
            executionStarted = true
            activeCommandID = prepared.id; lastCommandOutput = ""; lastCommandStatus = .running
            lastCommand = prepared.command; lastVerifiedChangeSummary = nil
            lastCommandOutputID = prepared.id
            commandOutputSelection = selected
            commandOutputPublication = fence
            commandOutputOwner = fence.chatOutputOwner
            let progress = "Running Docker. Stop cancels the client. Containers keep running."
            mutationStatus = automaticReason.map { "Auto-approved. \($0) \(progress)" } ?? progress
            let outcome = await host.executeWithSettlement(reviewID: prepared.id, authorization: fence) { [weak self] output in
                Task { @MainActor in
                    guard let self, self.activeCommandID == prepared.id else { return }
                    self.lastCommandOutput = (self.lastCommandOutput ?? "") + output
                }
            }
            // Register native client settlement before parsing the receipt or
            // ending execution. A successful Docker build is still a
            // `runCommand`, and the supervisor requires one exact settlement
            // handle before it may continue the model turn.
            let settlement = NativeAgentCommandAccessSettlement(
                call: call, publicationFence: fence, process: outcome.settlement
            )
            context.registerCommandSettlement(settlement)
            let result = outcome.result
            nativeResult = result
            activeCommandID = nil
            let receipt = try? JSONDecoder().decode(CommandPresentation.self, from: Data(result.output.utf8))
            if receipt?.launched == true {
                if settlement.state == .confirmed {
                    mutationDidSettle(selected.rootIdentity)
                } else if settlement.state == .pending {
                    Task { @MainActor [weak self] in
                        guard await settlement.waitForSettlement() else { return }
                        self?.mutationDidSettle(selected.rootIdentity)
                    }
                }
            }
            lastCommandOutput = receipt?.output ?? result.output
            lastCommandStatus = outcome.settlement.state == .confirmed
                ? Self.commandOutputStatus(resultJSON: result.output, success: result.success) : .resultUnverified
            let summary = receipt?.summary ?? "Docker ended. Check the result in Docker Desktop before retrying."
            mutationStatus = automaticReason.map { "Auto-approved. \($0) \(summary)" } ?? summary
            try await context.endExecution()
            executionStarted = false; isApplying = false
            return result
        } catch {
            if let review { cancelReview(id: review.id); await host.cancelPending(reviewID: review.id) }
            // Docker can leave an external image or service behind. Once a
            // native receipt exists, never replace that factual evidence with
            // generic failure prose if bookkeeping delivery fails afterward.
            if let nativeResult {
                isApplying = false; activeCommandID = nil
                return nativeResult
            }
            if executionStarted {
                lastCommandStatus = .resultUnverified
                try? await context.endExecution()
                return .init(success: false, output: "Docker execution ended but its result could not be delivered. Inspect Docker Desktop before retrying.")
            }
            isApplying = false; activeCommandID = nil
            return .init(success: false, output: (error as? LocalizedError)?.errorDescription ?? "The external Docker action could not proceed. No external action was launched.")
        }
    }

    private func performCommand(host: NativeAgentCommandHost, call: NativeWorkspaceToolCall,
                                context: NativeWorkspaceToolExecutionContext, epoch captured: UUID,
                                isCurrent: @escaping @MainActor @Sendable () -> Bool) async -> NativeWorkspaceToolResult {
        guard reviewOperationID == nil, pendingReview == nil, pendingCommandReview == nil, pendingExternalActionReview == nil, !isApplying, allowsCommands,
              commandHost === host, let selected = selection,
              let fence = context.publicationFence, isCurrent(),
              commandEditorControls != nil || acquireCommandLease != nil else {
            return .init(success: false, output: "Reviewed commands are unavailable or another operation is awaiting review.")
        }
        let editorControls = commandEditorControls
        let fallbackAcquire = acquireCommandLease
        let operationID = UUID(); reviewOperationID = operationID
        let policyRevision = chatApprovalRevision
        let mode = approvalMode
        // A matching canonical confirmation restores the same mode as the
        // explicit picker. The binding rechecks that proof before admission.
        let useFullAccess = allowsDirectFullAccess
        let scopedPhoneRun = linkedPhoneReview != nil && !useFullAccess
        defer { if reviewOperationID == operationID { reviewOperationID = nil } }
        var review: NativeAgentCommandReview?
        var executionStarted = false
        var nativeResult: NativeWorkspaceToolResult?
        var durableAttempt = false
        var approvalOpen = false
        do {
            try call.arguments.validate(tool: "runCommand")
            guard call.grantID == host.grantID, let command = call.arguments.command else {
                throw NativeAgentCommandFailure.invalidRequest
            }
            var prepared = try await host.prepare(command: command, workingDirectory: call.arguments.path,
                                                  timeoutSeconds: call.arguments.timeoutSeconds ?? 30,
                                                  fullAccess: useFullAccess, requestsNetwork: call.arguments.requestsNetwork == true)
            review = prepared
            try Task.checkCancellation()
            guard epoch == captured, commandHost === host, isCurrent() else { throw NativeRuntimeError.cancelled }
            let shouldProbe = mode == .askForApproval && !useFullAccess && prepared.isOfflineProjectCommand
            let sandboxVerified = (!scopedPhoneRun && (requiresApprovalForSession || shouldProbe) || useFullAccess)
                ? false
                : await host.verifyAutomaticSandbox(reviewID: prepared.id)
            if scopedPhoneRun && (!sandboxVerified || prepared.networkRequest != nil || prepared.shellNetwork != nil ||
                                  prepared.gitCommitMessage != nil || prepared.initializesGitRepository) {
                throw NativeAgentCommandFailure.unavailable
            }
            try Task.checkCancellation()
            guard epoch == captured, commandHost === host, selection == selected,
                  chatApprovalRevision == policyRevision, approvalMode == mode, isCurrent(),
                  fence.authorize(grantID: host.grantID) else { throw NativeRuntimeError.cancelled }
            let reviewDeadline = ContinuousClock.now.advanced(by: NativeRuntimeProtocolV3.maximumApprovalWait)
            let editorScope: NativeAgentCommandEditorScope = prepared.networkRequest != nil ||
                prepared.gitCommitMessage != nil || prepared.initializesGitRepository
                ? .readOnly : useFullAccess ? .fullAccess : .project(rootPath: prepared.projectRootPath)
            if !shouldProbe {
                prepared.tabBlockers = try editorControls?.blockers(selected, editorScope) ?? []
                review = prepared
            }
            let protectDeletes = mode == .approveForMe && !requiresApprovalForSession &&
                prepared.isOfflineProjectCommand && !prepared.requiresApproval(mode: mode, sandboxVerified: sandboxVerified)
            if shouldProbe || protectDeletes {
                try await context.beginApproval()
                approvalOpen = true
                let probeLease: NativeAgentEditorMutationLease
                if let editorControls {
                    probeLease = try editorControls.acquire(selected, protectDeletes ? editorScope : .readOnly)
                } else if protectDeletes, let fallbackAcquire {
                    probeLease = try fallbackAcquire(selected)
                } else {
                    probeLease = NativeAgentEditorMutationLease {}
                }
                guard !Task.isCancelled, epoch == captured, commandHost === host, selection == selected,
                      chatApprovalRevision == policyRevision, approvalMode == mode, isCurrent(),
                      fence.authorize(grantID: host.grantID) else {
                    probeLease.release()
                    throw NativeRuntimeError.cancelled
                }
                isApplying = true
                commandSettlementID = prepared.id
                mutationStatus = protectDeletes ? "Checking the command with deletions blocked…" :
                    "Checking the command with project writes blocked…"
                let trial = await host.probeProjectWrites(reviewID: prepared.id, authorization: fence,
                                                         probe: protectDeletes ? .deletion : .allWrites)
                let probeSettlement = makeCommandSettlement(trial, call: call, selection: selected,
                    publication: fence, commandID: prepared.id, lease: probeLease)
                let stillCurrent = !Task.isCancelled && epoch == captured && chatApprovalRevision == policyRevision &&
                    approvalMode == mode && selection == selected && commandHost === host && isCurrent() &&
                    fence.authorize(grantID: host.grantID)
                if trial.readOnlyWriteDenied && probeSettlement.state == .confirmed && stillCurrent {
                    context.registerCommandProbeSettlement(probeSettlement)
                    prepared.projectWriteDeniedBeforeApproval = shouldProbe
                    prepared.projectDeletionDeniedBeforeApproval = protectDeletes
                    review = prepared
                } else {
                    // A completed read-only command is the only execution of
                    // this call. Record its exact ownership through the normal
                    // receipt path. If Stop prevents that transition, still
                    // retain its process through the separate proof registry.
                    var registered = false
                    defer {
                        if !registered && trial.launched { context.registerCommandProbeSettlement(probeSettlement) }
                    }
                    await host.cancelPending(reviewID: prepared.id)
                    approvalOpen = false
                    try await context.endApproval()
                    guard stillCurrent else { throw NativeRuntimeError.cancelled }
                    if trial.launched {
                        try await context.beginExecution()
                        context.registerCommandSettlement(probeSettlement)
                        registered = true
                    }
                    nativeResult = trial.result
                    beginCommandDisplay(prepared, selection: selected, publication: fence)
                    finishCommandDisplay(trial, state: probeSettlement.state)
                    if trial.launched { try await context.endExecution() }
                    return trial.result
                }
            }
            if shouldProbe || protectDeletes {
                prepared.tabBlockers = try editorControls?.blockers(selected, editorScope) ?? []
                review = prepared
            }
            let required = prepared.deniedBeforeApproval || requiresApprovalForSession
                || (mode == .approveForMe && prepared.shellNetwork != nil) || prepared.requiresApproval(
                mode: mode,
                sandboxVerified: sandboxVerified
            )
            // Repository creation is a typed metadata publication, not a
            // synthetic local-only shell approval. It needs a durable exact
            // command decision before the approval phase begins.
            if prepared.initializesGitRepository, context.reviewBridge == nil {
                throw NativeAgentCommandFailure.unavailable
            }
            var durableRequest: NativeChatToolReviewRequest?
            if context.reviewBridge != nil, required {
                durableAttempt = true
                guard prepared.nodeRuntime == nil || prepared.nodeRuntime?.observation != nil else {
                    throw NativeAgentCommandFailure.unavailable
                }
                let reviewMode: NativeAgentApprovalMode = (mode == .fullAccess && prepared.nodeRuntime == nil) ? .askForApproval : mode
                durableRequest = try .init(id: prepared.id, selection: selected, sessionEpoch: captured,
                    action: .init(toolName: call.toolName, relativePath: prepared.workingDirectory,
                        command: .init(observedUTF8: prepared.command), timeoutSeconds: prepared.timeoutSeconds,
                        nodeRuntime: prepared.nodeRuntime?.observation), approvalMode: reviewMode,
                    reason: prepared.nodeRuntime == nil ? .approvalMode : .directNodeRuntime)
            } else { durableRequest = nil }
            if !approvalOpen {
                try await context.beginApproval()
                approvalOpen = true
            }
            var accepted: Bool
            var durableResult: DurableReviewResult?
            var lateLocalDeclined = false
            let offered = prepared
            if !required {
                // Explicit native policy grants this already-admitted operation.
                // Keep balanced authorization bookkeeping for execution budgets,
                // but never publish or resolve a human-review continuation.
                accepted = true
            } else if let bridge = context.reviewBridge, let durableRequest {
                let result = await awaitDurableReview(call: call, request: durableRequest, bridge: bridge, fence: fence,
                    deadline: reviewDeadline, isCurrent: { [weak self] in
                        guard let self else { return false }
                        return self.epoch == captured && self.commandHost === host && self.selection == selected &&
                            self.chatApprovalRevision == policyRevision && self.approvalMode == mode &&
                            isCurrent() && fence.authorize(grantID: host.grantID)
                    }, present: { pendingCommandReview = offered })
                durableResult = result; accepted = result == .accepted
            } else {
                accepted = await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        guard !Task.isCancelled, epoch == captured, chatApprovalRevision == policyRevision, isCurrent()
                        else { continuation.resume(returning: false); return }
                        reviewPublication = (offered.id, fence)
                        approvalContinuation = continuation
                        pendingCommandReview = offered
                    }
                } onCancel: {
                    Task { @MainActor [weak self] in self?.cancelReview(id: offered.id) }
                }
            }
            // A tab can become dirty while the first exact-command decision is
            // on screen. Keep this tool's single approval phase open and offer
            // the same prepared command with the new blocker set. An already
            // accepted durable review is not prepared or decided a second time.
            if accepted && prepared.tabBlockers.isEmpty {
                try Task.checkCancellation()
                guard epoch == captured, chatApprovalRevision == policyRevision,
                      approvalMode == mode, commandHost === host, selection == selected, isCurrent(),
                      fence.authorize(grantID: host.grantID) else { throw NativeRuntimeError.cancelled }
                let lateBlockers = try editorControls?.blockers(selected, editorScope) ?? []
                if !lateBlockers.isEmpty {
                    if prepared.deniedBeforeApproval { throw NativeAgentEditorMutationError.commandTabsChanged }
                    prepared.tabBlockers = lateBlockers
                    review = prepared
                    let lateOffer = prepared
                    if let bridge = context.reviewBridge, durableRequest == nil {
                        durableAttempt = true
                        guard prepared.nodeRuntime == nil || prepared.nodeRuntime?.observation != nil else {
                            throw NativeAgentCommandFailure.unavailable
                        }
                        let reviewMode: NativeAgentApprovalMode = (mode == .fullAccess && prepared.nodeRuntime == nil)
                            ? .askForApproval : mode
                        durableRequest = try .init(id: prepared.id, selection: selected, sessionEpoch: captured,
                            action: .init(toolName: call.toolName, relativePath: prepared.workingDirectory,
                                command: .init(observedUTF8: prepared.command), timeoutSeconds: prepared.timeoutSeconds,
                                nodeRuntime: prepared.nodeRuntime?.observation), approvalMode: reviewMode,
                            reason: prepared.nodeRuntime == nil ? .approvalMode : .directNodeRuntime)
                        guard let lateRequest = durableRequest else { throw NativeAgentCommandFailure.unavailable }
                        let result = await awaitDurableReview(call: call, request: lateRequest, bridge: bridge,
                            fence: fence, deadline: reviewDeadline, isCurrent: { [weak self] in
                                guard let self else { return false }
                                return self.epoch == captured && self.commandHost === host && self.selection == selected &&
                                    self.chatApprovalRevision == policyRevision && self.approvalMode == mode &&
                                    isCurrent() && fence.authorize(grantID: host.grantID)
                            }, present: { pendingCommandReview = lateOffer })
                        durableResult = result; accepted = result == .accepted
                    } else {
                        accepted = await withTaskCancellationHandler {
                            await withCheckedContinuation { continuation in
                                guard !Task.isCancelled, epoch == captured, chatApprovalRevision == policyRevision,
                                      approvalMode == mode, commandHost === host, selection == selected, isCurrent(),
                                      fence.authorize(grantID: host.grantID) else {
                                    continuation.resume(returning: false); return
                                }
                                reviewPublication = (lateOffer.id, fence)
                                approvalContinuation = continuation
                                pendingCommandReview = lateOffer
                            }
                        } onCancel: {
                            Task { @MainActor [weak self] in self?.cancelReview(id: lateOffer.id) }
                        }
                        lateLocalDeclined = !accepted
                    }
                }
            }
            if durableResult == nil { try Task.checkCancellation() }
            guard accepted else {
                approvalOpen = false
                try await context.endApproval()
                await host.cancelPending(reviewID: prepared.id)
                if !lateLocalDeclined, let durableResult, durableResult != .declined {
                    return NativeAgentCommandReceipt.notLaunched(durableResult.refusalReason,
                        afterReadOnlyCheck: prepared.projectWriteDeniedBeforeApproval).result
                }
                if prepared.projectWriteDeniedBeforeApproval {
                    return .init(success: false, output: "Write access was declined. The read-only check changed no project files.")
                }
                if prepared.projectDeletionDeniedBeforeApproval {
                    return .init(success: false, output: "Deletion was declined. The command was not run again.")
                }
                return .init(success: false, output: "The command was declined. No command was launched.")
            }
            try Task.checkCancellation()
            guard epoch == captured, chatApprovalRevision == policyRevision,
                  commandHost === host, selection == selected, isCurrent(),
                  durableRequest == nil || ContinuousClock.now < reviewDeadline,
                  fence.authorize(grantID: host.grantID) else {
                throw NativeRuntimeError.cancelled
            }
            if let message = prepared.gitCommitMessage {
                approvalOpen = false
                try await context.endApproval()
                await host.cancelPending(reviewID: prepared.id)
                try Task.checkCancellation()
                guard epoch == captured, chatApprovalRevision == policyRevision, approvalMode == mode,
                      commandHost === host, selection == selected, isCurrent(),
                      fence.authorize(grantID: host.grantID) else { throw NativeRuntimeError.cancelled }
                let opened = openGitCommitReview?(prepared.id, selected, message) == true
                return NativeAgentCommandReceipt.notLaunched(
                    opened ? "Git Changes was opened with the proposed message. Inspect staged changes, then use its separate Commit action."
                        : "Git Changes could not be opened. Review staged changes there and use its separate Commit action."
                ).result
            }
            if !prepared.tabBlockers.isEmpty {
                guard let editorControls else { throw NativeAgentEditorMutationError.dirtyCommandTabs }
                let reviewWasDurable = durableRequest != nil
                try await editorControls.closeTabs(selected, editorScope, prepared.tabBlockers) {
                    !Task.isCancelled && self.epoch == captured && self.chatApprovalRevision == policyRevision &&
                        self.approvalMode == mode && self.commandHost === host && self.selection == selected &&
                        isCurrent() && fence.authorize(grantID: host.grantID) &&
                        (!reviewWasDurable || ContinuousClock.now < reviewDeadline)
                }
                try Task.checkCancellation()
                guard epoch == captured, chatApprovalRevision == policyRevision,
                      approvalMode == mode, commandHost === host, selection == selected, isCurrent(),
                      fence.authorize(grantID: host.grantID),
                      durableRequest == nil || ContinuousClock.now < reviewDeadline else {
                    throw NativeRuntimeError.cancelled
                }
            }
            approvalOpen = false
            try await context.endApproval()
            let lease: NativeAgentEditorMutationLease
            if let editorControls {
                lease = try editorControls.acquire(selected, editorScope)
            } else if let fallbackAcquire {
                lease = try fallbackAcquire(selected)
            } else {
                throw NativeAgentCommandFailure.unavailable
            }
            var cleanupRetained = false
            isApplying = true
            defer { if !cleanupRetained { lease.release(); isApplying = false; commandSettlementID = nil } }
            try await context.beginExecution()
            if Task.isCancelled || epoch != captured || chatApprovalRevision != policyRevision ||
                commandHost !== host || selection != selected || !isCurrent() ||
                (durableRequest != nil && ContinuousClock.now >= reviewDeadline) ||
                !fence.authorize(grantID: host.grantID) {
                // Preserve the no-launch receipt and finish the exact call's settlement.
                await host.cancelPending(reviewID: prepared.id)
            }
            executionStarted = true
            beginCommandDisplay(prepared, selection: selected, publication: fence)
            commandSettlementID = prepared.id
            mutationStatus = prepared.shellNetwork == nil
                ? "Running command in \(prepared.workingDirectory)…"
                : "Running command with network access in \(prepared.workingDirectory)…"
            let outcome = await host.executeWithSettlement(reviewID: prepared.id, authorization: fence,
                approvedProjectWrite: prepared.deniedBeforeApproval) { [weak self] output in
                Task { @MainActor in
                    guard let self, self.activeCommandID == prepared.id,
                          output.utf8.count >= (self.lastCommandOutput?.utf8.count ?? 0) else { return }
                    self.lastCommandOutput = output
                }
            }
            // Register ownership synchronously before any parsing, cancellation
            // check, timing transition or await can prevent retention by a run.
            let settlement = makeCommandSettlement(outcome, call: call, selection: selected,
                publication: fence, commandID: prepared.id, lease: lease)
            cleanupRetained = true
            context.registerCommandSettlement(settlement)
            let result = outcome.result
            nativeResult = result
            finishCommandDisplay(outcome, state: settlement.state)
            try await context.endExecution()
            executionStarted = false
            return result
        } catch {
            if approvalOpen { try? await context.endApproval() }
            if let review { cancelReview(id: review.id); await host.cancelPending(reviewID: review.id) }
            // Native execution and its opaque process settlement have already
            // been registered. Stop may reject the transient `endExecution`
            // status frame, but it must not replace factual command evidence
            // with prose before the Local Worker bridge can retain it.
            if let nativeResult { return nativeResult }
            if executionStarted {
                lastCommandStatus = .resultUnverified
                try? await context.endExecution()
                return .init(success: false, output: "Command execution ended but its result could not be delivered. Check native command output; project files may have changed.")
            }
            // A failed pre-launch identity check must not leave a Full access
            // chip attached to an obsolete folder. Never change an executing
            // command's settlement or a host installed after this attempt.
            let rootIsCurrent = await host.hasCurrentRootIdentity()
            if !rootIsCurrent, epoch == captured, commandHost === host, selection == selected, !isApplying {
                disconnect()
                errorMessage = mode == .fullAccess
                    ? "The project folder changed. Open it again and grant Full access."
                    : "The project folder changed. Open it again and grant project access."
            }
            if durableAttempt {
                return NativeAgentCommandReceipt.notLaunched(
                    (error as? LocalizedError)?.errorDescription ?? "The review is unavailable.",
                    afterReadOnlyCheck: review?.projectWriteDeniedBeforeApproval == true).result
            }
            if review?.initializesGitRepository == true {
                return NativeAgentCommandReceipt.notLaunched(
                    "A durable command review is unavailable for repository initialization.").result
            }
            if let failure = error as? NativeAgentCommandFailure,
               failure == .unsupportedGitMetadata || failure == .gitRepositoryAlreadyExists {
                return NativeAgentCommandReceipt.notLaunched(failure.localizedDescription).result
            }
            return .init(success: false, output: (error as? LocalizedError)?.errorDescription ?? "The command could not proceed. No command was launched.")
        }
    }

    private func beginCommandDisplay(_ prepared: NativeAgentCommandReview, selection: ProjectSelectionContext,
                                     publication: NativeWorkspacePublicationFence) {
        activeCommandID = prepared.id; lastCommandOutput = ""; lastCommandStatus = .running
        lastCommand = prepared.command; lastVerifiedChangeSummary = nil
        lastCommandOutputID = prepared.id
        commandOutputSelection = selection
        commandOutputPublication = publication
        commandOutputOwner = publication.chatOutputOwner
    }

    private func makeCommandSettlement(_ outcome: NativeAgentCommandExecutionOutcome, call: NativeWorkspaceToolCall,
                                       selection selected: ProjectSelectionContext,
                                       publication: NativeWorkspacePublicationFence, commandID: UUID,
                                       lease: NativeAgentEditorMutationLease) -> NativeAgentCommandAccessSettlement {
        NativeAgentCommandAccessSettlement(call: call, publicationFence: publication, process: outcome.settlement,
                                          lease: lease) { [weak self] state in
            guard let self else { return }
            if state == .confirmed && outcome.launched { self.mutationDidSettle(selected.rootIdentity) }
            guard self.commandSettlementID == commandID else { return }
            if state == .confirmed {
                self.commandSettlementID = nil; self.isApplying = false
                self.mutationStatus = "Command processes stopped. Review project files before continuing."
            } else {
                self.mutationStatus = "Command cleanup could not be verified. Project editing remains paused."
            }
        }
    }

    private func finishCommandDisplay(_ outcome: NativeAgentCommandExecutionOutcome,
                                      state: NativeAgentCommandSettlementState) {
        activeCommandID = nil
        let result = outcome.result
        let receipt = try? JSONDecoder().decode(CommandPresentation.self, from: Data(result.output.utf8))
        lastCommandOutput = receipt?.output ?? result.output
        lastVerifiedChangeSummary = state == .confirmed ? outcome.verifiedChangeSummary : nil
        lastCommandStatus = state == .confirmed
            ? Self.commandOutputStatus(resultJSON: result.output, success: result.success) : .resultUnverified
        switch state {
        case .confirmed:
            mutationStatus = lastVerifiedChangeSummary ?? receipt?.summary ?? "Command result could not be verified."
        case .pending:
            mutationStatus = "Stopping remaining command processes. Project editing remains paused."
        case .lost:
            mutationStatus = "Command cleanup could not be verified. Project editing remains paused."
        }
    }

    private struct CommandPresentation: Decodable {
        let status: String
        let output: String
        let message: String
        let cleanupIncomplete: Bool
        let launched: Bool
        let cancelled: Bool
        let timedOut: Bool
        let truncated: Bool
        let exitCode: Int?
        let terminationSignal: Int?
        let executionKind: String?
        let externalEffect: String?
        let resourceName: String?

        var summary: String {
            guard launched else { return message }
            if executionKind == "externalDocker" {
                if externalEffect == "present" {
                    return "Docker started \(resourceName ?? "a Fusion-managed container"). It remains running outside Fusion."
                }
                return message
            }
            if status == "supervisionFailed" { return message + " Command outcome is unverified; project files may have changed." }
            let state: String
            if cancelled { state = "Command cancelled." }
            else if timedOut { state = "Command reached its time limit." }
            else if let exitCode { state = "Command finished with exit code \(exitCode)." }
            else if let terminationSignal { state = "Command stopped by signal \(terminationSignal)." }
            else { state = "Command stopped." }
            return state + (truncated ? " Output reached its limit." : "") + " Project files may have changed."
        }
    }

    static func commandOutputStatus(resultJSON: String, success: Bool) -> NativeAgentCommandOutputStatus {
        let receipt = try? JSONDecoder().decode(CommandPresentation.self, from: Data(resultJSON.utf8))
        guard let receipt, !receipt.cleanupIncomplete else { return .resultUnverified }
        if receipt.executionKind == "externalDocker",
           receipt.externalEffect == "present" || receipt.externalEffect == "unknown" {
            return .resultUnverified
        }
        if receipt.status == "cancelled", receipt.cancelled { return .cancelled }
        switch receipt.status {
        case "completed": return success ? .completed : .failed
        case "supervisionFailed": return .resultUnverified
        case "notLaunched", "timedOut", "outputLimit", "workspaceChanged": return .failed
        default: return .resultUnverified
        }
    }

    /// A delete decision lives only in this attempt. Keep its displayed
    /// inventory local and give a changed snapshot a different review ID. Old
    /// readers can still decode the ordinary outcome without a new audit action.
    private var canOfferReviewedDelete: Bool {
        if let linkedPhoneReview { return approvalMode == .askForApproval && linkedPhoneReview.allowsReviewedDelete }
        return approvalMode == .askForApproval || approvalMode == .approveForMe
    }

    private func performDelete(host: NativeAgentWorkspaceHost, call: NativeWorkspaceToolCall,
                               context: NativeWorkspaceToolExecutionContext, epoch captured: UUID,
                               isCurrent: @escaping @MainActor @Sendable () -> Bool,
                               commandRemoval: NativeAgentSimpleRemove? = nil) async -> NativeWorkspaceToolResult {
        guard canOfferReviewedDelete, commandRemoval == nil || approvalMode == .approveForMe, reviewOperationID == nil,
              pendingReview == nil, pendingCommandReview == nil, pendingExternalActionReview == nil,
              !isApplying, allowsEditing, let selection, let leaseFor = acquireMutationLease,
              let fence = context.publicationFence, isCurrent() else {
            return .init(success: false, output: "This delete cannot be reviewed in the current project.")
        }
        let operation = UUID()
        let revision = chatApprovalRevision
        let mode = approvalMode
        let deadline = ContinuousClock.now.advanced(by: NativeRuntimeProtocolV3.maximumApprovalWait)
        reviewOperationID = operation
        defer { if reviewOperationID == operation { reviewOperationID = nil } }
        func current() -> Bool {
            !Task.isCancelled && epoch == captured && chatApprovalRevision == revision && self.selection == selection &&
            self.host === host && approvalMode == mode && isCurrent() &&
            ContinuousClock.now < deadline && fence.authorize(grantID: host.grantID)
        }
        var offeredID: UUID?
        var approvalOpen = false
        do {
            try await context.beginApproval()
            approvalOpen = true
            while current() {
                let candidate = try await host.prepareMutation(call)
                offeredID = candidate.id
                guard current(), let inventory = candidate.deleteReview else { throw NativeRuntimeError.cancelled }
                if let commandRemoval, !commandRemoval.recursively, inventory.directoryCount > 0 {
                    await host.cancelPendingMutation(reviewID: candidate.id)
                    try await context.endApproval()
                    return .init(success: false, output: "This command removes files. The target is a folder.")
                }
                var savedDeletion: NativeAgentWorkspaceHost.SavedDeletion?
                if mode == .approveForMe, !requiresApprovalForSession, linkedPhoneReview == nil,
                   !NativeAgentApprovalMode.requiresScopedMutationReview(paths: inventory.entries.map(\.path)),
                   let checkpointStore, let reviewBridge = context.reviewBridge,
                   let chatID = reviewBridge.chatID, let turnID = reviewBridge.turnID {
                    savedDeletion = try? await host.saveDeleteCheckpoint(reviewID: candidate.id, authorization: fence,
                        store: checkpointStore, profileID: selection.profileID, chatID: chatID, turnID: turnID)
                }
                guard current() else { throw NativeRuntimeError.cancelled }
                let accepted: Bool
                if savedDeletion != nil {
                    accepted = true
                } else {
                    let timeout = Task { @MainActor [weak self] in
                        do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                        self?.cancelReview(id: candidate.id)
                    }
                    accepted = await withTaskCancellationHandler {
                        await withCheckedContinuation { continuation in
                            guard current() else { continuation.resume(returning: false); return }
                            reviewPublication = (candidate.id, fence)
                            approvalContinuation = continuation
                            pendingReview = candidate
                        }
                    } onCancel: {
                        Task { @MainActor [weak self] in self?.cancelReview(id: candidate.id) }
                    }
                    timeout.cancel()
                }
                guard current() else { throw NativeRuntimeError.cancelled }
                if !accepted {
                    await host.cancelPendingMutation(reviewID: candidate.id)
                    approvalOpen = false
                    try await context.endApproval()
                    return .init(success: false, output: "The delete was declined. Nothing was deleted.")
                }
                let lease = try leaseFor(selection, candidate)
                guard current() else {
                    lease.release()
                    throw NativeRuntimeError.cancelled
                }
                isApplying = true
                mutationStatus = "Deleting \(candidate.path)…"
                let committed = await host.commitMutationWithSettlement(reviewID: candidate.id, authorization: fence,
                                                                         savedDeletion: savedDeletion)
                lease.settle(committed.disposition)
                lease.release()
                isApplying = false
                offeredID = nil
                if case .noCommit = committed.disposition {} else { mutationDidSettle(selection.rootIdentity) }
                if committed.needsFreshDeleteReview, current() {
                    mutationStatus = "The files changed. Review the current contents before deleting."
                    continue
                }
                let result = committed.toolResult
                mutationStatus = result.success ? "Moved to Trash: \(candidate.path)" : result.output
                approvalOpen = false
                // A completed native deletion is still factual if Stop races
                // the approval-phase close and delivery to the model.
                try? await context.endApproval()
                return result
            }
            throw NativeRuntimeError.cancelled
        } catch {
            if let offeredID {
                cancelReview(id: offeredID)
                await host.cancelPendingMutation(reviewID: offeredID)
            }
            if approvalOpen { try? await context.endApproval() }
            return .init(success: false, output: (error as? LocalizedError)?.errorDescription ??
                "The delete was cancelled. Nothing was deleted.")
        }
    }

    private func performMutation(host: NativeAgentWorkspaceHost, call: NativeWorkspaceToolCall,
                                 context: NativeWorkspaceToolExecutionContext, epoch captured: UUID,
                                 isCurrent: @escaping @MainActor @Sendable () -> Bool) async -> NativeWorkspaceToolResult {
        guard reviewOperationID == nil, pendingReview == nil, pendingCommandReview == nil, pendingExternalActionReview == nil, !isApplying, allowsEditing, let selected = selection,
              let fence = context.publicationFence, let acquireMutationLease, isCurrent() else {
            return .init(success: false, output: "Reviewed file editing is unavailable or another edit is awaiting review.")
        }
        let operationID = UUID(); reviewOperationID = operationID
        let policyRevision = chatApprovalRevision
        let mode = approvalMode
        let allowOutside = allowsDirectFullAccess && allowsEditing
        defer { if reviewOperationID == operationID { reviewOperationID = nil } }
        var review: NativeAgentMutationReview?
        var approvalOpen = false
        do {
            let reviewDeadline = ContinuousClock.now.advanced(by: NativeRuntimeProtocolV3.maximumApprovalWait)
            let isActionCurrent: @MainActor () -> Bool = { [weak self] in
                guard let self else { return false }
                return self.epoch == captured && self.host === host && self.selection == selected &&
                    self.chatApprovalRevision == policyRevision && self.approvalMode == mode &&
                    isCurrent() && fence.authorize(grantID: host.grantID) && ContinuousClock.now < reviewDeadline
            }
            let paths = [call.arguments.path] + (call.arguments.destination.map { [$0] } ?? [])
            if linkedPhoneReview != nil, !allowOutside, paths.contains(where: { $0.hasPrefix("/") }) {
                return .init(success: false, output: "Linked phones can only edit relative paths inside the granted project.")
            }
            let reviewPaths = paths.map { path in path.hasPrefix("/") ? path : host.rootURL.appendingPathComponent(path).path }
            let outsideAuthority: NativeAgentOutsideMutationAuthority?
            if !allowOutside, paths.contains(where: { $0.hasPrefix("/") }) {
                let authority = try await host.makeOutsideMutationAuthority(for: call)
                guard !Task.isCancelled, isActionCurrent() else { throw NativeRuntimeError.cancelled }
                if !authority.requiredFolders.isEmpty {
                    if mode == .approveForMe && !requiresApprovalForSession && !authority.requiresHumanConsent {
                        try authority.acceptAutomatically()
                    } else {
                        try await context.beginApproval()
                        approvalOpen = true
                        for folder in authority.requiredFolders {
                            guard !Task.isCancelled, isActionCurrent() else { throw NativeRuntimeError.cancelled }
                            guard let chosen = await chooseOutsideEditFolder(folder, paths: reviewPaths,
                                operation: call.toolName, reason: authority.reason) else {
                                approvalOpen = false
                                try await context.endApproval()
                                return .init(success: false, output: "The outside-project edit was declined. No write was performed.")
                            }
                            guard !Task.isCancelled, isActionCurrent() else { throw NativeRuntimeError.cancelled }
                            try authority.acceptFolder(chosen)
                        }
                    }
                }
                outsideAuthority = authority
            } else { outsideAuthority = nil }
            let initial = try await host.prepareMutation(call, allowOutsidePaths: allowOutside || outsideAuthority != nil,
                                                         enforceProtectedPaths: !allowOutside, outsideAuthority: outsideAuthority)
            review = initial
            try Task.checkCancellation()
            guard isActionCurrent() else { throw NativeRuntimeError.cancelled }
            let contentEdit = initial.operation == .replaceFile || initial.operation == .createFile
            let required = mode == .askForApproval && outsideAuthority?.requiredFolders.isEmpty != false
            if !approvalOpen {
                try await context.beginApproval()
                approvalOpen = true
            }
            var rejection = false
            var approvedAtHunkReview = false
            if required, linkedPhoneReview == nil, initial.operation == .replaceFile,
               let plan = try await host.mutationHunkPlan(reviewID: initial.id), plan.hunks.count > 1 {
                let choice = await awaitHunkChoice(plan, for: initial, fence: fence, deadline: reviewDeadline, isCurrent: { [weak self] in
                    guard let self else { return false }
                    return self.epoch == captured && self.host === host && self.selection == selected &&
                        self.chatApprovalRevision == policyRevision && self.approvalMode == mode &&
                        isCurrent() && fence.authorize(grantID: host.grantID)
                })
                switch choice {
                case .selected(let ids):
                    review = try await host.selectMutationHunks(reviewID: initial.id, call: call, hunkIDs: ids)
                case .approved(let ids):
                    let exactText = try plan.selectedText(hunkIDs: ids)
                    let selected = try await host.selectMutationHunks(reviewID: initial.id, call: call, hunkIDs: ids)
                    guard selected.path == initial.path, selected.toolName == initial.toolName,
                          selected.callID == initial.callID, selected.grantID == initial.grantID,
                          selected.sourceIdentity == initial.sourceIdentity,
                          selected.oldText == initial.oldText,
                          selected.newText.utf8.elementsEqual(exactText.utf8) else {
                        throw NativeAgentMutationFailure.unavailable
                    }
                    review = selected
                    approvedAtHunkReview = true
                case .rejected: rejection = true
                case nil: throw NativeRuntimeError.cancelled
                }
            }
            guard let prepared = review, !Task.isCancelled, epoch == captured, self.host === host,
                  selection == selected, chatApprovalRevision == policyRevision, isCurrent(),
                  fence.authorize(grantID: host.grantID), ContinuousClock.now < reviewDeadline else {
                throw NativeRuntimeError.cancelled
            }
            let durableRequest: NativeChatToolReviewRequest?
            if context.reviewBridge != nil, required {
                let reviewMode: NativeAgentApprovalMode = contentEdit && mode == .approveForMe ? mode : .askForApproval
                durableRequest = try .init(id: prepared.id, selection: selected, sessionEpoch: captured,
                    action: .init(toolName: prepared.toolName, relativePath: prepared.path, destination: prepared.destination,
                        sourceIdentitySHA256: prepared.sourceIdentity.map { Data(SHA256.hash(data: $0.bytes)) },
                        oldContent: prepared.oldText.map { try .init(observedUTF8: $0) },
                        proposedContent: [.createFile, .replaceFile].contains(prepared.operation)
                            ? .init(observedUTF8: prepared.newText) : nil), approvalMode: reviewMode,
                    reason: reviewMode == .approveForMe ? .reviewedFileChanges : .approvalMode)
            } else { durableRequest = nil }
            let accepted: Bool
            var durableResult: DurableReviewResult?
            if !required {
                // Explicit native policy grants this already-admitted operation.
                // Keep balanced authorization bookkeeping for execution budgets,
                // but never publish or resolve a human-review continuation.
                accepted = true
            } else if let bridge = context.reviewBridge, let durableRequest {
                let result = await awaitDurableReview(call: call, request: durableRequest, bridge: bridge, fence: fence,
                    deadline: reviewDeadline, isCurrent: { [weak self] in
                        guard let self else { return false }
                        return self.epoch == captured && self.host === host && self.selection == selected &&
                            self.chatApprovalRevision == policyRevision && self.approvalMode == mode &&
                            isCurrent() && fence.authorize(grantID: host.grantID)
                    }, declineOnPrepare: rejection, autoApprove: approvedAtHunkReview,
                    present: { pendingReview = prepared })
                durableResult = result; accepted = result == .accepted
            } else if rejection {
                accepted = false
            } else if approvedAtHunkReview {
                accepted = true
            } else {
                accepted = await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        guard !Task.isCancelled, epoch == captured, chatApprovalRevision == policyRevision, isCurrent()
                        else { continuation.resume(returning: false); return }
                        reviewPublication = (prepared.id, fence)
                        approvalContinuation = continuation
                        pendingReview = prepared
                    }
                } onCancel: {
                    Task { @MainActor [weak self] in self?.cancelReview(id: prepared.id) }
                }
            }
            approvalOpen = false
            try await context.endApproval()
            if durableResult == nil { try Task.checkCancellation() }
            guard accepted else {
                await host.cancelPendingMutation(reviewID: prepared.id)
                if let durableResult, durableResult != .declined {
                    return .init(success: false, output: durableResult.refusalReason + " No write was performed.")
                }
                return .init(success: false, output: "The project change was declined. No write was performed.")
            }
            try Task.checkCancellation()
            guard epoch == captured, chatApprovalRevision == policyRevision,
                  self.host === host, selection == selected, isCurrent(),
                  durableRequest == nil || ContinuousClock.now < reviewDeadline,
                  fence.authorize(grantID: host.grantID) else { throw NativeRuntimeError.cancelled }
            // The lease prevents source-editor admission, source saves, project
            // switches and window close through the actual commit settlement.
            let lease = try acquireMutationLease(selected, prepared)
            isApplying = true; mutationStatus = "Applying \(prepared.path)…"
            var changed = false
            defer {
                lease.release(); isApplying = false
                if changed { mutationDidSettle(selected.rootIdentity) }
            }
            let committed = await host.commitMutationWithSettlement(reviewID: prepared.id, authorization: fence,
                checkpointStore: checkpointStore, profileID: selected.profileID,
                chatID: context.reviewBridge?.chatID?.uuidString, turnID: context.reviewBridge?.turnID)
            lease.settle(committed.disposition)
            if case .noCommit = committed.disposition {} else { changed = true }
            let result = committed.toolResult
            // Keep a native status even if cancellation prevents model delivery.
            if result.success {
                switch prepared.operation {
                case .createFile, .replaceFile:
                    mutationStatus = prepared.selectedHunkCount.map { "Applied \($0) selected changes: \(prepared.path)" }
                        ?? "Saved and verified: \(prepared.path)"
                case .createDirectory: mutationStatus = "Folder created and verified: \(prepared.path)"
                case .moveFile: mutationStatus = "Moved and verified: \(prepared.destination ?? prepared.path)"
                case .trashPath: mutationStatus = "Moved to Trash: \(prepared.path)"
                }
            } else {
                mutationStatus = "\(prepared.path): \(result.output)"
            }
            return result
        } catch let protection as NativeAgentProtectedPathFailure {
            if approvalOpen { try? await context.endApproval() }
            if let review { cancelReview(id: review.id); await host.cancelPendingMutation(reviewID: review.id) }
            return .init(success: false, output: NativeAgentOutsideWorkspace.failureMessage(for: protection, defaultMessage: protection.localizedDescription))
        } catch {
            if approvalOpen { try? await context.endApproval() }
            if let review { cancelReview(id: review.id); await host.cancelPendingMutation(reviewID: review.id) }
            return .init(success: false, output: (error as? LocalizedError)?.errorDescription ?? "The file change could not proceed. No commit was started.")
        }
    }
}
