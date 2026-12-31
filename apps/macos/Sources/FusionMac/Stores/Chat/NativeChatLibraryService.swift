import CryptoKit
import Foundation
import FusionCore
import Observation

struct NativeChatRunOwner: Equatable, Hashable, Sendable {
    let paneID: UUID
    let threadID: UUID
    let selectionGeneration: UInt64
    let requestID: String
}

/// An immutable summary input captured by one library before inference. This is
/// not a tool grant; callers still bind their pane/configuration/continuation.
struct NativeChatSummarySource: Equatable, Sendable {
    let thread: NativeChatThreadRecord
    fileprivate let sourceBytes: Data
    fileprivate let libraryID: UUID
    fileprivate let lifecycleID: UUID
}

struct NativeChatResponseDeltaAdmission: Equatable, Sendable {
    let content: String
    let isTruncated: Bool
}

struct NativeChatRunContext: Equatable, Sendable {
    let owner: NativeChatRunOwner
    let runningExecution: NativeChatExecutionRecord
    let userMessage: NativeChatMessageRecord?
    let assistantMessageID: UUID
    var linkedPhoneOrigin: NativeLinkedPhoneOrigin?
}

/// The exact ordinary send captured before runtime reservation. Only its
/// originating library can consume it, and consumption is single-use.
@MainActor
final class NativeChatPendingBeginExecution {
    let context: NativeChatRunContext
    let userMessage: NativeChatMessageRecord
    let syncAttachments: [NativeChatSyncAttachment]?
    fileprivate let route: NativeAgentRunHistoryRow.Route
    fileprivate let thread: NativeChatThreadRecord
    fileprivate let threadRevision: UInt64
    fileprivate let generation: UInt64
    fileprivate let libraryID: UUID
    fileprivate let lifecycleID: UUID
    fileprivate var consumed = false

    fileprivate init(context: NativeChatRunContext, userMessage: NativeChatMessageRecord,
                     syncAttachments: [NativeChatSyncAttachment]?,
                     route: NativeAgentRunHistoryRow.Route,
                     thread: NativeChatThreadRecord, threadRevision: UInt64,
                     generation: UInt64, libraryID: UUID, lifecycleID: UUID) {
        self.context = context; self.userMessage = userMessage; self.syncAttachments = syncAttachments
        self.route = route; self.thread = thread; self.threadRevision = threadRevision
        self.generation = generation; self.libraryID = libraryID
        self.lifecycleID = lifecycleID
    }
}

struct NativeChatBranchOperationOwner: Equatable, Hashable, Sendable {
    let operationID: UUID
    let paneID: UUID
    let sourceThreadID: UUID
    let selectionGeneration: UInt64
    let confirmationID: UUID
}

struct NativeChatDeleteConfirmation: Identifiable, Equatable, Sendable {
    let id: UUID
    let threadID: UUID
    let threadRevision: UInt64
    let title: String
}

struct NativeChatBranchConfirmation: Identifiable, Equatable, Sendable {
    let id: UUID
    let kind: NativeChatThreadLineageKind
    let sourceThreadID: UUID
    let sourceThreadRevision: UInt64
    let targetMessageID: UUID
    let targetMessageContent: String
    let targetMessageCreatedAtMilliseconds: Int64
    var historicalRetry = false
}

enum NativeChatLibraryServiceError: Error, Equatable, LocalizedError, Sendable {
    case notReady, shuttingDown, threadNotFound, threadBusy, staleSelection, staleConfirmation
    case staleBranchConfirmation, branchAlreadyContinued, inconsistentSnapshot, terminalPersistenceFailed
    case blockedBeforeAdmission, unresolvedRecovery(UUID), readOnly(String)
    case runtimeCleanupPending, runtimeCleanupUnknown
    case searchQueryTooLong

    var errorDescription: String? {
        switch self {
        case .notReady: "The local chat library is still loading."
        case .shuttingDown: "Fusion is closing and cannot start more chat work."
        case .threadNotFound: "That conversation no longer exists."
        case .threadBusy: "That conversation is already responding in another Chat pane."
        case .staleSelection: "The selected conversation changed. Review it and try again."
        case .staleConfirmation: "That conversation changed after the delete confirmation opened. Review it and try again."
        case .staleBranchConfirmation: "That conversation changed after the branch action opened. Review it and try again."
        case .branchAlreadyContinued: "That branch already continued, so Fusion did not send the prompt again. Open it from Recent Chats."
        case .inconsistentSnapshot: "The local chat library returned an inconsistent saved snapshot. Its current data was preserved."
        case .terminalPersistenceFailed:
            "Fusion could not durably finish the model response. The conversation remains locked to prevent data loss."
        case .blockedBeforeAdmission:
            "An earlier chat save needs recovery. This change has not been written."
        case .unresolvedRecovery:
            "Fusion is retaining an unfinished chat save. Retry recovery before making more changes."
        case .runtimeCleanupPending: "Fusion is waiting for this conversation’s processes and tools to finish. Try again shortly."
        case .runtimeCleanupUnknown: "Fusion could not verify that this conversation’s processes and tools stopped. Its ownership remains retained."
        case .searchQueryTooLong: "Search text is too long. Use 1,024 UTF-8 bytes or fewer."
        case .readOnly(let reason): reason
        }
    }
}

/// Lets the task that saves skill records pass the wait it imposes on other tool records.
private enum NativeSkillRecording { @TaskLocal static var isActive = false }

/// Process-wide durable chat authority. Pane-local drafts stay in the pane;
/// funded response buffers and their retention work stay in this service.
/// Every provider execution lifecycle crosses this
/// boundary before it can affect durable or presented conversation state.
@MainActor
@Observable
final class NativeChatLibraryService {
    enum State: Equatable {
        case loading
        case ready
        case failed(String)
        case shuttingDown
    }

    private(set) var state: State = .loading
    private(set) var threads: [NativeChatThreadRecord] = []
    private(set) var generation: UInt64 = 0
    private(set) var branchAdmissionRevision: UInt64 = 0
    private(set) var contextMemoryUnavailable = false
    @ObservationIgnored private let contextLibraryID = UUID()
    @ObservationIgnored private var contextLifecycleID = UUID()
    @ObservationIgnored private var summarySourceRecoveryCount = 0
    private(set) var isStoppingAgentRuns = false
    private(set) var isRecovering = false
    private(set) var isWriteRecoveryRequired = false
    let ownerID: LocalProfileID
    @ObservationIgnored var onCompletedReply: ((LocalProfileID, UUID, String) -> Void)?
    var modelUsage: NativeModelUsageStore?
    var agentRunHistory: NativeAgentRunHistoryLedger?
    var extensions: NativeExtensionsStore?
    /// Skills picked for the next message of a chat, kept while Fusion is open.
    var skillPicks: [UUID: [NativeSkillPick]] = [:]
    /// What a sent message was given, for a Retry after a failure that left no record.
    @ObservationIgnored var sentSkillPicks: [UUID: [NativeSkillPick]] = [:]

    @ObservationIgnored private let profile: any NativeDeviceProfileProviding
    @ObservationIgnored private let storage: any NativeChatThreadStoring
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let uuid: @Sendable () -> UUID
    @ObservationIgnored private var document: NativeChatLibraryDocument?
    @ObservationIgnored private var panes: [ObjectIdentifier: WeakChatPane] = [:]
    private final class WeakWorkspace {
        weak var value: WorkspaceStore?
        init(_ value: WorkspaceStore) { self.value = value }
    }
    @ObservationIgnored private var emptyChatWorkspaces: [ObjectIdentifier: WeakWorkspace] = [:]
    private var backgroundRuns: [NativeChatRunOwner: NativeChatPaneStore] = [:]
    private var backgroundSendPreparations: [UUID: NativeChatPaneStore] = [:]
    @ObservationIgnored private var activeRuns: [UUID: NativeChatRunOwner] = [:]
    @ObservationIgnored private var runContexts: [NativeChatRunOwner: NativeChatRunContext] = [:]
    @ObservationIgnored private var runTasks: [NativeChatRunOwner: Task<Void, Never>] = [:]
    @ObservationIgnored private var runJoinTasks: [NativeChatRunOwner: Task<Void, Never>] = [:]
    @ObservationIgnored private var runtimeCleanups: [NativeChatRunOwner: RuntimeCleanupEntry] = [:]
    @ObservationIgnored private var adoptedStandaloneRuntimeRuns: [ObjectIdentifier: NativeStandaloneRuntimeRun] = [:]

    private final class RuntimeCleanupEntry {
        enum Producer: Equatable { case reserved, attached, joined, sealed }
        let prepared: NativePreparedRuntimeRun
        var producer: Producer = .reserved
        var cancellationRequested = false
        var state: NativeRuntimeCleanupState = .pending
        var acknowledgmentPending = false
        var watcher: Task<Void, Never>?
        // Pending/unknown ownership survives losing every pane/window reference.
        var retainedLibrary: NativeChatLibraryService?
        init(_ prepared: NativePreparedRuntimeRun, library: NativeChatLibraryService) {
            self.prepared = prepared; retainedLibrary = library
        }
    }

    @ObservationIgnored private var provenUnpersistedRuns: Set<NativeChatRunOwner> = []
    @ObservationIgnored private var unresolvedStartOwners: Set<NativeChatRunOwner> = []
    @ObservationIgnored private var finalizations: [NativeChatRunOwner: FinalizationEntry] = [:]
    @ObservationIgnored private var retainedTerminals: [NativeChatRunOwner: RetainedTerminal] = [:]
    @ObservationIgnored private var frozenTerminalOwners: Set<NativeChatRunOwner> = []
    @ObservationIgnored private var userStoppedOwners: Set<NativeChatRunOwner> = []
    @ObservationIgnored private var shutdownInterruptedOwners: Set<NativeChatRunOwner> = []
    @ObservationIgnored private var deletingThreads: Set<UUID> = []
    @ObservationIgnored private var branchConfirmations: [UUID: NativeChatBranchConfirmation] = [:]
    @ObservationIgnored private var pendingBranchOperations: [NativeChatBranchOperationOwner: Task<Void, Never>] = [:]
    @ObservationIgnored private var storageOperationCount = 0
    @ObservationIgnored private var storageDrainWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var ordinaryMutationAdmissions: Set<UUID> = []
    @ObservationIgnored private var ordinaryMutationDrainWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var lifecycleOperationCount = 0
    @ObservationIgnored private var lifecycleDrainWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var shutdownInvalidationTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var shutdownThawTask: Task<Void, Never>?
    private var archiveReadLifecycleID = UUID()
    var archiveHistoryReadRevision: UUID { archiveReadLifecycleID }
    @ObservationIgnored private var shutdownID: UUID?
    @ObservationIgnored private var cancelledShutdownID: UUID?
    @ObservationIgnored private var recoveryPending: RecoveryOperation?
    @ObservationIgnored private var runPublicationFences: [NativeChatRunOwner: NativeWorkspacePublicationFence] = [:]
    @ObservationIgnored private var retainedCompletions: [NativeChatRunOwner: RecoveryOperation] = [:]
    @ObservationIgnored private var recoveryLoadTask: Task<Void, Never>?
    @ObservationIgnored private var terminalPreparationTasks: [NativeChatRunOwner: Task<NativeChatThreadRecord, Error>] = [:]
    @ObservationIgnored private var responseClosedOwners: Set<NativeChatRunOwner> = []
    @ObservationIgnored private var skillRecordings: [NativeChatRunOwner: (UUID, Task<Void, Never>)] = [:]
    @ObservationIgnored private var toolHistoryOperations: [NativeChatRunOwner: RecoveryOperation] = [:]
    @ObservationIgnored private var browserRendererObservations: [NativeChatRunOwner: (UUID, Task<Void, Never>)] = [:]
    @ObservationIgnored private var toolPublications: [NativeChatRunOwner: NativeChatToolPublicationEvidence] = [:]
    @ObservationIgnored private var responseSessions: [NativeChatRunOwner: ResponseSession] = [:]
    @ObservationIgnored private var deleteProofs: [UUID: DeleteProof] = [:]
    @ObservationIgnored private var recoveryRetryTask: Task<Void, Never>?

    init(ownerID: LocalProfileID, profile: any NativeDeviceProfileProviding,
         storage: any NativeChatThreadStoring,
         sidebarOrder: NativeSidebarOrderStore? = nil,
         now: @escaping @Sendable () -> Date = { Date() },
         uuid: @escaping @Sendable () -> UUID = { UUID() }) {
        self.ownerID = ownerID; self.profile = profile; self.storage = storage
        self.sidebarOrder = sidebarOrder ?? NativeSidebarOrderStore()
        self.now = now; self.uuid = uuid
    }

    let sidebarOrder: NativeSidebarOrderStore

    private var folderStorage: NativeChatFolderThreadStorage? { storage as? NativeChatFolderThreadStorage }

    var usesFolderStorage: Bool { folderStorage != nil }
    var chatSyncStorage: NativeChatFolderThreadStorage? { folderStorage }
    private(set) var deletesChatsToTrash = false

    func refreshChatDeletionPolicy() async {
        deletesChatsToTrash = usesFolderStorage
    }

    func localTrash() async throws -> [NativeLocalChatTrashEntry] {
        _ = try readyDocument()
        guard let folderStorage else { throw NativeChatLibraryServiceError.notReady }
        storageOperationCount += 1
        defer { finishStorageOperation() }
        let entries = try await folderStorage.localTrash()
        guard state == .ready else { throw NativeChatLibraryServiceError.shuttingDown }
        return entries
    }

    func restoreLocalTrash(_ entry: NativeLocalChatTrashEntry) async throws {
        _ = try readyDocument()
        guard let folderStorage else { throw NativeChatLibraryServiceError.notReady }
        let at = now()
        guard entry.canRestore(at: at) else { throw NativeChatLibraryServiceError.staleSelection }
        let admission = try admitOrdinaryMutation()
        defer { finishOrdinaryMutation(admission) }
        try Task.checkCancellation()
        storageOperationCount += 1
        defer { finishStorageOperation() }
        try await folderStorage.restoreLocalTrash(entry, now: at)
        _ = try publishCommitted(try await trackedStorageLoad())
    }

    func emptyLocalTrash(_ entries: [NativeLocalChatTrashEntry]) async throws {
        _ = try readyDocument()
        guard let folderStorage else { throw NativeChatLibraryServiceError.notReady }
        let admission = try admitOrdinaryMutation()
        defer { finishOrdinaryMutation(admission) }
        try Task.checkCancellation()
        storageOperationCount += 1
        defer { finishStorageOperation() }
        try await folderStorage.emptyLocalTrash(entries)
        for entry in entries { await forgetDeletedChatCitations(entry.id) }
    }

    var isIdleForChatSync: Bool { state == .ready && activeRuns.isEmpty && storageOperationCount == 0 && !isWriteRecoveryRequired }

    func refreshAfterChatSync(excludingUnreadable: Set<UUID> = []) async throws {
        guard state == .ready else { return }
        let snapshot = try await trackedStorageLoad(excludingUnreadable: excludingUnreadable)
        _ = try publishCommitted(snapshot)
    }
    private var folderMessageCounts: [UUID: Int] = [:]
    private(set) var pinnedChatIDs: Set<UUID> = []
    private(set) var archivedChatIDs: Set<UUID> = []
    @ObservationIgnored private var listFlagChanges: Set<UUID> = []

    func setListFlag(threadID: UUID, revision: UInt64, flag: NativeChatListFlag, value: Bool) async throws {
        guard let folderStorage, canChangeListFlags(threadID: threadID),
              thread(id: threadID)?.revision == revision else { throw NativeChatLibraryServiceError.staleSelection }
        let admission = try admitOrdinaryMutation()
        listFlagChanges.insert(threadID)
        noteBranchAdmissionChange()
        defer {
            listFlagChanges.remove(threadID)
            noteBranchAdmissionChange()
            finishOrdinaryMutation(admission)
        }
        let snapshot = try await folderStorage.setListFlag(threadID: threadID, revision: revision, flag: flag, value: value)
        switch flag {
        case .pinned: if value { pinnedChatIDs.insert(threadID) } else { pinnedChatIDs.remove(threadID) }
        case .archived: if value { archivedChatIDs.insert(threadID) } else { archivedChatIDs.remove(threadID) }
        }
        _ = try publishCommitted(snapshot)
    }

    func folderMessageCount(threadID: UUID) -> Int? { folderMessageCounts[threadID] }
    private var folderCheckpoints: [UUID: [NativeChatContextCheckpoint]] = [:]
    private(set) var folderRollingCheckpoints: [UUID: NativeChatFolderRollingCheckpoint] = [:]
    @ObservationIgnored private var folderMutationSequence: UInt64 = 0

    func folderThreadNearCapacity(_ threadID: UUID?) -> Bool {
        guard let threadID else { return false }
        return (folderMessageCounts[threadID] ?? 0) >= 90_000
    }

    func hydrateFolderThread(_ threadID: UUID) async throws {
        guard let folderStorage else { return }
        guard state == .ready else { throw NativeChatLibraryServiceError.notReady }
        storageOperationCount += 1
        defer { finishStorageOperation() }
        let hydrated = try await folderStorage.hydrate(threadID)
        let counts = await folderStorage.messageCounts()
        try Task.checkCancellation()
        guard state == .ready else { throw NativeChatLibraryServiceError.shuttingDown }
        folderMessageCounts = counts
        _ = try publishCommitted(hydrated)
        do {
            let checkpoints = try await folderStorage.checkpoints(threadID: threadID)
            let rolling = try await folderStorage.rollingCheckpoint(threadID: threadID)
            if !Task.isCancelled, state == .ready, self.thread(id: threadID) != nil {
                folderCheckpoints[threadID] = checkpoints
                folderRollingCheckpoints[threadID] = rolling
            }
        } catch {
            if !Task.isCancelled, state == .ready { contextMemoryUnavailable = true }
        }
    }

    func captureFolderContext(threadID: UUID, expectedRevision: UInt64, maximumMessages: Int,
                              maximumUTF8Bytes: Int, readOnly: Bool = false) async throws -> NativeChatFolderContextCapture {
        guard let folderStorage, canStartRun(threadID: threadID),
              thread(id: threadID)?.revision == expectedRevision else {
            throw NativeChatLibraryServiceError.staleSelection
        }
        let lifecycle = contextLifecycleID
        storageOperationCount += 1
        defer { finishStorageOperation() }
        let capture = try await folderStorage.captureContext(threadID: threadID, expectedRevision: expectedRevision,
            maximumMessages: maximumMessages, maximumUTF8Bytes: maximumUTF8Bytes, readOnly: readOnly)
        try Task.checkCancellation()
        guard contextLifecycleID == lifecycle, canStartRun(threadID: threadID),
              thread(id: threadID)?.revision == expectedRevision, capture.ownerID == ownerID else {
            throw NativeChatLibraryServiceError.staleSelection
        }
        if !readOnly { folderRollingCheckpoints[threadID] = capture.priorCheckpoint }
        return capture
    }

    func commitFolderContext(_ capture: NativeChatFolderContextCapture, summary: String,
                             createdAtMilliseconds: Int64) async throws {
        try Task.checkCancellation()
        guard let folderStorage, capture.ownerID == ownerID, canStartRun(threadID: capture.threadID),
              thread(id: capture.threadID)?.revision == capture.sourceThreadRevision else {
            throw NativeChatLibraryServiceError.staleSelection
        }
        let lifecycle = contextLifecycleID
        storageOperationCount += 1
        defer { finishStorageOperation() }
        let checkpoint = try await folderStorage.commitContext(capture: capture, summary: summary,
            createdAtMilliseconds: createdAtMilliseconds)
        guard contextLifecycleID == lifecycle, canStartRun(threadID: capture.threadID),
              thread(id: capture.threadID)?.revision == capture.sourceThreadRevision else {
            throw NativeChatLibraryServiceError.staleSelection
        }
        folderRollingCheckpoints[capture.threadID] = checkpoint
    }

    var supportsResponseCheckpoints: Bool { usesFolderStorage }
    var supportsToolHistory: Bool { supportsResponseCheckpoints }
    var supportsReadOnlyArchivePaging: Bool { state == .ready && usesFolderStorage }

    func hasEarlierArchivedHistory(threadID: UUID) -> Bool {
        guard state == .ready, let thread = thread(id: threadID) else { return false }
        return (folderMessageCounts[threadID] ?? 0) > thread.messages.count
    }

    var isReady: Bool { state == .ready }
    var canMutate: Bool { isReady && !isRecovering && !isWriteRecoveryRequired && !isStoppingAgentRuns }
    var recoveryReason: String? {
        isWriteRecoveryRequired
            ? "A chat change could not be confirmed. Your history is preserved. Try again to resolve the pending save."
            : nil
    }
    var recentThreads: [NativeChatThreadRecord] {
        threads.sorted {
            if $0.updatedAtMilliseconds != $1.updatedAtMilliseconds {
                return $0.updatedAtMilliseconds > $1.updatedAtMilliseconds
            }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    func load() async {
        if let task = recoveryRetryTask { await task.value; return }
        if let task = recoveryLoadTask { await task.value; return }
        isRecovering = true
        let task = Task { [self] in
            defer {
                recoveryLoadTask = nil
                isRecovering = false
                thawCancelledShutdownIfSettled()
            }
            await refreshLocalCitations()
            await loadBody()
        }
        recoveryLoadTask = task
        await task.value
    }

    /// Retry only retained storage work. Startup reconciliation is separate from
    /// a normal run's pending write: scanning live runs would interrupt them.
    func retryRecovery() async {
        if let task = recoveryRetryTask { await task.value; return }
        guard state == .ready || (state == .shuttingDown && cancelledShutdownID == shutdownID && shutdownID != nil),
              recoveryReason != nil else { return }
        let cancelledQuit = cancelledShutdownID
        let affected = Set(retainedTerminals.keys).union(retainedCompletions.keys)
            .union(responseSessions.compactMap { $0.value.failed ? $0.key : nil })
            .union(unresolvedStartOwners)
            .union(recoveryPending.map { [$0.purpose.runOwner] } ?? [])
            .union(state == .shuttingDown ? Array(activeRuns.values) : [])
        invalidateContextSources()
        isRecovering = true
        let task = Task { [self] in
            defer {
                recoveryRetryTask = nil
                isRecovering = false
                thawCancelledShutdownIfSettled()
            }
            guard await recoverPendingWrites() else { return }
            for owner in affected where isCurrent(owner) {
                // Do not join or cancel unrelated/live provider work. Its owner
                // retains the ordinary finalization/cleanup responsibility.
                if runTasks[owner] != nil || finalizations[owner] != nil { continue }
                do {
                    if retainedTerminals[owner] != nil {
                        _ = try await retryRetainedTerminal(owner: owner).value
                    } else if requiresTerminalization(owner), retainedCompletions[owner] == nil {
                        _ = try await terminalizeExecution(owner: owner, status: .cancelled)
                    }
                    releaseRun(owner)
                } catch { isWriteRecoveryRequired = true; return }
            }
        }
        recoveryRetryTask = task
        await task.value
        if let cancelledQuit, state == .shuttingDown, shutdownID == cancelledQuit,
           cancelledShutdownID == cancelledQuit { cancelShutdown(attemptID: cancelledQuit) }
    }

    private func loadBody() async {
        switch state {
        case .loading, .failed: state = .loading
        case .ready, .shuttingDown: return
        }
        invalidateContextSources()
        do {
            var loaded = try await trackedStorageLoad()
            let reconciliationTime = try NativeChatMessageRecord.milliseconds(now())
            let abandoned = loaded.threads.flatMap { thread in
                thread.executions.filter { $0.status == .running }.map { (thread.id, $0) }
            }
            for (threadID, running) in abandoned {
                guard let thread = loaded.threads.first(where: { $0.id == threadID }),
                      let currentRunning = thread.executions.first(where: {
                          $0.executionID == running.executionID && $0.status == .running
                      }) else { continue }
                let completedAt = max(reconciliationTime, currentRunning.startedAtMilliseconds)
                let interrupted = try currentRunning.transitioning(
                    status: .interrupted,
                    completedAtMilliseconds: completedAt,
                    failureCode: .appRestart
                )
                let mutation = NativeChatStorageMutation.interruptExecution(
                    threadID: threadID,
                    expectedThreadRevision: thread.revision,
                    expectedRunning: currentRunning,
                    interruptedExecution: interrupted,
                    updatedAt: Date(timeIntervalSince1970: Double(completedAt) / 1_000),
                    expectedGeneration: loaded.generation
                )
                let mutationID = try await mintMutationID()
                loaded = try await performStorageMutation(mutation, mutationID: mutationID).document
            }
            if !abandoned.isEmpty {
                loaded = try await trackedStorageLoad()
                guard !loaded.threads.contains(where: { thread in
                    thread.executions.contains(where: { $0.status == .running })
                }) else { throw NativeChatLibraryServiceError.inconsistentSnapshot }
            }
            await refreshChatDeletionPolicy()
            publish(loaded)
            if state != .shuttingDown { state = .ready }
        } catch {
            if state != .shuttingDown { state = .failed(Self.message(error)) }
        }
    }

    func contextCheckpoints(for threadID: UUID) -> [NativeChatContextCheckpoint] {
        guard canMutate, thread(id: threadID) != nil else { return [] }
        return folderCheckpoints[threadID] ?? []
    }

    /// Read one validated logical-history page without blocking MainActor.
    /// A result is delivered only if the same enrolled source, presentation,
    /// and service lifecycle are still current after the blocking read returns.
    func readOnlyArchivePage(
        threadID: UUID,
        before cursor: NativeChatLogicalHistoryPageCursor?
    ) async throws -> NativeChatLogicalHistoryPage {
        guard state == .ready else {
            throw state == .shuttingDown ? NativeChatLibraryServiceError.shuttingDown : .notReady
        }
        guard let folderStorage else { throw NativeChatLibraryServiceError.notReady }
        guard let thread = thread(id: threadID) else { throw NativeChatLibraryError.threadNotFound }
        let source = archiveReadLifecycleID
        if let cursor {
            let point = cursor.folderPosition
            guard point.library == source, point.threadID == threadID,
                  point.revision == thread.revision else { throw NativeChatLibraryServiceError.staleSelection }
        }
        let (chunk, next) = try await folderStorage.logicalPage(threadID: threadID,
            before: cursor?.folderPosition.before)
        try Task.checkCancellation()
        guard state == .ready, self.thread(id: threadID)?.revision == thread.revision,
              archiveReadLifecycleID == source else { throw NativeChatLibraryServiceError.staleSelection }
        return .init(chunk: chunk, earlier: next.map {
            NativeChatLogicalHistoryPageCursor(folder: .init(library: source,
                threadID: threadID, revision: thread.revision, before: $0))
        }, hasNewerMessages: cursor != nil)
    }

    func linkedHistoryVersion(threadID: UUID) -> NativeLinkedHistoryMessage.Version? {
        guard state == .ready, folderStorage != nil, !deletingThreads.contains(threadID), !archivedChatIDs.contains(threadID),
              let thread = thread(id: threadID) else { return nil }
        return .init(lifecycle: archiveReadLifecycleID, revision: thread.revision)
    }

    func linkedHistoryPage(threadID: UUID, version: NativeLinkedHistoryMessage.Version,
                           before: NativeChatLogicalHistoryPageCursor?) async throws -> NativeChatLogicalHistoryPage {
        guard let folderStorage, linkedHistoryVersion(threadID: threadID) == version,
              before.map({ $0.folderPosition.library == version.lifecycle && $0.folderPosition.revision == version.revision
                  && $0.folderPosition.threadID == threadID }) ?? true else {
            throw NativeChatLibraryServiceError.staleSelection
        }
        let (chunk, next, phoneOrigins) = try await folderStorage.linkedHistoryPage(threadID: threadID, revision: version.revision,
                                                                      before: before?.folderPosition.before)
        try Task.checkCancellation()
        guard linkedHistoryVersion(threadID: threadID) == version else { throw NativeChatLibraryServiceError.staleSelection }
        return .init(chunk: chunk, earlier: next.map {
            .init(folder: .init(library: version.lifecycle, threadID: threadID, revision: version.revision, before: $0))
        }, hasNewerMessages: before != nil, phoneOrigins: phoneOrigins)
    }

    /// Capture before preparing inference. No-op load calls preserve this source;
    /// admitted recovery/reload or shutdown invalidates it even if bytes return equal.
    func captureSummarySource(threadID: UUID) throws -> NativeChatSummarySource {
        guard canMutate, summarySourceRecoveryCount == 0, usesFolderStorage else {
            throw NativeChatLibraryServiceError.notReady
        }
        guard let thread = thread(id: threadID) else { throw NativeChatLibraryServiceError.threadNotFound }
        guard canStartRun(threadID: threadID), !thread.executions.contains(where: { $0.status == .running }) else {
            throw NativeChatLibraryServiceError.threadBusy
        }
        return NativeChatSummarySource(thread: thread,
            sourceBytes: try Self.summarySourceBytes(thread),
            libraryID: contextLibraryID, lifecycleID: contextLifecycleID)
    }

    func isCurrentSummarySource(_ source: NativeChatSummarySource) -> Bool {
        guard canMutate, summarySourceRecoveryCount == 0,
              source.libraryID == contextLibraryID, source.lifecycleID == contextLifecycleID,
              !deletingThreads.contains(source.thread.id), let current = thread(id: source.thread.id) else { return false }
        return (try? Self.summarySourceBytes(current)) == source.sourceBytes
    }

    /// Generated summaries use exact source semantics, including drafts, executions
    /// and inherited context. The writer repeats this comparison under its storage
    /// lock before replacement. Old append-compatible callers remain explicit below.
    func recordContextCheckpoint(_ checkpoint: NativeChatContextCheckpoint,
                                 source: NativeChatSummarySource) async throws {
        guard let folderStorage else { throw NativeChatLibraryServiceError.notReady }
        guard isCurrentSummarySource(source), checkpoint.threadID == source.thread.id,
              checkpoint.sourceThreadRevision == source.thread.revision,
              try NativeChatContextCheckpoint.digest(thread: source.thread,
                throughMessageID: checkpoint.throughMessageID) == checkpoint.sourceDigest else {
            throw NativeChatLibraryServiceError.staleSelection
        }
        storageOperationCount += 1
        defer { finishStorageOperation() }
        let saved = try await folderStorage.record(checkpoint)
        try Task.checkCancellation()
        guard isCurrentSummarySource(source) else { throw NativeChatLibraryServiceError.staleSelection }
        folderCheckpoints[checkpoint.threadID] = saved
    }

    private static func summarySourceBytes(_ thread: NativeChatThreadRecord) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(thread)
    }

    private func invalidateContextSources() { contextLifecycleID = UUID() }

    func thread(id: UUID) -> NativeChatThreadRecord? { threads.first { $0.id == id } }

    func search(_ query: String) -> [NativeChatThreadRecord] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return recentThreads }
        return recentThreads.filter {
            $0.title.localizedCaseInsensitiveContains(term) ||
            $0.messages.contains(where: { $0.content.localizedCaseInsensitiveContains(term) })
        }
    }

    /// Searches one thread through the same storage-admitted pages used by the
    /// transcript. No match is returned from descriptor metadata or a stale source.
    func archivedHistoryContains(threadID: UUID, query: String) async throws -> Bool {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return false }
        guard term.utf8.count <= 1_024 else { throw NativeChatLibraryServiceError.searchQueryTooLong }
        guard state == .ready, thread(id: threadID) != nil else {
            throw NativeChatLibraryServiceError.threadNotFound
        }
        guard hasEarlierArchivedHistory(threadID: threadID) else { return false }
        let sourceGeneration = generation
        let lifecycle = archiveReadLifecycleID
        var cursor: NativeChatLogicalHistoryPageCursor?
        while true {
            try Task.checkCancellation()
            guard generation == sourceGeneration, archiveReadLifecycleID == lifecycle else {
                throw NativeChatLibraryServiceError.staleSelection
            }
            let page = try await readOnlyArchivePage(threadID: threadID, before: cursor)
            try Task.checkCancellation()
            guard generation == sourceGeneration, archiveReadLifecycleID == lifecycle else {
                throw NativeChatLibraryServiceError.staleSelection
            }
            if page.chunk.messages.contains(where: { $0.content.localizedCaseInsensitiveContains(term) }) {
                return true
            }
            cursor = page.earlier
            if cursor == nil { return false }
        }
    }

    func attach(_ pane: NativeChatPaneStore) {
        panes[ObjectIdentifier(pane)] = WeakChatPane(pane)
        prunePanes()
        noteBranchAdmissionChange()
    }

    func detach(_ pane: NativeChatPaneStore) {
        panes.removeValue(forKey: ObjectIdentifier(pane))
        noteBranchAdmissionChange()
    }

    func retainBackgroundRun(_ pane: NativeChatPaneStore, owner: NativeChatRunOwner) {
        guard isCurrent(owner) else { return }
        backgroundRuns[owner] = pane
    }

    func retainBackgroundSendPreparation(_ pane: NativeChatPaneStore, threadID: UUID) {
        backgroundSendPreparations[threadID] = pane
    }

    func releaseBackgroundSendPreparation(_ pane: NativeChatPaneStore, threadID: UUID) {
        guard backgroundSendPreparations[threadID] === pane else { return }
        backgroundSendPreparations[threadID] = nil
    }

    func sendPreparationPresentation(threadID: UUID) -> NativeChatPaneStore? {
        backgroundSendPreparations[threadID] ?? panes.values.lazy.compactMap(\.value).first {
            $0.selectedThreadID == threadID && $0.isPreparingChatSend
        }
    }

    func runPresentation(threadID: UUID) -> NativeChatPaneStore? {
        _ = branchAdmissionRevision
        if let preparation = sendPreparationPresentation(threadID: threadID),
           preparation.selectedThreadID == threadID { return preparation }
        guard let owner = activeRuns[threadID], let pane = producerPane(for: owner),
              pane.selectedThreadID == owner.threadID,
              pane.selectionGeneration == owner.selectionGeneration else { return nil }
        return pane
    }

    /// Current producers include retained presentations after chat navigation.
    var activeRunPresentations: [NativeChatPaneStore] {
        _ = branchAdmissionRevision
        return activeRuns.values.compactMap { producerPane(for: $0) } + Array(backgroundSendPreparations.values)
    }

    func hasRunningResponse(threadID: UUID) -> Bool {
        let presentation = runPresentation(threadID: threadID)
        return presentation?.isPreparingChatSend == true || presentation?.isRunning == true ||
            thread(id: threadID)?.executions.last?.status == .running
    }

    /// Every chat that `hasRunningResponse` is true for, without a search for each.
    var respondingThreadIDs: Set<UUID> {
        Set(threads.filter { $0.executions.last?.status == .running }.map(\.id))
            .union(activeRunPresentations.filter { $0.isPreparingChatSend || $0.isRunning }.compactMap(\.selectedThreadID))
    }

    private func producerPane(for owner: NativeChatRunOwner) -> NativeChatPaneStore? {
        backgroundRuns[owner] ?? panes.values.compactMap(\.value).first { $0.ownsRun(owner) }
    }

    /// Takes over a prepared reservation whose original pane did not have a
    /// durable library. The library then owns the cleanup proof across pane
    /// replacement, window close, and native Quit.
    func adoptStandaloneRuntimeRun(_ run: NativeStandaloneRuntimeRun) {
        guard !run.isReleased else { return }
        let key = ObjectIdentifier(run)
        guard adoptedStandaloneRuntimeRuns[key] == nil else { return }
        adoptedStandaloneRuntimeRuns[key] = run
        Task { [weak self, run] in
            guard await run.waitForRelease() else { return }
            guard let self, self.adoptedStandaloneRuntimeRuns[key] === run else { return }
            self.adoptedStandaloneRuntimeRuns.removeValue(forKey: key)
            self.thawCancelledShutdownIfSettled()
        }
    }

    func createThread(project: NativeChatProjectReference? = nil,
                      initializeSelection: @MainActor (UUID) throws -> Void = { _ in }) async throws -> NativeChatThreadRecord {
        let admission = try admitOrdinaryMutation()
        defer { finishOrdinaryMutation(admission) }
        let current = try readyDocument()
        let thread = try NativeChatThreadRecord(createdAt: now(), project: project)
        try Task.checkCancellation()
        try initializeSelection(thread.id)
        let result = try await commit(
            .create(thread: thread, expectedGeneration: current.generation),
            admission: admission
        )
        return try resultThread(thread.id, in: result.document)
    }

    var openWorkspaces: [WorkspaceStore] { emptyChatWorkspaces.values.compactMap(\.value).filter { !$0.isClosed } }

    func registerEmptyChatWorkspace(_ workspace: WorkspaceStore) {
        emptyChatWorkspaces[ObjectIdentifier(workspace)] = WeakWorkspace(workspace)
    }

    /// A folder row may carry archived messages that are absent from its lazy
    /// in-memory prefix. Unknown counts preserve the row.
    private func isEmptyChat(_ thread: NativeChatThreadRecord) -> Bool {
        thread.title == "New Chat" && !thread.titleIsUserDefined &&
            !pinnedChatIDs.contains(thread.id) && !archivedChatIDs.contains(thread.id) &&
            thread.messages.isEmpty && thread.executions.isEmpty && thread.lineage == nil &&
            thread.responseStates.isEmpty && thread.inheritedResponseContexts.isEmpty && thread.toolHistory == nil &&
            activeRuns[thread.id] == nil && backgroundSendPreparations[thread.id] == nil &&
            !backgroundRuns.values.contains(where: { $0.selectedThreadID == thread.id }) &&
            (!usesFolderStorage || folderMessageCounts[thread.id] == 0)
    }

    func isUntouchedEmptyChat(threadID: UUID) -> Bool {
        guard let thread = thread(id: threadID) else { return false }
        return isEmptyChat(thread)
    }

    func cleanupAbandonedEmptyChats(protectedThreadIDs: Set<UUID> = []) async throws {
        for id in threads.map(\.id) where !protectedThreadIDs.contains(id) {
            try await cleanupAbandonedEmptyChat(threadID: id, protectedThreadIDs: protectedThreadIDs)
        }
    }

    func cleanupAbandonedEmptyChat(threadID: UUID, protectedThreadIDs: Set<UUID> = []) async throws {
        guard canMutate, !protectedThreadIDs.contains(threadID),
              !deletingThreads.contains(threadID),
              let thread = thread(id: threadID), isEmptyChat(thread) else { return }
        emptyChatWorkspaces = emptyChatWorkspaces.filter { $0.value.value != nil }
        guard !emptyChatWorkspaces.values.compactMap(\.value).contains(where: {
            $0.protectedEmptyChatThreadIDs.contains(threadID)
        }), !panes.values.compactMap(\.value).contains(where: { $0.selectedThreadID == threadID }),
            let confirmation = makeDeleteConfirmation(threadID: threadID) else { return }
        try await delete(confirmation, emptyCleanupProtectedThreadIDs: protectedThreadIDs)
    }

    func isDeletingThread(_ threadID: UUID) -> Bool { deletingThreads.contains(threadID) }

    /// The chats that linked devices may be told about, before sharing is applied. Chats that are being
    /// deleted and new ones without a message are left out. Nil when the library cannot be read now.
    func linkedLibraryHeads() async -> [NativeChatFolderMetadata]? {
        guard state == .ready, let folderStorage else { return nil }
        let heads = await folderStorage.heads()
        guard state == .ready else { return nil }
        let known = Dictionary(threads.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return heads.filter { head in
            guard let thread = known[head.id] else { return false }
            return !deletingThreads.contains(head.id) && !archivedChatIDs.contains(head.id) && !isEmptyChat(thread)
        }
    }

    @ObservationIgnored private var localCitationStore: NativeLocalCitationStore?
    @ObservationIgnored private var localCitationFailureStore: NativeLocalCitationStore?
    private var localCitationFailures: Set<NativeLocalCitationStore.Key> = []
    private var localCitationFailureSnapshot: NativeLocalCitationStore.Snapshot?
    @ObservationIgnored private var localCitationExpiryTask: Task<Void, Never>?
    private(set) var localCitationSnapshot: NativeLocalCitationStore.Snapshot?
    private(set) var localCitationStorageUnavailable = false

    /// Attach the private store only to a verified profile during startup.
    func bindLocalCitationStore(appRoot: URL) {
        precondition(localCitationStore == nil && state == .loading)
        localCitationStore = NativeLocalCitationStore(appRoot: appRoot, owner: ownerID)
        localCitationFailureStore = NativeLocalCitationStore(appRoot: appRoot, owner: ownerID, failureMarkers: true)
    }

    func localCitationPresentation(threadID: UUID?, messageID: UUID) -> NativeLocalCitationStore.Presentation {
        guard let threadID else { return .none }
        let key = NativeLocalCitationStore.Key(threadID: threadID, messageID: messageID)
        if localCitationFailures.contains(key) || localCitationFailureSnapshot?.presentation(for: key) == .removed {
            return .notKept
        }
        return localCitationSnapshot?.presentation(for: key, at: Date()) ?? .none
    }

    func setLocalCitationRetention(_ retention: NativeLocalCitationStore.Retention) async throws {
        guard let localCitationStore else { throw NativeLocalCitationStore.Failure.unavailable }
        do { publishLocalCitations(try await localCitationStore.setRetention(retention)) }
        catch {
            await refreshLocalCitations()
            throw error
        }
    }

    func deleteAllLocalCitations(confirmation: String, reviewedEpoch: UUID) async throws {
        guard let localCitationStore else { throw NativeLocalCitationStore.Failure.unavailable }
        do {
            publishLocalCitations(try await localCitationStore.deleteAll(
                confirmation: confirmation, reviewedEpoch: reviewedEpoch))
        } catch {
            await refreshLocalCitations()
            throw error
        }
    }

    private func refreshLocalCitations() async {
        if let localCitationFailureStore, let snapshot = try? await localCitationFailureStore.load(),
           localCitationFailureSnapshot.map({ $0.sequence < snapshot.sequence }) ?? true {
            localCitationFailureSnapshot = snapshot
        }
        guard let localCitationStore else { return }
        do { publishLocalCitations(try await localCitationStore.load()) }
        catch {
            guard !Task.isCancelled else { return }
            localCitationStorageUnavailable = true
            scheduleLocalCitationRefresh(after: 60)
        }
    }

    private func publishLocalCitations(_ snapshot: NativeLocalCitationStore.Snapshot) {
        guard localCitationSnapshot.map({ $0.sequence < snapshot.sequence }) ?? true else { return }
        localCitationSnapshot = snapshot
        localCitationStorageUnavailable = false
        localCitationExpiryTask?.cancel()
        guard let expiry = snapshot.nextExpiry else { return }
        // Recheck periodically for clock changes as well as at the first expiry.
        scheduleLocalCitationRefresh(after: min(max(0.01, expiry.timeIntervalSinceNow), 3_600))
    }

    private func scheduleLocalCitationRefresh(after seconds: Double) {
        localCitationExpiryTask?.cancel()
        localCitationExpiryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) }
            catch { return }
            await self?.refreshLocalCitations()
        }
    }

    private struct PendingLocalCitation {
        let key: NativeLocalCitationStore.Key
        let receipt: NativeMemoryCitationReceipt
        let createdAt: Date
        let epoch: UUID?
    }

    private func stageLocalCitation(_ citation: PendingLocalCitation?,
                                    fence: NativeWorkspacePublicationFence?) async -> UUID? {
        guard let citation, let localCitationStore else { return nil }
        do {
            let epoch: UUID
            if let knownEpoch = citation.epoch { epoch = knownEpoch }
            else { epoch = try await localCitationStore.load().epoch }
            let staged = try await localCitationStore.record(citation.receipt, for: citation.key,
                createdAt: citation.createdAt, expectedEpoch: epoch, fence: fence)
            publishLocalCitations(staged)
            return epoch
        } catch {
            // Receipt bookkeeping cannot retain a completed reply in recovery.
            // The chat writer still independently enforces the publication fence.
            if localCitationFailures.count >= 65_536 { localCitationFailures.removeFirst() }
            localCitationFailures.insert(citation.key)
            if let localCitationFailureStore,
               let snapshot = try? await localCitationFailureStore.rememberNotKept(citation.key) {
                localCitationFailureSnapshot = snapshot
            }
            localCitationStorageUnavailable = true
            scheduleLocalCitationRefresh(after: 60)
            return nil
        }
    }

    private func discardLocalCitation(_ citation: PendingLocalCitation?, epoch: UUID?) async {
        guard let citation, let epoch, let localCitationStore else { return }
        do { publishLocalCitations(try await localCitationStore.discardUnpublished(citation.key, expectedEpoch: epoch)) }
        catch { await refreshLocalCitations() }
    }

    /// Count legacy inline receipts through the same owner-bound history used by chat.
    func localCitationReceiptCount(reviewedOwner: LocalProfileID) async throws -> Int {
        guard reviewedOwner == ownerID, (document?.ownerID ?? ownerID) == ownerID else {
            throw NativeChatLibraryError.wrongOwner
        }
        guard state == .ready, !isRecovering, !isWriteRecoveryRequired else {
            throw NativeChatLibraryServiceError.notReady
        }
        let sourceGeneration = generation
        let lifecycle = archiveReadLifecycleID
        let usesVerifiedPaging = supportsReadOnlyArchivePaging
        var count = 0
        for thread in threads {
            try Task.checkCancellation()
            if usesVerifiedPaging {
                var cursor: NativeChatLogicalHistoryPageCursor?
                repeat {
                    let page = try await readOnlyArchivePage(threadID: thread.id, before: cursor)
                    count += page.chunk.messages.reduce(0) { $0 + ($1.memoryCitation == nil ? 0 : 1) }
                    cursor = page.earlier
                } while cursor != nil
            } else {
                count += thread.messages.reduce(0) { $0 + ($1.memoryCitation == nil ? 0 : 1) }
            }
        }
        try Task.checkCancellation()
        guard state == .ready, !isRecovering, !isWriteRecoveryRequired,
              generation == sourceGeneration, archiveReadLifecycleID == lifecycle else {
            throw NativeChatLibraryServiceError.staleSelection
        }
        return count
    }

    func portableTranscript(threadID: UUID) async throws -> (NativeChatThreadRecord, [NativeChatMessageRecord]) {
        guard state == .ready, let thread = thread(id: threadID) else {
            throw NativeChatLibraryServiceError.threadNotFound
        }
        let sourceGeneration = generation
        guard hasEarlierArchivedHistory(threadID: threadID) else { return (thread, thread.messages) }
        var cursor: NativeChatLogicalHistoryPageCursor?
        var pages: [[NativeChatMessageRecord]] = []
        var count = 0
        var bytes = 0
        repeat {
            let page = try await readOnlyArchivePage(threadID: threadID, before: cursor)
            try Task.checkCancellation()
            guard state == .ready, generation == sourceGeneration else {
                throw NativeChatLibraryServiceError.staleSelection
            }
            pages.append(page.chunk.messages)
            count += page.chunk.messages.count
            bytes += page.chunk.messages.reduce(0) { $0 + $1.content.utf8.count }
            guard count <= 2_000, bytes <= 512_000 else {
                throw NativeChatPortableTransferError.exportLimit
            }
            cursor = page.earlier
        } while cursor != nil
        return (thread, pages.reversed().flatMap { $0 })
    }

    func importPortableThread(_ thread: NativeChatThreadRecord, reviewedOwner: LocalProfileID,
                              initializeSelection: @MainActor (UUID) throws -> Void = { _ in }) async throws -> NativeChatThreadRecord {
        guard ownerID == reviewedOwner else { throw NativeChatLibraryError.wrongOwner }
        guard !thread.messages.isEmpty, NativeChatStorageMutation.admitsNewThread(thread) else {
            throw NativeChatLibraryError.invalidMessage
        }
        let admission = try admitOrdinaryMutation()
        defer { finishOrdinaryMutation(admission) }
        let current = try readyDocument()
        if let previous = current.threads.first(where: { $0.id == thread.id }) {
            if usesFolderStorage {
                let (saved, messages) = try await portableTranscript(threadID: thread.id)
                let (revision, overflow) = thread.revision.addingReportingOverflow(UInt64(thread.messages.count))
                guard !overflow, saved.revision == revision, document?.generation == current.generation else {
                    throw NativeChatLibraryServiceError.staleSelection
                }
                let reviewed = try NativeChatThreadRecord(id: saved.id, revision: revision, title: thread.title,
                    titleIsUserDefined: thread.titleIsUserDefined, createdAtMilliseconds: thread.createdAtMilliseconds,
                    updatedAtMilliseconds: thread.updatedAtMilliseconds, messages: thread.messages,
                    executions: thread.executions, lineage: thread.lineage, project: thread.project,
                    responseStates: thread.responseStates, inheritedResponseContexts: thread.inheritedResponseContexts,
                    toolHistory: thread.toolHistory)
                let actual = try NativeChatThreadRecord(id: saved.id, revision: saved.revision, title: saved.title,
                    titleIsUserDefined: saved.titleIsUserDefined, createdAtMilliseconds: saved.createdAtMilliseconds,
                    updatedAtMilliseconds: saved.updatedAtMilliseconds, messages: messages,
                    executions: saved.executions, lineage: saved.lineage, project: saved.project,
                    responseStates: saved.responseStates, inheritedResponseContexts: saved.inheritedResponseContexts,
                    toolHistory: saved.toolHistory)
                guard Self.exactThread(reviewed, actual) else {
                    throw NativeChatLibraryServiceError.staleSelection
                }
                return actual
            }
            guard previous == thread else { throw NativeChatLibraryServiceError.staleSelection }
            return previous
        }
        try Task.checkCancellation()
        try initializeSelection(thread.id)
        let result = try await commit(
            .create(thread: thread, expectedGeneration: current.generation),
            admission: admission
        )
        return try resultThread(thread.id, in: result.document)
    }

    func rename(threadID: UUID, expectedRevision: UInt64, title: String) async throws -> NativeChatThreadRecord {
        let admission = try admitOrdinaryMutation()
        defer { finishOrdinaryMutation(admission) }
        let current = try readyDocument()
        guard !deletingThreads.contains(threadID) else { throw NativeChatLibraryServiceError.threadNotFound }
        let result = try await commit(.rename(
            threadID: threadID, expectedThreadRevision: expectedRevision, title: title,
            updatedAt: now(), expectedGeneration: current.generation
        ), admission: admission)
        return try resultThread(threadID, in: result.document)
    }

    func makeDeleteConfirmation(threadID: UUID) -> NativeChatDeleteConfirmation? {
        guard canMutate, !deletingThreads.contains(threadID),
              let thread = thread(id: threadID) else { return nil }
        let confirmation = NativeChatDeleteConfirmation(id: UUID(), threadID: threadID,
            threadRevision: thread.revision, title: thread.title)
        if supportsResponseCheckpoints {
            // One outstanding dialog per thread bounds retained expected history.
            deleteProofs = deleteProofs.filter { $0.value.confirmation.threadID != threadID }
            deleteProofs[confirmation.id] = DeleteProof(confirmation: confirmation, thread: thread)
        }
        return confirmation
    }

    func isRetryEligible(threadID: UUID) -> Bool {
        // Eligibility describes the retained message shape so presentation can
        // keep the action visible while lifecycle state temporarily disables it.
        // Actual admission remains fail-closed in `canRetry` via `canMutate`.
        guard let thread = thread(id: threadID) else { return false }
        return Self.retryTarget(in: thread) != nil
    }

    func canRetry(threadID: UUID) -> Bool {
        _ = branchAdmissionRevision
        return canMutate && activeRuns[threadID] == nil &&
            !deletingThreads.contains(threadID) &&
            isRetryEligible(threadID: threadID)
    }

    func canEdit(threadID: UUID, messageID: UUID) -> Bool {
        _ = branchAdmissionRevision
        guard canMutate, activeRuns[threadID] == nil,
              !deletingThreads.contains(threadID),
              let thread = thread(id: threadID) else { return false }
        if let target = thread.messages.first(where: { $0.id == messageID }) {
            return target.role == .user && !target.composerAttachmentsIncluded
        }
        return hasEarlierArchivedHistory(threadID: threadID)
    }

    func makeRetryConfirmation(threadID: UUID) -> NativeChatBranchConfirmation? {
        guard canRetry(threadID: threadID), let thread = thread(id: threadID),
              let target = Self.retryTarget(in: thread) else { return nil }
        return registerBranchConfirmation(kind: .retry, source: thread, target: target)
    }

    func makeEditConfirmation(threadID: UUID, messageID: UUID) -> NativeChatBranchConfirmation? {
        guard canEdit(threadID: threadID, messageID: messageID),
              let thread = thread(id: threadID),
              let target = thread.messages.first(where: { $0.id == messageID }),
              target.role == .user else { return nil }
        return registerBranchConfirmation(kind: .edit, source: thread, target: target)
    }

    func cancelBranchConfirmation(id: UUID) {
        branchConfirmations.removeValue(forKey: id)
    }

    /// The visible archive page is not a cloning source. Storage captures and
    /// verifies the complete bounded prefix under its own lock and root binding.
    func captureArchiveBranchConfirmation(threadID: UUID, messageID: UUID?,
                                          kind: NativeChatThreadLineageKind) async throws -> NativeChatBranchConfirmation {
        guard let folderStorage else { throw NativeChatLibraryServiceError.blockedBeforeAdmission }
        guard canMutate, activeRuns[threadID] == nil, !deletingThreads.contains(threadID),
              let source = thread(id: threadID) else {
            throw NativeChatLibraryServiceError.blockedBeforeAdmission
        }
        let target: NativeChatMessageRecord
        switch kind {
        case .retry:
            if let messageID {
                target = try await folderStorage.historicalRetryPrompt(threadID: threadID,
                    revision: source.revision, replyID: messageID)
            } else if let retry = Self.retryTarget(in: source) {
                target = retry
            } else {
                throw NativeChatLibraryServiceError.staleBranchConfirmation
            }
        case .edit:
            guard let messageID else { throw NativeChatLibraryServiceError.staleBranchConfirmation }
            target = try await folderStorage.message(threadID: threadID, id: messageID)
        }
        try Task.checkCancellation()
        guard canMutate, activeRuns[threadID] == nil, !deletingThreads.contains(threadID),
              self.thread(id: threadID)?.revision == source.revision,
              target.role == .user, !target.composerAttachmentsIncluded else {
            throw NativeChatLibraryServiceError.staleBranchConfirmation
        }
        return registerBranchConfirmation(kind: kind, source: source, target: target,
            historicalRetry: kind == .retry && messageID != nil)
    }

    func captureSameChatRetryPrompt(threadID: UUID, revision: UInt64, replyID: UUID) async throws -> NativeChatMessageRecord {
        guard let folderStorage, let before = thread(id: threadID), before.revision == revision,
              canStartRun(threadID: threadID) else { throw NativeChatLibraryServiceError.staleSelection }
        let prompt = try await folderStorage.historicalRetryPrompt(threadID: threadID, revision: revision, replyID: replyID)
        try Task.checkCancellation()
        guard thread(id: threadID) == before, canStartRun(threadID: threadID),
              prompt.role == .user, !prompt.composerAttachmentsIncluded,
              !before.messages.contains(where: { $0.retryPredecessorID == prompt.id }) else {
            throw NativeChatLibraryServiceError.staleSelection
        }
        return prompt
    }

    func branchConfirmationRequiresReview(id: UUID) -> Bool {
        guard let confirmation = branchConfirmations[id] else { return true }
        guard let source = thread(id: confirmation.sourceThreadID),
              !hasEarlierArchivedHistory(threadID: source.id) else { return true }
        return NativeChatRetrySafety.requiresReview(thread: source, targetMessageID: confirmation.targetMessageID)
    }

    /// Registers ownership before the returned task can reach its first await.
    /// The service retains the task independently of pane lifetime so destructive
    /// operations can always join the lock-held storage transaction.
    func startBranchOperation(
        owner: NativeChatBranchOperationOwner,
        operation: @escaping @MainActor @Sendable () async -> Void
    ) throws -> Task<Void, Never> {
        let current = try readyDocument()
        guard current.threads.contains(where: { $0.id == owner.sourceThreadID }),
              !deletingThreads.contains(owner.sourceThreadID) else {
            throw NativeChatLibraryServiceError.threadNotFound
        }
        guard activeRuns[owner.sourceThreadID] == nil,
              pendingBranchOperations[owner] == nil else {
            throw NativeChatLibraryServiceError.threadBusy
        }
        let task = Task { [weak self] in
            await operation()
            self?.finishBranchOperation(owner)
        }
        pendingBranchOperations[owner] = task
        noteBranchAdmissionChange()
        return task
    }

    func commitMessageBranch(owner: NativeChatBranchOperationOwner, revision: UInt64,
                             messageID: UUID,
                             kind: NativeChatThreadLineageKind = .edit,
                             appending messages: [NativeChatMessageRecord] = [],
                             preservingSourceHistory: Bool = false,
                             initializeSelection: @MainActor (UUID) throws -> Void) async throws -> NativeChatThreadRecord {
        try Task.checkCancellation()
        guard let folderStorage, canMutate, pendingBranchOperations[owner] != nil,
              activeRuns[owner.sourceThreadID] == nil, !deletingThreads.contains(owner.sourceThreadID),
              thread(id: owner.sourceThreadID)?.revision == revision else {
            throw NativeChatLibraryServiceError.staleBranchConfirmation
        }
        let admission = try admitOrdinaryMutation()
        defer { finishOrdinaryMutation(admission) }
        try initializeSelection(owner.operationID)
        let result = try await folderStorage.branchThroughMessage(sourceThreadID: owner.sourceThreadID,
            sourceRevision: revision, messageID: messageID, branchID: owner.operationID,
            createdAtMilliseconds: NativeChatMessageRecord.milliseconds(now()), kind: kind, appending: messages,
            preservingSourceHistory: preservingSourceHistory)
        folderMessageCounts = await folderStorage.messageCounts()
        _ = try publishCommitted(result.document)
        return result.thread
    }

    func commitHistoricalRetry(_ confirmation: NativeChatBranchConfirmation, owner: NativeChatBranchOperationOwner,
        initializeSelection: @MainActor (UUID) throws -> Void) async throws -> NativeChatThreadRecord {
        guard confirmation.historicalRetry, confirmation.kind == .retry,
              owner.sourceThreadID == confirmation.sourceThreadID, owner.confirmationID == confirmation.id,
              branchConfirmations.removeValue(forKey: confirmation.id) == confirmation else {
            throw NativeChatLibraryServiceError.staleBranchConfirmation
        }
        return try await commitMessageBranch(owner: owner, revision: confirmation.sourceThreadRevision,
            messageID: confirmation.targetMessageID, kind: .retry, initializeSelection: initializeSelection)
    }

    /// Consumes a retry/edit confirmation before its first suspension. The
    /// storage retry for an ambiguous commit reuses the exact pre-minted intent.
    func commitBranch(
        _ confirmation: NativeChatBranchConfirmation,
        editedPrompt: String? = nil,
        initializeSelection: @MainActor (UUID) throws -> Void = { _ in }
    ) async throws -> NativeChatBranchResult {
        guard !confirmation.historicalRetry else { throw NativeChatLibraryServiceError.staleBranchConfirmation }
        guard branchConfirmations.removeValue(forKey: confirmation.id) == confirmation else {
            throw NativeChatLibraryServiceError.staleBranchConfirmation
        }
        let current = try readyDocument()
        guard activeRuns[confirmation.sourceThreadID] == nil else {
            throw NativeChatLibraryServiceError.threadBusy
        }
        guard !deletingThreads.contains(confirmation.sourceThreadID),
              let source = current.threads.first(where: { $0.id == confirmation.sourceThreadID }),
              source.revision == confirmation.sourceThreadRevision else {
            throw NativeChatLibraryServiceError.staleBranchConfirmation
        }
        let prefix: [NativeChatMessageRecord]
        let target: NativeChatMessageRecord
        if let folderStorage {
            // The folder writer streams the full prefix. The intent carries
            // only the reviewed target and submitted prompt across the UI.
            prefix = []
            target = try await folderStorage.message(threadID: source.id, id: confirmation.targetMessageID)
            guard canMutate, thread(id: source.id)?.revision == source.revision,
                  activeRuns[source.id] == nil, !deletingThreads.contains(source.id) else {
                throw NativeChatLibraryServiceError.staleBranchConfirmation
            }
        } else {
            guard let index = source.messages.firstIndex(where: { $0.id == confirmation.targetMessageID }) else {
                throw NativeChatLibraryServiceError.staleBranchConfirmation
            }
            prefix = Array(source.messages[..<index]); target = source.messages[index]
        }
        guard target.role == .user, !target.composerAttachmentsIncluded,
              target.content.utf8.elementsEqual(confirmation.targetMessageContent.utf8),
              target.createdAtMilliseconds == confirmation.targetMessageCreatedAtMilliseconds else {
            throw NativeChatLibraryServiceError.staleBranchConfirmation
        }

        let submittedContent: String
        switch confirmation.kind {
        case .retry:
            guard editedPrompt == nil else {
                throw NativeChatLibraryServiceError.staleBranchConfirmation
            }
            submittedContent = target.content.trimmingCharacters(in: .whitespacesAndNewlines)
        case .edit:
            guard let editedPrompt else {
                throw NativeChatLibraryServiceError.staleBranchConfirmation
            }
            submittedContent = editedPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !submittedContent.isEmpty,
              submittedContent.utf8.count <= NativeChatLibraryLimits.maximumMessageBytes else {
            throw NativeChatLibraryError.invalidMessage
        }

        let admission = try admitOrdinaryMutation()
        defer { finishOrdinaryMutation(admission) }
        let mutationID = try await mintMutationID()
        let branchCreatedAt = try NativeChatMessageRecord.milliseconds(now())
        if usesFolderStorage {
            let intent = try NativeChatBranchIntent(mutationID: mutationID,
                expectedGeneration: current.generation, branchID: uuid(), kind: confirmation.kind,
                sourceThreadID: source.id, sourceThreadRevision: source.revision,
                targetMessageID: target.id, targetMessageContent: target.content,
                targetMessageCreatedAtMilliseconds: target.createdAtMilliseconds,
                clonedMessages: [], submittedMessageID: uuid(), submittedContent: submittedContent,
                branchCreatedAtMilliseconds: branchCreatedAt,
                submittedMessageCreatedAtMilliseconds: branchCreatedAt, project: source.project)
            try Task.checkCancellation()
            try initializeSelection(intent.branchID)
            let result = try await commit(.branch(intent: intent), admission: admission,
                mutationID: mutationID)
            let branch = try resultThread(intent.branchID, in: result.document)
            guard branch.messages.last?.id == intent.submittedMessageID,
                  branch.lineage?.parentThreadID == source.id,
                  branch.lineage?.parentMessageID == target.id else {
                throw NativeChatLibraryServiceError.inconsistentSnapshot
            }
            return .init(intent: intent, thread: branch, receipt: result.receipt, replayed: result.replayed)
        }
        let clones = try prefix.enumerated().map { index, message in
            let (timestamp, overflow) = branchCreatedAt.addingReportingOverflow(Int64(index))
            guard !overflow else { throw NativeChatLibraryError.invalidTimestamp }
            return try NativeChatBranchMessageClone(
                sourceMessageID: message.id,
                sourceRole: message.role,
                sourceContent: message.content,
                sourceCreatedAtMilliseconds: message.createdAtMilliseconds,
                clonedMessageID: uuid(),
                clonedCreatedAtMilliseconds: timestamp
            )
        }
        let (submittedTimestamp, overflow) = branchCreatedAt.addingReportingOverflow(Int64(clones.count))
        guard !overflow else { throw NativeChatLibraryError.invalidTimestamp }
        let intent = try NativeChatBranchIntent(
            mutationID: mutationID, expectedGeneration: current.generation,
            branchID: uuid(), kind: confirmation.kind, sourceThreadID: source.id,
            sourceThreadRevision: source.revision, targetMessageID: target.id,
            targetMessageContent: target.content, targetMessageCreatedAtMilliseconds: target.createdAtMilliseconds,
            clonedMessages: clones, submittedMessageID: uuid(), submittedContent: submittedContent,
            branchCreatedAtMilliseconds: branchCreatedAt, submittedMessageCreatedAtMilliseconds: submittedTimestamp,
            project: source.project
        )
        try Task.checkCancellation()
        try initializeSelection(intent.branchID)
        let result = try await commit(.branch(intent: intent), admission: admission, mutationID: mutationID)
        let branch = try resultThread(intent.branchID, in: result.document)
        guard result.receipt.kind == .branchThread,
              result.receipt.threadID == branch.id,
              result.receipt.messageID == intent.submittedMessageID else {
            throw NativeChatLibraryServiceError.inconsistentSnapshot
        }
        guard Self.isExactInitialBranch(branch, for: intent) else {
            throw NativeChatLibraryServiceError.branchAlreadyContinued
        }
        return NativeChatBranchResult(
            intent: intent,
            thread: branch,
            receipt: result.receipt,
            replayed: result.replayed
        )
    }

    func delete(
        _ confirmation: NativeChatDeleteConfirmation,
        runtimeCleanupWait: Duration = .zero,
        emptyCleanupProtectedThreadIDs: Set<UUID>? = nil
    ) async throws {
        let current = try readyDocument()
        let proof = deleteProofs[confirmation.id]
        guard let thread = current.threads.first(where: { $0.id == confirmation.threadID }) else {
            throw NativeChatLibraryServiceError.staleConfirmation
        }
        if let protected = emptyCleanupProtectedThreadIDs,
           !canCleanupEmptyChat(thread, protectedThreadIDs: protected) {
            throw NativeChatLibraryServiceError.staleSelection
        }
        if supportsResponseCheckpoints {
            guard let proof, proof.confirmation == confirmation, proof.isValid,
                  (Self.exactThread(proof.expected, thread) ||
                    isPendingDeleteCheckpointEvolution(proof, current: thread)) else {
                throw NativeChatLibraryServiceError.staleConfirmation
            }
        } else {
            guard thread.revision == confirmation.threadRevision, thread.title == confirmation.title else {
                throw NativeChatLibraryServiceError.staleConfirmation
            }
        }
        guard deletingThreads.insert(confirmation.threadID).inserted else {
            throw NativeChatLibraryServiceError.threadBusy
        }
        proof?.deleting = true
        lifecycleOperationCount += 1
        let capturedOwners = Set(activeRuns.values.filter { $0.threadID == confirmation.threadID })
        let capturedCleanups = capturedOwners.compactMap { owner in
            runtimeCleanups[owner].map { (owner, $0) }
        }
        let capturedContexts = capturedOwners.compactMap { runContexts[$0] }
        let capturedFinalizations = capturedOwners.compactMap {
            finalizations[$0]?.payload ?? retainedTerminals[$0]?.payload ?? retainedCompletions[$0]?.completionPayload
        }
        for owner in capturedOwners {
            freezeResponse(owner: owner)
            cancelRun(owner)
            if supportsResponseCheckpoints {
                runPublicationFences[owner]?.revoke()
                retainedCompletions[owner]?.fence?.revoke()
                runTasks[owner]?.cancel()
            }
        }
        frozenTerminalOwners.formUnion(capturedOwners)
        noteBranchAdmissionChange()
        defer {
            deleteProofs.removeValue(forKey: confirmation.id)
            deletingThreads.remove(confirmation.threadID)
            frozenTerminalOwners.subtract(capturedOwners)
            lifecycleOperationCount -= 1
            defer { thawCancelledShutdownIfSettled() }
            if lifecycleOperationCount == 0 {
                let waiters = lifecycleDrainWaiters
                lifecycleDrainWaiters.removeAll()
                waiters.forEach { $0.resume() }
            }
            noteBranchAdmissionChange()
        }

        for id in branchConfirmations.values.filter({ $0.sourceThreadID == confirmation.threadID }).map(\.id) {
            cancelBranchConfirmation(id: id)
        }
        guard await recoverPendingWrites() else { throw NativeChatLibraryServiceError.terminalPersistenceFailed }
        let pendingBranches = pendingBranchOperations.compactMap { owner, task in
            owner.sourceThreadID == confirmation.threadID ? task : nil
        }
        pendingBranches.forEach { $0.cancel() }

        prunePanes()
        let drains = panes.values.compactMap(\.value).map {
            $0.invalidateForDeletion(threadID: confirmation.threadID)
        }
        for drain in drains { await drain.value }
        for drain in pendingBranches { await drain.value }
        guard await recoverPendingWrites() else { throw NativeChatLibraryServiceError.terminalPersistenceFailed }
        for owner in capturedOwners { runTasks[owner]?.cancel() }
        if runtimeCleanupWait > .zero {
            try await waitForDeleteRuntimeCleanup(capturedCleanups, budget: runtimeCleanupWait)
        }
        _ = await drain(threadID: confirmation.threadID)
        for owner in capturedOwners where activeRuns[owner.threadID] == owner {
            guard await resolveCapturedRunForDelete(owner) else {
                throw await deleteDrainFailure(for: thread, contexts: capturedContexts)
            }
        }
        guard await drain(threadID: confirmation.threadID),
              activeRuns[confirmation.threadID] == nil,
              capturedOwners.allSatisfy({ owner in
                  runContexts[owner] == nil && finalizations[owner] == nil &&
                      retainedTerminals[owner] == nil
              }) else {
            throw await deleteDrainFailure(for: thread, contexts: capturedContexts)
        }

        let refreshed = try publishCommitted(try await trackedStorageLoad())
        guard let target = refreshed.threads.first(where: { $0.id == confirmation.threadID }),
              (supportsResponseCheckpoints
                ? (proof?.isValid == true && proof.map { Self.exactThread($0.expected, target) } == true)
                : Self.isAllowedDeleteEvolution(from: thread, to: target, contexts: capturedContexts,
                    admittedFinalizations: capturedFinalizations)) else {
            throw NativeChatLibraryServiceError.staleConfirmation
        }
        if let protected = emptyCleanupProtectedThreadIDs,
           !canCleanupEmptyChat(target, protectedThreadIDs: protected) {
            throw NativeChatLibraryServiceError.staleSelection
        }
        // Until durable delete admission begins, cancellation leaves the thread
        // retained. Once admitted, the existing commit/recovery contract owns it.
        try Task.checkCancellation()
        _ = try await commitAdmittedDelete(.delete(
            threadID: target.id, expectedThreadRevision: target.revision,
            updatedAt: now(), expectedGeneration: refreshed.generation,
            requestedByPerson: emptyCleanupProtectedThreadIDs == nil
        ))
        if !deletesChatsToTrash { await forgetDeletedChatCitations(target.id) }
        folderRollingCheckpoints.removeValue(forKey: target.id)
        for pane in panes.values.compactMap(\.value) { pane.didDelete(threadID: target.id) }
    }

    private func canCleanupEmptyChat(_ thread: NativeChatThreadRecord,
                                     protectedThreadIDs: Set<UUID>) -> Bool {
        emptyChatWorkspaces = emptyChatWorkspaces.filter { $0.value.value != nil }
        return !protectedThreadIDs.contains(thread.id) && isEmptyChat(thread) &&
            !emptyChatWorkspaces.values.compactMap(\.value).contains(where: {
                $0.protectedEmptyChatThreadIDs.contains(thread.id)
            }) && !panes.values.compactMap(\.value).contains(where: { $0.selectedThreadID == thread.id })
    }

    private func forgetDeletedChatCitations(_ threadID: UUID) async {
        if let localCitationStore, let snapshot = try? await localCitationStore.forgetDeletedThread(threadID) {
            publishLocalCitations(snapshot)
        }
        if let localCitationFailureStore,
           let snapshot = try? await localCitationFailureStore.forgetDeletedThread(threadID) {
            localCitationFailureSnapshot = snapshot
        }
        localCitationFailures = localCitationFailures.filter { $0.threadID != threadID }
    }

    // This budget covers only prepared producer/native cleanup observation. Storage,
    // terminal persistence and acknowledgment retain their existing independent proofs.
    // Do not wait for activeRuns to disappear here: release may require the terminal
    // persistence performed by the following drain/resolve stage.
    private func waitForDeleteRuntimeCleanup(
        _ captured: [(NativeChatRunOwner, RuntimeCleanupEntry)], budget: Duration
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: min(budget, .seconds(10)))
        var firstObservation = true
        while true {
            try Task.checkCancellation()
            if !firstObservation, clock.now >= deadline {
                throw NativeChatLibraryServiceError.runtimeCleanupPending
            }
            firstObservation = false
            var pending = false
            for (owner, entry) in captured {
                guard let current = runtimeCleanups[owner] else {
                    guard activeRuns[owner.threadID] != owner else {
                        throw NativeChatLibraryServiceError.runtimeCleanupUnknown
                    }
                    continue // The original owner was fully released and acknowledged.
                }
                guard current === entry, entry.state != .ownershipUnknown else {
                    throw NativeChatLibraryServiceError.runtimeCleanupUnknown
                }
                if entry.state != .settled || (entry.producer != .joined && entry.producer != .sealed) {
                    pending = true
                }
            }
            guard pending else { return }
            guard clock.now < deadline else { throw NativeChatLibraryServiceError.runtimeCleanupPending }
            // Existing cleanup watchers own observation; this wait never invokes
            // another cleanup operation or joins a noncooperative producer directly.
            try await clock.sleep(until: min(deadline, clock.now.advanced(by: .milliseconds(25))))
        }
    }

    func reserveRun(_ owner: NativeChatRunOwner, prepare: (() throws -> NativePreparedRuntimeRun)? = nil) throws {
        guard !isStoppingAgentRuns else { throw NativeChatLibraryServiceError.threadBusy }
        _ = try readyDocument()
        guard thread(id: owner.threadID) != nil, !deletingThreads.contains(owner.threadID) else {
            throw NativeChatLibraryServiceError.threadNotFound
        }
        guard !archivedChatIDs.contains(owner.threadID) else {
            throw NativeChatLibraryServiceError.readOnly("Restore this chat to send new messages.")
        }
        guard activeRuns[owner.threadID] == nil, !listFlagChanges.contains(owner.threadID),
              !hasPendingBranchOperation(sourceThreadID: owner.threadID) else {
            throw NativeChatLibraryServiceError.threadBusy
        }
        guard runtimeCleanups.count < 128 else { throw NativeChatLibraryServiceError.threadBusy }
        // All fallible library admission precedes native reservation.
        let publicationFence = supportsResponseCheckpoints
            ? try NativeWorkspacePublicationFence(grantID: UUID().uuidString.lowercased()) : nil
        let prepared = try prepare?()
        activeRuns[owner.threadID] = owner
        if let prepared {
            runtimeCleanups[owner] = RuntimeCleanupEntry(prepared, library: self)
            guard prepared.requestID == owner.requestID else {
                cancelRun(owner)
                throw NativeChatLibraryServiceError.staleSelection
            }
        }
        if let publicationFence { runPublicationFences[owner] = publicationFence }
        noteBranchAdmissionChange()
    }

    /// The service retains the exact producer through return. Prepared runs also
    /// retain native cleanup until settlement and terminal persistence agree.
    func startOwnedRun(
        _ owner: NativeChatRunOwner,
        operation: @escaping @MainActor @Sendable () async -> Void
    ) throws -> Task<Void, Never> {
        guard !isStoppingAgentRuns, activeRuns[owner.threadID] == owner, runTasks[owner] == nil else {
            throw NativeChatLibraryServiceError.staleSelection
        }
        let entry = runtimeCleanups[owner]
        if let entry {
            guard entry.producer == .reserved, !entry.cancellationRequested else {
                throw NativeChatLibraryServiceError.staleSelection
            }
            entry.producer = .attached
        }
        let producer = Task { await operation() }
        runTasks[owner] = producer
        // This watcher is outside the producer. Only it can prove task return.
        let prepared = entry?.prepared
        let joined = Task { [self, producer, entry] in
            await withTaskCancellationHandler {
                await producer.value
                if let entry {
                    guard runtimeCleanups[owner] === entry else { return }
                    entry.producer = .joined
                    beginRuntimeCleanup(owner, entry: entry)
                }
                finishOwnedRun(owner)
            } onCancel: {
                // Preserve Task.cancel semantics while keeping the join watcher
                // alive until the exact producer actually returns.
                prepared?.requestCancellation()
                producer.cancel()
                Task { @MainActor [self, entry] in
                    guard let entry, runtimeCleanups[owner] === entry else { return }
                    cancelRun(owner)
                }
            }
        }
        runJoinTasks[owner] = joined
        return joined
    }

    /// Freeze the ordinary send before native runtime reservation. This only
    /// reads the current library and creates value records; it grants no run.
    func makePendingBeginExecution(
        prompt: String,
        userMessageID: UUID,
        assistantMessageID: UUID,
        provider: NativeLocalModelProvider,
        owner: NativeChatRunOwner,
        composerAttachmentsIncluded: Bool = false,
        syncAttachments: [NativeChatSyncAttachment]? = nil,
        localAttachments: [NativeChatLocalAttachment]? = nil, retrySourceMessageID: UUID? = nil,
        previousAttemptMessageID: UUID? = nil, archivedRetryPrompt: NativeChatMessageRecord? = nil,
        linkedPhoneOrigin: NativeLinkedPhoneOrigin? = nil
    ) throws -> NativeChatPendingBeginExecution {
        try capturePendingBeginExecution(prompt: prompt, userMessageID: userMessageID,
            assistantMessageID: assistantMessageID, provider: provider, owner: owner,
            requireUnreserved: true, composerAttachmentsIncluded: composerAttachmentsIncluded,
            syncAttachments: syncAttachments, localAttachments: localAttachments, retrySourceMessageID: retrySourceMessageID,
            previousAttemptMessageID: previousAttemptMessageID, archivedRetryPrompt: archivedRetryPrompt,
            linkedPhoneOrigin: linkedPhoneOrigin)
    }

    private func capturePendingBeginExecution(
        prompt: String, userMessageID: UUID, assistantMessageID: UUID,
        provider: NativeLocalModelProvider, owner: NativeChatRunOwner,
        requireUnreserved: Bool, composerAttachmentsIncluded: Bool = false,
        syncAttachments: [NativeChatSyncAttachment]? = nil,
        localAttachments: [NativeChatLocalAttachment]? = nil, retrySourceMessageID: UUID? = nil,
        previousAttemptMessageID: UUID? = nil, archivedRetryPrompt: NativeChatMessageRecord? = nil,
        linkedPhoneOrigin: NativeLinkedPhoneOrigin? = nil
    ) throws -> NativeChatPendingBeginExecution {
        guard requireUnreserved ? activeRuns[owner.threadID] == nil : isCurrent(owner) else {
            throw NativeChatLibraryServiceError.staleSelection
        }
        guard syncAttachments == nil || (composerAttachmentsIncluded && syncAttachments?.isEmpty == false) else {
            throw NativeChatLibraryError.invalidMessage
        }
        if let linkedPhoneOrigin {
            guard supportsResponseCheckpoints, retrySourceMessageID == nil, previousAttemptMessageID == nil else {
                throw NativeChatLibraryError.invalidMessage
            }
            try linkedPhoneOrigin.validate(ownerID: ownerID, threadID: owner.threadID)
        }
        let current = try readyDocument(), thread = try currentThread(owner.threadID, in: current)
        if let sourceID = retrySourceMessageID {
            guard NativeChatRetrySafety.unsentPrompt(in: thread)?.id == sourceID,
                  thread.messages.last?.content.utf8.elementsEqual(prompt.utf8) == true else {
                throw NativeChatLibraryServiceError.staleSelection
            }
        }
        if let sourceID = previousAttemptMessageID {
            let source = thread.messages.contains(where: { $0.id == sourceID })
                ? thread.retryPrompt(id: sourceID) : archivedRetryPrompt
            guard let source, source.id == sourceID, source.role == .user, !source.composerAttachmentsIncluded,
                  source.content.utf8.elementsEqual(prompt.utf8),
                  !thread.messages.contains(where: { $0.retryPredecessorID == sourceID }) else {
                throw NativeChatLibraryServiceError.staleSelection
            }
        }
        let message = try NativeChatMessageRecord(
            id: userMessageID, role: .user, content: prompt, createdAt: nextMessageDate(for: thread),
            composerAttachmentsIncluded: composerAttachmentsIncluded, localAttachments: localAttachments,
            retrySourceMessageID: retrySourceMessageID, previousAttemptMessageID: previousAttemptMessageID
        )
        let startedAt = max(
            try NativeChatMessageRecord.milliseconds(now()),
            message.createdAtMilliseconds
        )
        let running = try NativeChatExecutionRecord(
            executionID: owner.requestID,
            userMessageID: message.id,
            startedAtMilliseconds: startedAt,
            providerKind: provider.kind.rawValue,
            providerID: provider.providerId,
            modelID: provider.modelId,
            status: .running
        )
        let context = NativeChatRunContext(
            owner: owner,
            runningExecution: running,
            userMessage: message,
            assistantMessageID: assistantMessageID,
            linkedPhoneOrigin: linkedPhoneOrigin
        )
        return NativeChatPendingBeginExecution(context: context, userMessage: message,
            syncAttachments: syncAttachments, route: .recorded(for: provider), thread: thread,
            threadRevision: thread.revision, generation: current.generation,
            libraryID: contextLibraryID, lifecycleID: contextLifecycleID)
    }

    /// Existing direct callers begin after reservation and retain their API.
    func beginExecution(
        prompt: String,
        userMessageID: UUID,
        assistantMessageID: UUID,
        provider: NativeLocalModelProvider,
        owner: NativeChatRunOwner
    ) async throws -> (NativeChatThreadRecord, NativeChatRunContext) {
        let pending = try capturePendingBeginExecution(prompt: prompt,
            userMessageID: userMessageID, assistantMessageID: assistantMessageID,
            provider: provider, owner: owner, requireUnreserved: false)
        return try await beginExecution(pending)
    }

    func beginExecution(
        _ pending: NativeChatPendingBeginExecution
    ) async throws -> (NativeChatThreadRecord, NativeChatRunContext) {
        let context = pending.context, owner = context.owner
        guard !pending.consumed, pending.libraryID == contextLibraryID,
              pending.lifecycleID == contextLifecycleID, isCurrent(owner) else {
            throw NativeChatLibraryServiceError.staleSelection
        }
        let current = try readyDocument(), thread = try currentThread(owner.threadID, in: current)
        // An unrelated write or a title-only rename may advance the document
        // while this payload waits for its reserved producer. Require the exact
        // captured thread content, allowing only the writer's title rebind.
        guard current.generation >= pending.generation,
              pending.thread.revision == pending.threadRevision,
              Self.sameExceptTitle(pending.thread, thread),
              !deletingThreads.contains(owner.threadID) else {
            throw NativeChatLibraryServiceError.staleSelection
        }
        // Claim before the first suspension, including legacy mutation minting.
        pending.consumed = true
        let message = pending.userMessage
        let running = context.runningExecution
        let startedAt = running.startedAtMilliseconds
        // Route history is local metadata. Its writer reports a failure in
        // history while the canonical chat can still start on a usable store.
        try? await agentRunHistory?.recordMain(threadID: owner.threadID, execution: running, route: pending.route)
        let mutationID = supportsResponseCheckpoints ? nil : try await mintMutationID()
        guard !isStoppingAgentRuns, isCurrent(owner), state == .ready, !deletingThreads.contains(owner.threadID) else {
            throw state == .shuttingDown ? NativeChatLibraryServiceError.shuttingDown : .staleSelection
        }
        runContexts[owner] = context
        let result: NativeChatStorageMutationResult
        do {
            result = try await commitExecutionStart(.beginExecution(
                threadID: owner.threadID,
                expectedThreadRevision: thread.revision,
                userMessage: message,
                execution: running,
                updatedAt: Date(timeIntervalSince1970: Double(startedAt) / 1_000),
                expectedGeneration: current.generation,
                syncAttachments: pending.syncAttachments
            ), mutationID: mutationID, owner: owner)
        } catch {
            await classifyFailedExecutionStart(context)
            throw error
        }
        let committed = try resultThread(owner.threadID, in: result.document)
        guard committed.messages.contains(message), committed.executions.contains(running) else {
            throw NativeChatLibraryServiceError.inconsistentSnapshot
        }
        try openResponseSession(context, committed: committed)
        return (committed, context)
    }

    func startExecution(
        branch: NativeChatThreadRecord,
        promptMessageID: UUID,
        prompt: String,
        assistantMessageID: UUID,
        provider: NativeLocalModelProvider,
        owner: NativeChatRunOwner
    ) async throws -> (NativeChatThreadRecord, NativeChatRunContext) {
        guard isCurrent(owner), branch.id == owner.threadID,
              branch.messages.last?.id == promptMessageID else {
            throw NativeChatLibraryServiceError.staleSelection
        }
        let current = try readyDocument(), thread = try currentThread(owner.threadID, in: current)
        guard let message = thread.messages.last, message.id == promptMessageID, message.role == .user,
              message.content.utf8.elementsEqual(prompt.utf8) else {
            throw NativeChatLibraryServiceError.inconsistentSnapshot
        }
        let startedAt = max(
            try NativeChatMessageRecord.milliseconds(now()),
            message.createdAtMilliseconds
        )
        let running = try NativeChatExecutionRecord(
            executionID: owner.requestID,
            userMessageID: promptMessageID,
            startedAtMilliseconds: startedAt,
            providerKind: provider.kind.rawValue,
            providerID: provider.providerId,
            modelID: provider.modelId,
            status: .running
        )
        let context = NativeChatRunContext(
            owner: owner,
            runningExecution: running,
            userMessage: nil,
            assistantMessageID: assistantMessageID
        )
        try? await agentRunHistory?.recordMain(threadID: owner.threadID, execution: running, route: .recorded(for: provider))
        let mutationID = supportsResponseCheckpoints ? nil : try await mintMutationID()
        guard !isStoppingAgentRuns, isCurrent(owner), state == .ready, !deletingThreads.contains(owner.threadID) else {
            throw state == .shuttingDown ? NativeChatLibraryServiceError.shuttingDown : .staleSelection
        }
        runContexts[owner] = context
        let result: NativeChatStorageMutationResult
        do {
            result = try await commitExecutionStart(.startExecution(
                threadID: owner.threadID,
                expectedThreadRevision: thread.revision,
                execution: running,
                updatedAt: Date(timeIntervalSince1970: Double(startedAt) / 1_000),
                expectedGeneration: current.generation
            ), mutationID: mutationID, owner: owner)
        } catch {
            await classifyFailedExecutionStart(context)
            throw error
        }
        let committed = try resultThread(owner.threadID, in: result.document)
        guard committed.executions.contains(running) else {
            throw NativeChatLibraryServiceError.inconsistentSnapshot
        }
        try openResponseSession(context, committed: committed)
        return (committed, context)
    }

    /// Register before the first begin await, after reservation has succeeded.
    /// An error terminal can precede runtime cancellation; current ownership
    /// alone must not admit a first tool during that interval.
    func trackToolPublication(_ evidence: NativeChatToolPublicationEvidence,
                              owner: NativeChatRunOwner) throws {
        guard retainedTerminals[owner] == nil, finalizations[owner] == nil,
              terminalPreparationTasks[owner] == nil else {
            throw NativeChatLibraryServiceError.staleSelection
        }
        _ = try toolHistorySource(owner: owner)
        if let previous = toolPublications[owner] {
            guard previous === evidence else { throw NativeChatLibraryServiceError.staleSelection }
        } else { toolPublications[owner] = evidence }
    }

    /// Durability precedes native dispatch. Repeating the same identity never
    /// creates a second row; callers must not use replay as execution authority.
    func beginToolCall(owner: NativeChatRunOwner, callID: String, toolName: String,
                       relativePath: String? = nil) async throws -> NativeChatToolRecord {
        try await settleResponseCheckpoint(owner: owner)
        let (current, thread) = try toolHistorySource(owner: owner)
        if let existing = thread.toolHistory?.records.first(where: { $0.executionID == owner.requestID && $0.callID == callID }) {
            guard existing.toolName.utf8.elementsEqual(toolName.utf8),
                  existing.relativePath.map({ Array($0.utf8) }) == relativePath.map({ Array($0.utf8) }) else {
                throw NativeChatLibraryError.staleThread
            }
            return existing
        }
        let records = thread.toolHistory?.records.filter { $0.executionID == owner.requestID } ?? []
        let record = try NativeChatToolRecord(executionID: owner.requestID, callID: callID,
            sequence: records.count + 1, toolName: toolName, relativePath: relativePath,
            requestedAtMilliseconds: max(try NativeChatMessageRecord.milliseconds(now()),
                runContexts[owner]?.runningExecution.startedAtMilliseconds ?? 0))
        return try await commitToolRecord(record, owner: owner, current: current, thread: thread)
    }

    /// Saves which skills a reply was given. Tool calls of the same reply wait for it.
    func recordSkillUse(_ entries: [NativeSkillUse.Entry], owner: NativeChatRunOwner) async {
        let id = UUID()
        let recording = Task { [self] in
            await NativeSkillRecording.$isActive.withValue(true) {
                do {
                    for entry in entries {
                        let record = try await beginToolCall(owner: owner, callID: entry.callID,
                            toolName: NativeSkillUse.toolName, relativePath: entry.label)
                        guard record.outcome == nil else { continue }
                        try await settleResponseCheckpoint(owner: owner)
                        let (current, thread) = try toolHistorySource(owner: owner)
                        let outcome = try NativeChatToolOutcome(status: .completed,
                            observedAtMilliseconds: max(record.requestedAtMilliseconds, NativeChatMessageRecord.milliseconds(now())),
                            detail: entry.detail)
                        _ = try await commitToolRecord(record.recording(outcome: outcome).resolving(delivery: .delivered),
                                                       owner: owner, current: current, thread: thread)
                    }
                } catch {
                    // The reply matters more than the line that names its skills.
                }
            }
        }
        skillRecordings[owner] = (id, recording)
        await recording.value
        if skillRecordings[owner]?.0 == id { skillRecordings.removeValue(forKey: owner) }
    }

    func recordBrowserRendererTermination(owner: NativeChatRunOwner, id: UUID, retrying: Bool) {
        guard (try? toolHistorySource(owner: owner)) != nil else { return }
        let previous = browserRendererObservations[owner]?.1
        let task = Task { [self] in
            await previous?.value
            defer {
                if browserRendererObservations[owner]?.0 == id { browserRendererObservations.removeValue(forKey: owner) }
            }
            do {
                try await settleResponseCheckpoint(owner: owner, joinRendererObservations: false)
                let (current, thread) = try toolHistorySource(owner: owner, requiresPublication: false)
                let rows = thread.toolHistory?.records.filter { $0.executionID == owner.requestID } ?? []
                let callID = id.uuidString.lowercased()
                guard !rows.contains(where: { $0.callID == callID }) else { return }
                let timestamp = max(try NativeChatMessageRecord.milliseconds(now()),
                                    runContexts[owner]?.runningExecution.startedAtMilliseconds ?? 0)
                let outcome = try NativeChatToolOutcome(status: .failed, observedAtMilliseconds: timestamp,
                    detail: retrying ? NativeChatToolRecord.browserRendererStopped : NativeChatToolRecord.browserRendererRetryLimit)
                let record = try NativeChatToolRecord(executionID: owner.requestID, callID: callID,
                    sequence: rows.count + 1, toolName: NativeChatToolRecord.browserRendererTermination,
                    requestedAtMilliseconds: timestamp, outcome: outcome, delivery: .notDelivered)
                // This already captured native fact can settle after Stop. Its fence is never used for a tool effect.
                let retention = try NativeWorkspacePublicationFence(grantID: callID)
                _ = try await commitToolRecord(record, owner: owner, current: current, thread: thread, fence: retention)
            } catch {
                if isCurrent(owner), retainedTerminals[owner] == nil, terminalPreparationTasks[owner] == nil {
                    failResponseCheckpoint(owner: owner)
                }
            }
        }
        browserRendererObservations[owner] = (id, task)
    }

    func recordToolOutcome(owner: NativeChatRunOwner, callID: String,
                           outcome: NativeChatToolOutcome) async throws -> NativeChatToolRecord {
        try await settleResponseCheckpoint(owner: owner)
        let (current, thread) = try toolHistorySource(owner: owner)
        guard let prior = thread.toolHistory?.records.first(where: { $0.executionID == owner.requestID && $0.callID == callID }) else {
            throw NativeChatLibraryError.staleThread
        }
        let recordedOutcome: NativeChatToolOutcome
        if prior.review?.disposition == .declined, outcome.status == .failed, outcome.exitCode == nil {
            // The saved native decision, never refusal prose, proves denial.
            recordedOutcome = try .init(status: .denied, observedAtMilliseconds: outcome.observedAtMilliseconds,
                output: outcome.output, detail: outcome.detail)
        } else { recordedOutcome = outcome }
        let record = try prior.recording(outcome: recordedOutcome)
        if record == prior { return prior }
        return try await commitToolRecord(record, owner: owner, current: current, thread: thread)
    }

    func resolveToolDelivery(owner: NativeChatRunOwner, callID: String,
                             delivery: NativeChatToolDelivery) async throws -> NativeChatToolRecord {
        try await settleResponseCheckpoint(owner: owner)
        let (current, thread) = try toolHistorySource(owner: owner)
        guard let prior = thread.toolHistory?.records.first(where: { $0.executionID == owner.requestID && $0.callID == callID }) else {
            throw NativeChatLibraryError.staleThread
        }
        let record = try prior.resolving(delivery: delivery)
        if record == prior { return prior }
        return try await commitToolRecord(record, owner: owner, current: current, thread: thread)
    }

    func prepareToolReview(owner: NativeChatRunOwner, call: NativeWorkspaceToolCall,
                           request: NativeChatToolReviewRequest) async throws -> NativeChatToolReview {
        try await settleResponseCheckpoint(owner: owner)
        _ = try toolHistorySource(owner: owner)
        let libraryIdentity = try await toolReviewLibraryIdentity(threadID: owner.threadID)
        let (current, thread) = try toolHistorySource(owner: owner)
        guard request.selection.profileID == ownerID,
              request.action.toolName.utf8.elementsEqual(call.toolName.utf8),
              request.action.relativePath.utf8.elementsEqual(call.arguments.path.utf8),
              let record = thread.toolHistory?.records.first(where: {
                  $0.executionID == owner.requestID && $0.callID.utf8.elementsEqual(call.callID.utf8)
              }), record.review == nil, record.outcome == nil, record.delivery == .pending else {
            throw NativeChatLibraryServiceError.staleSelection
        }
        let preparedAt = max(record.requestedAtMilliseconds, try NativeChatMessageRecord.milliseconds(now()))
        let (expiresAt, overflow) = preparedAt.addingReportingOverflow(NativeChatToolReview.maximumWaitMilliseconds)
        guard !overflow else { throw NativeChatLibraryError.invalidTimestamp }
        let review = try NativeChatToolReview(id: request.id, executionID: owner.requestID, callID: call.callID,
            binding: .init(profileID: ownerID, libraryIdentity: libraryIdentity,
                threadID: owner.threadID, paneID: owner.paneID, selectionGeneration: owner.selectionGeneration,
                windowID: request.selection.windowID, projectGrantID: request.selection.grantID,
                projectGrantRevision: request.selection.grantRevision,
                rootIdentitySHA256: Data(SHA256.hash(data: request.selection.rootIdentity.bytes)),
                hostGrantID: call.grantID, sessionEpoch: request.sessionEpoch),
            action: request.action, approvalMode: request.approvalMode.rawValue, reason: request.reason,
            preparedAtMilliseconds: preparedAt,
            expiresAtMilliseconds: expiresAt)
        _ = try await commitToolRecord(record.recording(review: review), owner: owner, current: current, thread: thread)
        _ = try toolHistorySource(owner: owner)
        return review
    }

    func resolveToolReview(owner: NativeChatRunOwner, review: NativeChatToolReview,
                           disposition: NativeChatToolReviewDisposition) async throws {
        try await settleResponseCheckpoint(owner: owner)
        _ = try toolHistorySource(owner: owner)
        guard try await toolReviewLibraryIdentity(threadID: owner.threadID) == review.binding.libraryIdentity else {
            throw NativeChatLibraryError.staleThread
        }
        let (current, thread) = try toolHistorySource(owner: owner)
        guard review.binding.profileID == ownerID, review.binding.threadID == owner.threadID,
              review.binding.paneID == owner.paneID, review.binding.selectionGeneration == owner.selectionGeneration,
              review.executionID == owner.requestID,
              let record = thread.toolHistory?.records.first(where: {
                  $0.executionID == owner.requestID && $0.callID.utf8.elementsEqual(review.callID.utf8)
              }), record.review == review, review.disposition == .awaitingDecision,
              disposition == .acceptedForThisAttempt || disposition == .declined else {
            throw NativeChatLibraryServiceError.staleSelection
        }
        let resolved = try record.resolvingReview(id: review.id, disposition: disposition,
            atMilliseconds: max(review.preparedAtMilliseconds, try NativeChatMessageRecord.milliseconds(now())))
        _ = try await commitToolRecord(resolved, owner: owner, current: current, thread: thread)
        _ = try toolHistorySource(owner: owner)
    }

    private func toolReviewLibraryIdentity(threadID: UUID) async throws -> NativeChatToolReviewLibraryIdentity {
        guard let folderStorage else { throw NativeChatLibraryError.unsupportedSchema }
        return try await folderStorage.toolReviewLibraryIdentity(threadID: threadID)
    }

    private func toolHistorySource(owner: NativeChatRunOwner, requiresPublication: Bool = true) throws -> (NativeChatLibraryDocument, NativeChatThreadRecord) {
        guard supportsToolHistory else { throw NativeChatLibraryError.unsupportedSchema }
        let retainedRendererObservation = !requiresPublication && browserRendererObservations[owner] != nil
        let current = try readyDocument(allowClosingRendererObservation: retainedRendererObservation)
        guard isCurrent(owner), !deletingThreads.contains(owner.threadID), let context = runContexts[owner] else {
            throw NativeChatLibraryServiceError.staleSelection
        }
        if requiresPublication {
            guard let fence = runPublicationFences[owner], fence.authorize(grantID: fence.grantID) else {
                throw NativeChatLibraryServiceError.staleSelection
            }
        }
        let thread = try currentThread(owner.threadID, in: current)
        guard thread.executions.contains(context.runningExecution) else { throw NativeChatLibraryError.staleThread }
        return (current, thread)
    }

    private func commitToolRecord(_ record: NativeChatToolRecord, owner: NativeChatRunOwner,
                                  current: NativeChatLibraryDocument, thread: NativeChatThreadRecord,
                                  fence: NativeWorkspacePublicationFence? = nil) async throws -> NativeChatToolRecord {
        guard toolHistoryOperations[owner] == nil else { throw NativeChatLibraryServiceError.threadBusy }
        precondition(fence == nil || record.isBrowserRendererTermination)
        let operation = RecoveryOperation(draft: .tool(threadID: owner.threadID,
            expectedThreadRevision: thread.revision, record: record, updatedAt: now(), expectedGeneration: current.generation),
            purpose: .toolHistory(owner), fence: fence ?? runPublicationFences[owner], capturedThread: thread)
        toolHistoryOperations[owner] = operation
        responseSessions[owner]?.timer?.cancel(); responseSessions[owner]?.timer = nil
        let task = Task { [self, operation] () throws -> NativeChatToolRecord in
            defer {
                operation.toolHistoryTask = nil
                if (operation.settled || operation.rejection != nil), toolHistoryOperations[owner] === operation {
                    toolHistoryOperations.removeValue(forKey: owner)
                }
                scheduleResponseCheckpoint(owner: owner)
            }
            do {
                let result = try await executeRecovery(operation)
                guard let persisted = result.document.threads.first(where: { $0.id == owner.threadID })?
                    .toolHistory?.records.first(where: { $0.id == record.id }), persisted == record else {
                    throw NativeChatLibraryServiceError.inconsistentSnapshot
                }
                return persisted
            } catch {
                // A lane refusal before writer admission is a definite rejection,
                // not an uncertain mutation owned by a nonexistent admission.
                if !operation.hasStorageAdmission { operation.rejection = error }
                throw error
            }
        }
        operation.toolHistoryTask = task
        return try await task.value
    }

    func completeExecution(
        text: String,
        finishReason: String?,
        usage: NativeRuntimeTokenUsage?,
        owner: NativeChatRunOwner,
        fileAssistance: NativeChatFileAssistanceMarker? = nil,
        memoryCitation: NativeMemoryCitationReceipt? = nil,
        reasoning: String? = nil,
        localTaskHandoff: String? = nil,
        publicationFence: NativeWorkspacePublicationFence? = nil
    ) async throws -> NativeChatThreadRecord {
        let fence = publicationFence ?? runPublicationFences[owner]
        let task = try admitCompletion(text: text, finishReason: finishReason, usage: usage, owner: owner,
                                      fileAssistance: fileAssistance, memoryCitation: memoryCitation, reasoning: reasoning,
                                      localTaskHandoff: localTaskHandoff, publicationFence: publicationFence)
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { fence?.revoke() }
    }

    /// Reserves the complete terminal payload synchronously. Cleanup may await
    /// after this returns without letting Quit/Delete replace a failure with Stop.
    func recordUserStop(owner: NativeChatRunOwner) {
        if isCurrent(owner), retainedTerminals[owner] == nil { userStoppedOwners.insert(owner) }
    }

    func prepareTerminalExecution(
        owner: NativeChatRunOwner,
        status: NativeChatExecutionStatus,
        failureCode: NativeChatExecutionFailureCode? = nil, failureDiagnostic: NativeChatFailureDiagnostic? = nil,
        unfinishedReasoning: String? = nil
    ) throws -> Task<NativeChatThreadRecord, Error> {
        freezeResponse(owner: owner)
        if let publication = toolPublications[owner] {
            _ = publication.seal()
            runPublicationFences[owner]?.revoke()
        }
        if supportsResponseCheckpoints, status == .cancelled {
            runPublicationFences[owner]?.revoke()
            retainedCompletions[owner]?.fence?.revoke()
        }
        if let task = terminalPreparationTasks[owner] { return task }
        if supportsResponseCheckpoints, let completion = retainedCompletions[owner] {
            // Completion retains precedence. Capture the contingent terminal now
            // in case its revoked, uncommitted completion is definitely rejected.
            if requiresTerminalization(owner), retainedTerminals[owner] == nil {
                try retainTerminalIntent(owner: owner, status: status, failureCode: failureCode, failureDiagnostic: failureDiagnostic, unfinishedReasoning: unfinishedReasoning)
            }
            let task = Task { [self] () throws -> NativeChatThreadRecord in
                defer {
                    terminalPreparationTasks.removeValue(forKey: owner)
                    releaseRun(owner)
                }
                do {
                    try await settleResponseCheckpoint(owner: owner)
                    let result = try await executeRecovery(completion)
                    retainedTerminals.removeValue(forKey: owner)
                    return try resultThread(owner.threadID, in: result.document)
                } catch {
                    if retainedCompletions[owner] != nil { throw error }
                    if let finalization = finalizations[owner] { _ = await finalization.task.result }
                }
                if let saved = thread(id: owner.threadID), let context = runContexts[owner],
                   saved.executions.contains(where: {
                       $0.executionID == context.runningExecution.executionID && $0.status == .complete
                   }) {
                    retainedTerminals.removeValue(forKey: owner)
                    return saved
                }
                if let retained = retainedTerminals[owner], let flight = finalizations[owner],
                   retained.token == flight.token { return try await flight.task.value }
                return try await retryRetainedTerminal(owner: owner).value
            }
            terminalPreparationTasks[owner] = task
            return task
        }
        if supportsResponseCheckpoints, let saved = thread(id: owner.threadID), let context = runContexts[owner],
           saved.executions.contains(where: {
               $0.executionID == context.runningExecution.executionID && $0.status == .complete
           }) { return Task { saved } }
        if let retained = retainedTerminals[owner], let flight = finalizations[owner],
           retained.token == flight.token { return flight.task }
        if retainedTerminals[owner] != nil { return try retryRetainedTerminal(owner: owner) }
        return try admitTerminal(owner: owner, status: status, failureCode: failureCode, failureDiagnostic: failureDiagnostic, unfinishedReasoning: unfinishedReasoning)
    }

    func terminalizeExecution(
        owner: NativeChatRunOwner,
        status: NativeChatExecutionStatus,
        failureCode: NativeChatExecutionFailureCode? = nil, failureDiagnostic: NativeChatFailureDiagnostic? = nil,
        unfinishedReasoning: String? = nil
    ) async throws -> NativeChatThreadRecord {
        let task = try prepareTerminalExecution(owner: owner, status: status, failureCode: failureCode, failureDiagnostic: failureDiagnostic, unfinishedReasoning: unfinishedReasoning)
        return try await task.value
    }

    @discardableResult
    func drain(threadID: UUID? = nil) async -> Bool {
        guard await recoverPendingWrites() else { return false }
        var retriedTerminals: Set<NativeChatRunOwner> = []
        while true {
            // Prepared producers join independently. A held producer must make
            // this snapshot false, not prevent the caller from receiving it.
            // Legacy callers retain their existing joining contract until cutover.
            let ownedRuns = runTasks.compactMap { owner, task in
                (threadID == nil || owner.threadID == threadID) && runtimeCleanups[owner] == nil ? task : nil
            }
            let ownedFinalizations = finalizations.compactMap { owner, entry in
                threadID == nil || owner.threadID == threadID ? entry.task : nil
            }
            for task in ownedRuns { await task.value }
            let joins = runJoinTasks.compactMap { owner, task in
                (threadID == nil || owner.threadID == threadID) && runtimeCleanups[owner] == nil ? task : nil
            }
            for task in joins { await task.value }
            for (owner, entry) in Array(runtimeCleanups) where threadID == nil || owner.threadID == threadID {
                if entry.producer == .joined || entry.producer == .sealed {
                    await observeRuntimeCleanup(owner, entry: entry)
                    releaseRun(owner)
                }
            }
            for task in ownedFinalizations { _ = await task.result }
            let preparations = terminalPreparationTasks.compactMap { owner, task in
                threadID == nil || owner.threadID == threadID ? task : nil
            }
            for task in preparations { _ = await task.result }
            guard await recoverPendingWrites() else { return false }
            if supportsResponseCheckpoints {
                for owner in Array(activeRuns.values) where threadID == nil || owner.threadID == threadID {
                    if producerHasJoinedOrSealed(owner), runTasks[owner] == nil, finalizations[owner] == nil,
                       retainedTerminals[owner] == nil, retainedCompletions[owner] == nil,
                       requiresTerminalization(owner) {
                        do { _ = try await terminalizeExecution(owner: owner, status: .cancelled) }
                        catch { return false }
                    }
                    releaseRun(owner)
                }
            }
            let retryable = retainedTerminals.keys.filter { owner in
                (threadID == nil || owner.threadID == threadID) &&
                    finalizations[owner] == nil && !retriedTerminals.contains(owner)
            }
            if let owner = retryable.first {
                retriedTerminals.insert(owner)
                do { _ = try await retryRetainedTerminal(owner: owner).value }
                catch { /* Exact intent remains retained and makes this drain fail closed. */ }
                continue
            }
            let unresolved = retainedTerminals.keys.contains {
                threadID == nil || $0.threadID == threadID
            }
            let stillRunning = !runTasks.keys.filter {
                threadID == nil || $0.threadID == threadID
            }.isEmpty
            let stillFinalizing = !finalizations.keys.filter {
                threadID == nil || $0.threadID == threadID
            }.isEmpty
            let stillOwned = activeRuns.values.contains {
                threadID == nil || $0.threadID == threadID
            } || runContexts.keys.contains {
                threadID == nil || $0.threadID == threadID
            }
            let stillCleaning = runtimeCleanups.keys.contains { threadID == nil || $0.threadID == threadID }
            return !unresolved && !stillRunning && !stillFinalizing && !stillOwned && !stillCleaning
        }
    }

    /// A defensive stop keeps chat storage open so exact terminal receipts can
    /// settle. It does not retire accounts, grants, windows, or unrelated work.
    func beginAgentRunStop() {
        guard !isStoppingAgentRuns else { return }
        isStoppingAgentRuns = true
        invalidateContextSources()
        branchConfirmations.removeAll()
        pendingBranchOperations.values.forEach { $0.cancel() }
        prunePanes()
        let producers = panes.values.compactMap(\.value) + Array(backgroundRuns.values)
        producers.forEach { $0.cancel() }
        for owner in Array(activeRuns.values) {
            freezeResponse(owner: owner)
            runPublicationFences[owner]?.revoke()
            cancelRun(owner)
            runTasks[owner]?.cancel()
        }
        adoptedStandaloneRuntimeRuns.values.forEach { $0.requestCancellation() }
        noteBranchAdmissionChange()
    }

    /// Do not treat terminal-persistence or unknown-cleanup retention as an
    /// active producer. Background producers still count after pane selection.
    var hasActiveAgentRuns: Bool {
        _ = branchAdmissionRevision
        return !runTasks.isEmpty || !pendingBranchOperations.isEmpty ||
            runtimeCleanups.values.contains { $0.producer == .reserved || $0.producer == .attached } ||
            panes.values.contains { $0.value?.isRunning == true } ||
            backgroundRuns.values.contains(where: \.isRunning)
    }

    func drainAgentRunStop() async -> Bool {
        guard isStoppingAgentRuns else { return false }
        let producers = panes.values.compactMap(\.value) + Array(backgroundRuns.values)
        for producer in producers { await producer.drain().value }
        for operation in Array(pendingBranchOperations.values) { await operation.value }
        let durableSettled = await drain()
        let standaloneSettled = adoptedStandaloneRuntimeRuns.values.allSatisfy(\.isReleased)
        return durableSettled && standaloneSettled && pendingBranchOperations.isEmpty
    }

    func endAgentRunStop() {
        guard activeRuns.isEmpty, runTasks.isEmpty, runtimeCleanups.isEmpty,
              pendingBranchOperations.isEmpty,
              adoptedStandaloneRuntimeRuns.values.allSatisfy(\.isReleased) else { return }
        isStoppingAgentRuns = false
        noteBranchAdmissionChange()
    }

    /// Synchronous cancellation seals a reserved-but-not-started branch as well.
    func cancelRun(_ owner: NativeChatRunOwner) {
        guard activeRuns[owner.threadID] == owner, let entry = runtimeCleanups[owner] else { return }
        entry.cancellationRequested = true
        entry.prepared.requestCancellation()
        if entry.producer == .reserved { entry.producer = .sealed }
        runTasks[owner]?.cancel()
        beginRuntimeCleanup(owner, entry: entry)
        noteBranchAdmissionChange()
    }

    func canStartRun(threadID: UUID) -> Bool {
        !archivedChatIDs.contains(threadID) && canChangeListFlags(threadID: threadID)
    }

    func canChangeListFlags(threadID: UUID) -> Bool {
        _ = branchAdmissionRevision
        return canMutate && activeRuns[threadID] == nil &&
            !listFlagChanges.contains(threadID) &&
            !runtimeCleanups.keys.contains(where: { $0.threadID == threadID }) &&
            !deletingThreads.contains(threadID) && !hasPendingBranchOperation(sourceThreadID: threadID)
    }

    func runtimeCleanupState(threadID: UUID) -> NativeRuntimeCleanupState? {
        _ = branchAdmissionRevision
        let entries = runtimeCleanups.filter { $0.key.threadID == threadID }.map(\.value)
        guard !entries.isEmpty else { return nil }
        if entries.contains(where: { $0.state == .ownershipUnknown }) { return .ownershipUnknown }
        if entries.contains(where: { $0.state != .settled || $0.acknowledgmentPending || ($0.producer != .joined && $0.producer != .sealed) }) { return .pending }
        return .settled
    }

    private func beginRuntimeCleanup(_ owner: NativeChatRunOwner, entry: RuntimeCleanupEntry) {
        guard runtimeCleanups[owner] === entry, entry.watcher == nil else { return }
        entry.watcher = Task { [self, entry] in
            while runtimeCleanups[owner] === entry {
                await observeRuntimeCleanup(owner, entry: entry)
                releaseRun(owner)
                guard entry.state == .pending || entry.acknowledgmentPending,
                      runtimeCleanups[owner] === entry else { break }
                do { try await Task.sleep(for: .milliseconds(50)) } catch { break }
            }
            entry.watcher = nil
        }
    }

    private func observeRuntimeCleanup(_ owner: NativeChatRunOwner, entry: RuntimeCleanupEntry) async {
        guard runtimeCleanups[owner] === entry else { return }
        let value = await entry.prepared.cleanup(entry.cancellationRequested ? .cancel : .finish)
        guard runtimeCleanups[owner] === entry else { return }
        if entry.state != .ownershipUnknown, entry.state != .settled, entry.state != value {
            entry.state = value
            noteBranchAdmissionChange()
        }
    }

    private func producerHasJoinedOrSealed(_ owner: NativeChatRunOwner) -> Bool {
        guard let entry = runtimeCleanups[owner] else { return true }
        return entry.producer == .joined || entry.producer == .sealed
    }

    func isCurrent(_ owner: NativeChatRunOwner) -> Bool { activeRuns[owner.threadID] == owner }

    func requiresTerminalization(_ owner: NativeChatRunOwner) -> Bool {
        guard activeRuns[owner.threadID] == owner, let context = runContexts[owner] else { return false }
        return document?.threads.first(where: { $0.id == owner.threadID })?.executions.contains(
            context.runningExecution
        ) == true
    }

    func releaseRun(_ owner: NativeChatRunOwner) {
        var finalContextAccounting: NativeRuntimeContextAccountingSnapshot?
        if activeRuns[owner.threadID] == owner, runTasks[owner] == nil,
           finalizations[owner] == nil, retainedTerminals[owner] == nil, terminalPreparationTasks[owner] == nil,
           retainedCompletions[owner] == nil, recoveryPending?.purpose.runOwner != owner,
           toolHistoryOperations[owner] == nil, browserRendererObservations[owner] == nil,
           responseSessions[owner]?.checkpointTask == nil,
           responseSessions[owner]?.checkpoint == nil {
            if let context = runContexts[owner] {
                if !provenUnpersistedRuns.contains(owner) {
                    let persisted = document?.threads.first(where: { $0.id == owner.threadID })?
                        .executions.first(where: { $0.executionID == context.runningExecution.executionID })
                    guard let persisted, persisted.status != .running else { return }
                }
            }
            if let entry = runtimeCleanups[owner] {
                guard entry.producer == .joined || entry.producer == .sealed,
                      entry.state == .settled else { return }
                guard entry.prepared.acknowledgeCleanup() else {
                    if !entry.acknowledgmentPending { entry.acknowledgmentPending = true; noteBranchAdmissionChange() }
                    beginRuntimeCleanup(owner, entry: entry)
                    return
                }
                finalContextAccounting = entry.prepared.contextAccountingSnapshot()
                runtimeCleanups.removeValue(forKey: owner)
                entry.watcher?.cancel(); entry.watcher = nil
                entry.retainedLibrary = nil
            }
            responseClosedOwners.remove(owner)
            responseSessions.removeValue(forKey: owner)?.timer?.cancel()
            activeRuns.removeValue(forKey: owner.threadID)
            runContexts.removeValue(forKey: owner)
            toolPublications.removeValue(forKey: owner)?.retire()
            provenUnpersistedRuns.remove(owner)
            unresolvedStartOwners.remove(owner)
            frozenTerminalOwners.remove(owner)
            shutdownInterruptedOwners.remove(owner)
            userStoppedOwners.remove(owner)
            runPublicationFences.removeValue(forKey: owner)?.revoke()
            noteBranchAdmissionChange()
            thawCancelledShutdownIfSettled()
            // Presentation only, after release is complete.
            producerPane(for: owner)?.libraryDidReleaseRun(owner, contextAccounting: finalContextAccounting)
            if let background = backgroundRuns.removeValue(forKey: owner) { detach(background) }
        }
    }

    private func thawCancelledShutdownIfSettled() {
        guard state == .shuttingDown, let shutdownID, cancelledShutdownID == shutdownID,
              canThawShutdown else { return }
        // Legacy recovery has no writer retry that clears this flag. Reconcile
        // it only after ALL captured storage and runtime obligations are gone.
        // A native cleanup transition alone cannot establish that condition.
        if !supportsResponseCheckpoints { isWriteRecoveryRequired = false }
        guard !isWriteRecoveryRequired else { return }
        frozenTerminalOwners.removeAll()
        // Archive presentation deliberately has no mutable ordinary document.
        // A cancelled Quit must restore the already-published read-only view
        // rather than treating that absence as an unfinished initial load.
        state = document != nil ? .ready : .loading
    }

    func beginShutdown(attemptID: UUID = UUID()) {
        guard state != .shuttingDown || shutdownID != attemptID else { return }
        shutdownID = attemptID
        cancelledShutdownID = nil
        guard state != .shuttingDown else { return }
        // Refuse any page that began before this shutdown boundary. Keep the
        // enrolled source alive so a cancelled Quit can issue fresh reads.
        archiveReadLifecycleID = UUID()
        invalidateContextSources()
        // Quit interrupts live replies; a prior Stop or admitted outcome keeps its exact meaning.
        shutdownInterruptedOwners.formUnion(activeRuns.values.filter { owner in
            producerPane(for: owner)?.state == .running(requestID: owner.requestID) &&
                runtimeCleanups[owner]?.cancellationRequested != true && runTasks[owner]?.isCancelled != true &&
                retainedTerminals[owner] == nil && terminalPreparationTasks[owner] == nil &&
                finalizations[owner] == nil && retainedCompletions[owner] == nil
        })
        for owner in Array(activeRuns.values) {
            freezeResponse(owner: owner)
            cancelRun(owner)
        }
        frozenTerminalOwners.formUnion(activeRuns.values)
        state = .shuttingDown
        runPublicationFences.values.forEach { $0.revoke() }
        retainedCompletions.values.forEach { $0.fence?.revoke() }
        if supportsResponseCheckpoints { runTasks.values.forEach { $0.cancel() } }
        branchConfirmations.removeAll()
        pendingBranchOperations.values.forEach { $0.cancel() }
        prunePanes()
        shutdownInvalidationTasks = panes.values.compactMap(\.value).map {
            $0.invalidateForShutdown()
        }
    }

    func cancelShutdown(attemptID: UUID? = nil) {
        guard state == .shuttingDown, let currentID = shutdownID,
              attemptID == nil || attemptID == currentID else { return }
        cancelledShutdownID = currentID
        guard shutdownThawTask == nil else { return }
        if canThawShutdown, !isWriteRecoveryRequired {
            thawCancelledShutdownIfSettled()
            return
        }
        shutdownThawTask = Task { [self] in
            let drained = await drainShutdown()
            shutdownThawTask = nil
            guard shutdownID == currentID, cancelledShutdownID == currentID else {
                if let pending = cancelledShutdownID, pending == shutdownID { cancelShutdown(attemptID: pending) }
                return
            }
            // Storage recovery owns its own failure flag. A pending native
            // process is not evidence that saving failed.
            if !drained, !retainedTerminals.isEmpty || !retainedCompletions.isEmpty ||
                recoveryPending != nil || !unresolvedStartOwners.isEmpty {
                isWriteRecoveryRequired = true
            }
            guard drained else { return }
            thawCancelledShutdownIfSettled()
        }
    }

    /// The device coordinator owns this join after a cancelled native Quit.
    /// A factory-produced service frozen before first load resumes in .loading.
    func cancelShutdownAndWait(attemptID: UUID? = nil) async -> Bool {
        let captured = attemptID ?? shutdownID
        cancelShutdown(attemptID: captured)
        while let task = shutdownThawTask {
            await task.value
            guard shutdownID == captured else { return false }
        }
        return shutdownID == captured && (state == .ready || state == .loading)
    }

    func drainShutdown() async -> Bool {
        if let task = recoveryRetryTask { await task.value }
        if let task = recoveryLoadTask { await task.value }
        guard await recoverPendingWrites() else { return false }
        let invalidations = shutdownInvalidationTasks
        for invalidation in invalidations { await invalidation.value }
        shutdownInvalidationTasks.removeAll()
        prunePanes()
        for pane in panes.values.compactMap(\.value) { await pane.drain().value }
        let pendingBranches = Array(pendingBranchOperations.values)
        for operation in pendingBranches { await operation.value }
        guard await recoverPendingWrites() else { return false }
        guard await drain() else { return false }
        let standaloneRuns = Array(adoptedStandaloneRuntimeRuns.values)
        for run in standaloneRuns {
            guard run.drainForShutdown() else { return false }
            let key = ObjectIdentifier(run)
            if adoptedStandaloneRuntimeRuns[key] === run {
                adoptedStandaloneRuntimeRuns.removeValue(forKey: key)
            }
        }
        if !ordinaryMutationAdmissions.isEmpty {
            await withCheckedContinuation { ordinaryMutationDrainWaiters.append($0) }
        }
        if lifecycleOperationCount > 0 {
            await withCheckedContinuation { lifecycleDrainWaiters.append($0) }
        }
        if storageOperationCount > 0 {
            await withCheckedContinuation { storageDrainWaiters.append($0) }
        }
        return canThawShutdown
    }

    var nativeQuitRefusalReason: String? {
        switch state {
        case .loading:
            return "Chat history is still loading. Wait for it to finish, then try Quit again."
        case .failed:
            return "Chat history is unavailable. Keep Fusion open and use the chat history recovery notice before trying Quit again."
        case .shuttingDown:
            return "Chat history is already closing. Wait for that Quit attempt to finish or cancel it, then try again."
        case .ready:
            return nil
        }
    }

    func prepareForNativeQuit() -> NativeQuitPreparation? {
        guard state == .ready else { return nil }
        let attempt = QuitAttempt(generation: generation)
        let id = UUID()
        return NativeQuitPreparation(
            hasUnsavedChanges: false,
            isCurrent: { [weak self, attempt] in
                guard let self else { return false }
                return attempt.frozen ? self.state == .shuttingDown && self.shutdownID == id :
                    (self.state == .ready && self.generation == attempt.generation)
            },
            freeze: { [weak self, attempt] in
                guard let self, !attempt.frozen,
                      self.state == .ready, self.generation == attempt.generation else { return false }
                self.beginShutdown(attemptID: id)
                attempt.frozen = true
                return true
            },
            cancel: { [weak self, attempt] in
                guard let self, attempt.frozen else { return }
                attempt.frozen = false
                self.cancelShutdown(attemptID: id)
            },
            drain: { [weak self, attempt] in
                guard let self, attempt.frozen, self.state == .shuttingDown, self.shutdownID == id else { return false }
                return await self.drainShutdown() && self.state == .shuttingDown && self.shutdownID == id
            }
        )
    }

    private var canThawShutdown: Bool {
        activeRuns.isEmpty && runTasks.isEmpty && runJoinTasks.isEmpty && runtimeCleanups.isEmpty &&
            adoptedStandaloneRuntimeRuns.isEmpty && finalizations.isEmpty && retainedTerminals.isEmpty &&
            terminalPreparationTasks.isEmpty &&
            pendingBranchOperations.isEmpty && ordinaryMutationAdmissions.isEmpty &&
            lifecycleOperationCount == 0 && storageOperationCount == 0 &&
            shutdownInvalidationTasks.isEmpty && recoveryPending == nil && retainedCompletions.isEmpty &&
            recoveryLoadTask == nil && recoveryRetryTask == nil && unresolvedStartOwners.isEmpty &&
            responseSessions.isEmpty
    }

    private func admitCompletion(
        text: String,
        finishReason: String?,
        usage: NativeRuntimeTokenUsage?,
        owner: NativeChatRunOwner,
        fileAssistance: NativeChatFileAssistanceMarker? = nil,
        memoryCitation: NativeMemoryCitationReceipt? = nil,
        reasoning: String? = nil,
        localTaskHandoff: String? = nil,
        publicationFence: NativeWorkspacePublicationFence? = nil
    ) throws -> Task<NativeChatThreadRecord, Error> {
        if let publicationFence, !publicationFence.authorize(grantID: publicationFence.grantID) {
            throw NativeRuntimeError.cancelled
        }
        guard state == .ready, !deletingThreads.contains(owner.threadID),
              responseSessions[owner]?.failed != true,
              activeRuns[owner.threadID] == owner,
              let context = runContexts[owner], finalizations[owner] == nil, retainedCompletions[owner] == nil,
              retainedTerminals[owner] == nil else {
            throw state == .shuttingDown ? NativeChatLibraryServiceError.shuttingDown
                : NativeChatLibraryServiceError.staleSelection
        }
        let current = try readyDocument(allowRecoveryBlocked: true), thread = try currentThread(owner.threadID, in: current)
        guard thread.executions.contains(context.runningExecution) else {
            throw NativeChatLibraryServiceError.inconsistentSnapshot
        }
        let completedAt = max(
            try NativeChatMessageRecord.milliseconds(now()),
            context.runningExecution.startedAtMilliseconds
        )
        let assistant = try NativeChatMessageRecord(
            id: context.assistantMessageID,
            role: .assistant,
            content: text,
            createdAt: nextMessageDate(for: thread),
            fileAssistance: fileAssistance, memoryCitation: localCitationStore == nil ? memoryCitation : nil,
            reasoning: reasoning
        ).attachingLocalTaskHandoff(localTaskHandoff.flatMap {
            NativeChatLocalTaskHandoff(threadID: owner.threadID, text: $0)
        })
        let pendingCitation: PendingLocalCitation?
        if let memoryCitation, localCitationStore != nil {
            pendingCitation = PendingLocalCitation(key: .init(threadID: owner.threadID, messageID: assistant.id),
                receipt: memoryCitation, createdAt: Date(timeIntervalSince1970: Double(completedAt) / 1_000),
                epoch: localCitationSnapshot?.epoch)
        } else { pendingCitation = nil }
        let persistedUsage = try usage.map {
            try NativeChatTokenUsage(
                inputTokens: $0.inputTokens,
                outputTokens: $0.outputTokens,
                totalTokens: $0.totalTokens
            )
        }
        let completed = try context.runningExecution.transitioning(
            status: .complete,
            assistantMessageID: assistant.id,
            completedAtMilliseconds: completedAt,
            finishReason: finishReason,
            tokenUsage: persistedUsage
        )
        freezeResponse(owner: owner)
        let token = UUID()
        let payload = FinalizationPayload.completion(assistant: assistant, execution: completed)
        let mutation = NativeChatStorageMutation.completeExecution(
            threadID: owner.threadID, expectedThreadRevision: thread.revision,
            expectedRunning: context.runningExecution, assistantMessage: assistant,
            completedExecution: completed,
            updatedAt: Date(timeIntervalSince1970: Double(completedAt) / 1_000),
            expectedGeneration: current.generation)
        let recoveryOperation: RecoveryOperation?
        if supportsResponseCheckpoints {
            guard let fence = publicationFence ?? runPublicationFences[owner] else {
                throw NativeChatLibraryServiceError.staleSelection
            }
            let operation = RecoveryOperation(draft: .ordinary(mutation, linkedPhoneOrigin: context.linkedPhoneOrigin),
                                              purpose: .completion(owner, token), fence: fence,
                                              capturedThread: thread, localCitation: pendingCitation)
            retainedCompletions[owner] = operation
            recoveryOperation = operation
        } else { recoveryOperation = nil }
        let task = Task { [self] () throws -> NativeChatThreadRecord in
            defer { finishFinalization(owner, token: token) }
            if let recoveryOperation {
                try await settleResponseCheckpoint(owner: owner)
                let result = try await executeRecovery(recoveryOperation)
                let saved = try resultThread(owner.threadID, in: result.document)
                onCompletedReply?(ownerID, owner.threadID, owner.requestID)
                return saved
            }
            let mutationID = try await mintMutationID()
            let authorization = try publicationFence.map {
                try NativeChatCompletionAuthorization(profileID: ownerID, owner: owner,
                    mutationID: mutationID, mutation: mutation, fence: $0)
            }
            _ = await stageLocalCitation(pendingCitation, fence: publicationFence)
            let result = try await commitLifecycle(mutation, mutationID: mutationID,
                owner: owner, token: token, authorization: authorization)
            let saved = try resultThread(owner.threadID, in: result.document)
            onCompletedReply?(ownerID, owner.threadID, owner.requestID)
            return saved
        }
        finalizations[owner] = FinalizationEntry(token: token, payload: payload, task: task)
        return task
    }

    private func admitTerminal(
        owner: NativeChatRunOwner,
        status: NativeChatExecutionStatus,
        failureCode: NativeChatExecutionFailureCode?, failureDiagnostic: NativeChatFailureDiagnostic? = nil,
        unfinishedReasoning: String? = nil
    ) throws -> Task<NativeChatThreadRecord, Error> {
        guard status == .cancelled || status == .error,
              activeRuns[owner.threadID] == owner,
              runContexts[owner] != nil, finalizations[owner] == nil else {
            throw NativeChatLibraryServiceError.staleSelection
        }
        let ordinarilyAdmitted = state == .ready && !deletingThreads.contains(owner.threadID)
        guard ordinarilyAdmitted || frozenTerminalOwners.contains(owner) else {
            throw state == .shuttingDown ? NativeChatLibraryServiceError.shuttingDown
                : NativeChatLibraryServiceError.staleSelection
        }
        try retainTerminalIntent(owner: owner, status: status, failureCode: failureCode, failureDiagnostic: failureDiagnostic, unfinishedReasoning: unfinishedReasoning)
        return try retryRetainedTerminal(owner: owner)
    }

    private func retainTerminalIntent(owner: NativeChatRunOwner, status: NativeChatExecutionStatus,
                                      failureCode: NativeChatExecutionFailureCode?, failureDiagnostic: NativeChatFailureDiagnostic? = nil,
                                      unfinishedReasoning: String? = nil) throws {
        guard status == .cancelled || status == .error, isCurrent(owner),
              let context = runContexts[owner], retainedTerminals[owner] == nil else {
            throw NativeChatLibraryServiceError.staleSelection
        }
        let current = document.flatMap { document in
            document.threads.first(where: { $0.id == owner.threadID }).map { (document, $0) }
        }
        guard let (document, thread) = current,
              thread.executions.contains(context.runningExecution) else {
            throw NativeChatLibraryServiceError.inconsistentSnapshot
        }
        let completedAt = max(
            try NativeChatMessageRecord.milliseconds(now()),
            context.runningExecution.startedAtMilliseconds
        )
        let interrupted = status == .cancelled && shutdownInterruptedOwners.contains(owner)
            && !userStoppedOwners.contains(owner)
        let terminalCode: NativeChatExecutionFailureCode? = switch status {
        case .cancelled: interrupted ? .appRestart : (userStoppedOwners.contains(owner) ? .userStopped : nil)
        case .error: failureCode ?? .responseFailure
        default: nil
        }
        let terminal = try context.runningExecution.transitioning(
            status: interrupted ? .interrupted : status,
            completedAtMilliseconds: completedAt,
            failureCode: terminalCode,
            failureDiagnostic: status == .error ? failureDiagnostic : nil,
            unfinishedReasoning: unfinishedReasoning
        )
        let mutation: NativeChatStorageMutation
        if interrupted {
            mutation = .interruptExecution(threadID: owner.threadID,
                expectedThreadRevision: thread.revision, expectedRunning: context.runningExecution,
                interruptedExecution: terminal,
                updatedAt: Date(timeIntervalSince1970: Double(completedAt) / 1_000),
                expectedGeneration: document.generation)
        } else {
            mutation = .terminalExecution(threadID: owner.threadID,
                expectedThreadRevision: thread.revision, expectedRunning: context.runningExecution,
                terminalExecution: terminal,
                updatedAt: Date(timeIntervalSince1970: Double(completedAt) / 1_000),
                expectedGeneration: document.generation)
        }
        let token = UUID()
        retainedTerminals[owner] = RetainedTerminal(
            token: token,
            payload: .terminal(execution: terminal),
            mutation: mutation,
            mutationID: nil,
            capturedThread: supportsResponseCheckpoints ? thread : nil,
            toolDeliveries: toolPublications[owner]?.seal() ?? [:]
        )
        if supportsResponseCheckpoints, let retained = retainedTerminals[owner] {
            // Capture semantic bytes synchronously, before the task waits for a checkpoint.
            retainedTerminals[owner]?.recoveryOperation = try RecoveryOperation(
                draft: terminalResponseDraft(retained.mutation, owner: owner),
                purpose: .terminal(owner, token), capturedThread: thread)
        }
    }

    private func retryRetainedTerminal(
        owner: NativeChatRunOwner
    ) throws -> Task<NativeChatThreadRecord, Error> {
        guard activeRuns[owner.threadID] == owner,
              let retained = retainedTerminals[owner],
              finalizations[owner] == nil else {
            throw NativeChatLibraryServiceError.staleSelection
        }
        let task = Task { [self] () throws -> NativeChatThreadRecord in
            do {
                let result: NativeChatStorageMutationResult
                if supportsResponseCheckpoints {
                    try await settleResponseCheckpoint(owner: owner)
                    try await settleTerminalToolHistory(owner: owner, token: retained.token)
                    let operation = try retainedTerminals[owner]?.recoveryOperation ?? RecoveryOperation(
                        draft: recoveryDraft(retained.mutation), purpose: .terminal(owner, retained.token),
                        capturedThread: retained.capturedThread)
                    retainedTerminals[owner]?.recoveryOperation = operation
                    result = try await executeRecovery(operation)
                } else {
                let mutationID: NativeChatMutationID
                if let retainedID = retainedTerminals[owner]?.mutationID {
                    mutationID = retainedID
                } else {
                    let minted = try await mintMutationID()
                    guard retainedTerminals[owner]?.token == retained.token else {
                        throw NativeChatLibraryServiceError.staleSelection
                    }
                    retainedTerminals[owner]?.mutationID = minted
                    mutationID = minted
                }
                result = try await commitLifecycle(
                    retained.mutation,
                    mutationID: mutationID,
                    owner: owner,
                    token: retained.token
                )
                }
                let thread = try resultThread(owner.threadID, in: result.document)
                guard case .terminal(let expected) = retained.payload,
                      thread.executions.contains(expected) else {
                    throw NativeChatLibraryServiceError.inconsistentSnapshot
                }
                finishRetainedTerminal(owner, token: retained.token)
                return thread
            } catch {
                finishFinalization(owner, token: retained.token)
                throw error
            }
        }
        finalizations[owner] = FinalizationEntry(
            token: retained.token,
            payload: retained.payload,
            task: task
        )
        return task
    }

    /// These writes cannot authorize a tool or vendor continuation. They are
    /// prerequisites of the exact retained terminal, using evidence frozen
    /// before its first await and existing writer/record successor checks.
    private func settleTerminalToolHistory(owner: NativeChatRunOwner, token: UUID) async throws {
        guard let retained = retainedTerminals[owner], retained.token == token else {
            throw NativeChatLibraryServiceError.staleSelection
        }
        guard !retained.toolDeliveries.isEmpty else { return }
        guard let publication = toolPublications[owner] else {
            throw NativeChatLibraryServiceError.inconsistentSnapshot
        }
        for callID in retained.toolDeliveries.keys.sorted() {
            guard isCurrent(owner), retainedTerminals[owner]?.token == token else {
                throw NativeChatLibraryServiceError.staleSelection
            }
            if let operation = retainedTerminals[owner]?.toolRecoveryOperations[callID] {
                _ = try await executeRecovery(operation)
                continue
            }
            guard let terminal = retainedTerminals[owner]?.recoveryOperation,
                  !terminal.hasStorageAdmission, terminal.sealedDraft == nil,
                  let current = document,
                  let thread = current.threads.first(where: { $0.id == owner.threadID }),
                  let captured = terminal.capturedThread, Self.sameExceptTitle(captured, thread),
                  let context = runContexts[owner], thread.executions.contains(context.runningExecution),
                  let evidence = retained.toolDeliveries[callID] else {
                throw NativeChatLibraryServiceError.inconsistentSnapshot
            }
            // A refused begin creates no record. A committed in-flight begin
            // has already been joined and incorporated by the checkpoint wait.
            guard let prior = thread.toolHistory?.records.first(where: {
                $0.executionID == owner.requestID && $0.callID == callID
            }) else { continue }
            guard prior.toolName == evidence.toolName, prior.relativePath == evidence.relativePath else {
                throw NativeChatLibraryServiceError.inconsistentSnapshot
            }
            guard prior.delivery == .pending else { continue }
            let record: NativeChatToolRecord
            if prior.outcome == nil {
                guard case .terminal(let execution) = retained.payload else {
                    throw NativeChatLibraryServiceError.inconsistentSnapshot
                }
                let unknown = try NativeChatToolOutcome(status: .unknown,
                    observedAtMilliseconds: max(prior.requestedAtMilliseconds, execution.completedAtMilliseconds ?? 0))
                record = try prior.recording(outcome: unknown).resolving(delivery: evidence.delivery)
            } else { record = try prior.resolving(delivery: evidence.delivery) }
            let operation = RecoveryOperation(draft: .tool(threadID: owner.threadID,
                expectedThreadRevision: thread.revision, record: record, updatedAt: now(),
                expectedGeneration: current.generation),
                purpose: .terminalTool(owner, token, callID), fence: publication.retentionFence,
                capturedThread: thread)
            retainedTerminals[owner]?.toolRecoveryOperations[callID] = operation
            _ = try await executeRecovery(operation)
        }
    }

    private func commitLifecycle(
        _ mutation: NativeChatStorageMutation,
        mutationID: NativeChatMutationID,
        owner: NativeChatRunOwner,
        token: UUID,
        authorization: NativeChatCompletionAuthorization? = nil
    ) async throws -> NativeChatStorageMutationResult {
        guard activeRuns[owner.threadID] == owner,
              finalizations[owner]?.token == token,
              mutation.threadID == owner.threadID,
              mutation.executionID == owner.requestID else {
            throw NativeChatLibraryServiceError.staleSelection
        }
        let result = try await performStorageMutation(mutation, mutationID: mutationID, authorization: authorization)
        let published = try publishCommitted(result.document, authorization: authorization)
        return .init(document: published, receipt: result.receipt, replayed: result.replayed)
    }

    private func commitAdmittedDelete(
        _ mutation: NativeChatStorageMutation
    ) async throws -> NativeChatStorageMutationResult {
        guard mutation.kind == .deleteThread,
              deletingThreads.contains(mutation.threadID),
              state == .ready || state == .shuttingDown else {
            throw NativeChatLibraryServiceError.staleConfirmation
        }
        let mutationID = try await mintMutationID()
        let result = try await performStorageMutation(mutation, mutationID: mutationID)
        let published = try publishCommitted(result.document)
        return .init(document: published, receipt: result.receipt, replayed: result.replayed)
    }

    private func commit(
        _ mutation: NativeChatStorageMutation,
        admission: UUID,
        mutationID suppliedMutationID: NativeChatMutationID? = nil
    ) async throws -> NativeChatStorageMutationResult {
        let identity: NativeChatMutationID
        if let suppliedMutationID { identity = suppliedMutationID }
        else { identity = try await mintMutationID() }
        try validateOrdinaryMutation(admission, mutation: mutation)
        let result = try await performStorageMutation(mutation, mutationID: identity)
        let published = try publishCommitted(result.document)
        return NativeChatStorageMutationResult(
            document: published,
            receipt: result.receipt,
            replayed: result.replayed
        )
    }

    private func commitExecutionStart(
        _ mutation: NativeChatStorageMutation,
        mutationID: NativeChatMutationID?,
        owner: NativeChatRunOwner
    ) async throws -> NativeChatStorageMutationResult {
        guard (mutation.kind == .beginExecution || mutation.kind == .startExecution),
              mutation.threadID == owner.threadID,
              mutation.executionID == owner.requestID,
              state == .ready,
              !deletingThreads.contains(owner.threadID),
              activeRuns[owner.threadID] == owner,
              runContexts[owner]?.runningExecution.executionID == owner.requestID else {
            throw state == .shuttingDown ? NativeChatLibraryServiceError.shuttingDown
                : NativeChatLibraryServiceError.staleSelection
        }
        if supportsResponseCheckpoints {
            let origin = runContexts[owner]?.linkedPhoneOrigin
            return try await executeRecovery(RecoveryOperation(draft: .ordinary(mutation, linkedPhoneOrigin: origin),
                purpose: .start(owner), capturedThread: document?.threads.first(where: { $0.id == owner.threadID })))
        }
        guard let mutationID else { throw NativeChatLibraryError.unsupportedSchema }
        let result = try await performStorageMutation(mutation, mutationID: mutationID)
        let published = try publishCommitted(result.document)
        return .init(document: published, receipt: result.receipt, replayed: result.replayed)
    }

    /// A failed storage call does not by itself prove whether its execution
    /// start reached durable storage. A fresh, exact readback is the only
    /// authority that may make the reservation releasable. Any unavailable or
    /// internally inconsistent readback leaves the immutable context retained
    /// and the thread locked for later recovery.
    private func classifyFailedExecutionStart(_ context: NativeChatRunContext) async {
        let owner = context.owner
        guard activeRuns[owner.threadID] == owner, runContexts[owner] == context else { return }
        if supportsResponseCheckpoints, recoveryPending?.purpose.runOwner == owner { return }
        let readBack = await executionStartReadBack(context)
        guard isCurrent(owner), runContexts[owner] == context else { return }
        switch readBack {
        case .absent:
            provenUnpersistedRuns.insert(owner)
            unresolvedStartOwners.remove(owner)
        case .running:
            break
        case .unresolved:
            if supportsResponseCheckpoints {
                unresolvedStartOwners.insert(owner)
                isWriteRecoveryRequired = true
            }
        }
    }

    private func resolveCapturedRunForDelete(_ owner: NativeChatRunOwner) async -> Bool {
        guard activeRuns[owner.threadID] == owner,
              runTasks[owner] == nil, finalizations[owner] == nil,
              retainedTerminals[owner] == nil,
              let context = runContexts[owner] else { return false }
        switch await executionStartReadBack(context) {
        case .absent:
            provenUnpersistedRuns.insert(owner)
            releaseRun(owner)
            return activeRuns[owner.threadID] != owner && runContexts[owner] == nil
        case .running:
            do {
                _ = try await terminalizeExecution(owner: owner, status: .cancelled)
                return activeRuns[owner.threadID] != owner && runContexts[owner] == nil
            } catch {
                return false
            }
        case .unresolved:
            return false
        }
    }

    private func deleteDrainFailure(
        for frozen: NativeChatThreadRecord,
        contexts: [NativeChatRunContext]
    ) async -> NativeChatLibraryServiceError {
        if let cleanup = runtimeCleanupState(threadID: frozen.id) {
            if cleanup == .ownershipUnknown { return .runtimeCleanupUnknown }
            if cleanup == .pending { return .runtimeCleanupPending }
        }
        do {
            let readBack = try publishCommitted(try await trackedStorageLoad())
            if let changed = readBack.threads.first(where: { $0.id == frozen.id }),
               changed != frozen,
               !Self.isExactRunningStartEvolution(from: frozen, to: changed, contexts: contexts) {
                return .staleConfirmation
            }
        } catch {
            // An unavailable failure-classification readback cannot authorize
            // deletion or weaken the retained owner.
        }
        return .terminalPersistenceFailed
    }

    private static func isExactRunningStartEvolution(
        from frozen: NativeChatThreadRecord,
        to current: NativeChatThreadRecord,
        contexts: [NativeChatRunContext]
    ) -> Bool {
        do {
            var expected = frozen
            for context in contexts.sorted(by: {
                $0.runningExecution.startedAtMilliseconds < $1.runningExecution.startedAtMilliseconds
            }) where !expected.executions.contains(where: {
                $0.executionID == context.runningExecution.executionID
            }) {
                let updatedAt = Date(
                    timeIntervalSince1970: Double(context.runningExecution.startedAtMilliseconds) / 1_000
                )
                if let user = context.userMessage {
                    expected = try expected.beginningExecution(
                        userMessage: user,
                        execution: context.runningExecution,
                        updatedAt: updatedAt
                    )
                } else {
                    expected = try expected.startingExecution(
                        context.runningExecution,
                        updatedAt: updatedAt
                    )
                }
            }
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            return try encoder.encode(current) == encoder.encode(expected)
        } catch {
            return false
        }
    }

    private func executionStartReadBack(
        _ context: NativeChatRunContext
    ) async -> ExecutionStartReadBack {
        do {
            let loaded = try await trackedStorageLoad()
            if let current = document, loaded.generation < current.generation { return .unresolved }
            let readBack = try publishCommitted(loaded)
            guard let thread = readBack.threads.first(where: { $0.id == context.owner.threadID }) else {
                return .unresolved
            }
            if let execution = thread.executions.first(where: {
                $0.executionID == context.runningExecution.executionID
            }) {
                guard execution == context.runningExecution else { return .unresolved }
                if let user = context.userMessage,
                   !thread.messages.contains(user) { return .unresolved }
                return .running
            }
            if let user = context.userMessage,
               thread.messages.contains(where: { $0.id == user.id }) { return .unresolved }
            return .absent
        } catch {
            // Readback uncertainty deliberately retains the reservation and
            // context so Quit, delete, and same-thread admission fail closed.
            return .unresolved
        }
    }

    private func admitOrdinaryMutation() throws -> UUID {
        guard state == .ready else {
            throw state == .shuttingDown ? NativeChatLibraryServiceError.shuttingDown : .notReady
        }
        var admission = UUID()
        while !ordinaryMutationAdmissions.insert(admission).inserted { admission = UUID() }
        return admission
    }

    private func validateOrdinaryMutation(
        _ admission: UUID,
        mutation: NativeChatStorageMutation
    ) throws {
        guard ordinaryMutationAdmissions.contains(admission), state == .ready else {
            throw state == .shuttingDown ? NativeChatLibraryServiceError.shuttingDown : .notReady
        }
        let conflictsWithDelete: Bool
        if case .branch(let intent) = mutation {
            conflictsWithDelete = deletingThreads.contains(intent.sourceThreadID)
        } else {
            conflictsWithDelete = deletingThreads.contains(mutation.threadID)
        }
        guard !conflictsWithDelete else { throw NativeChatLibraryServiceError.threadNotFound }
    }

    private func finishOrdinaryMutation(_ admission: UUID) {
        defer { thawCancelledShutdownIfSettled() }
        guard ordinaryMutationAdmissions.remove(admission) != nil,
              ordinaryMutationAdmissions.isEmpty else { return }
        let waiters = ordinaryMutationDrainWaiters
        ordinaryMutationDrainWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func mintMutationID() async throws -> NativeChatMutationID {
        if usesFolderStorage {
            guard folderMutationSequence < UInt64.max else { throw NativeChatLibraryError.revisionOverflow }
            folderMutationSequence += 1
            return try NativeChatMutationID(sequence: folderMutationSequence)
        }
        return try await profile.mintChatMutationID(for: ownerID)
    }

    private enum RecoveryPurpose {
        case start(NativeChatRunOwner)
        case completion(NativeChatRunOwner, UUID), terminal(NativeChatRunOwner, UUID)
        case checkpoint(NativeChatRunOwner), toolHistory(NativeChatRunOwner)
        case terminalTool(NativeChatRunOwner, UUID, String)

        var runOwner: NativeChatRunOwner {
            switch self {
            case .start(let owner), .completion(let owner, _), .terminal(let owner, _), .checkpoint(let owner), .toolHistory(let owner), .terminalTool(let owner, _, _): owner
            }
        }
    }

    private final class RecoveryOperation {
        let id = UUID()
        let capturedDraft: NativeChatRunMutationDraft
        var capturedThread: NativeChatThreadRecord?
        var sealedBase: NativeChatLibraryDocument?
        var sealedDraft: NativeChatRunMutationDraft?
        var draft: NativeChatRunMutationDraft { sealedDraft ?? capturedDraft }
        let purpose: RecoveryPurpose
        let fence: NativeWorkspacePublicationFence?
        let localCitation: PendingLocalCitation?
        var stagedCitationEpoch: UUID?
        var citationStagingAttempted = false
        var folderMutationID: NativeChatMutationID?
        var hasStorageAdmission: Bool { folderMutationID != nil }
        var result: NativeChatStorageMutationResult?
        var flight: Task<NativeChatStorageMutationResult, Error>?
        // Covers waiting for the shared lane as well as the writer flight.
        var toolHistoryTask: Task<NativeChatToolRecord, Error>?
        var flightID: UUID?
        var abandoned = false
        var settled = false
        var rejection: Error?
        var completionPayload: FinalizationPayload? {
            guard case .ordinary(.completeExecution(_, _, _, let assistant, let execution, _, _), _) = draft else { return nil }
            return .completion(assistant: assistant, execution: execution)
        }
        init(draft: NativeChatRunMutationDraft, purpose: RecoveryPurpose,
             fence: NativeWorkspacePublicationFence? = nil, capturedThread: NativeChatThreadRecord? = nil,
             localCitation: PendingLocalCitation? = nil) {
            self.capturedDraft = draft; self.purpose = purpose; self.fence = fence
            self.capturedThread = capturedThread
            self.localCitation = localCitation
        }
    }

    /// Seal current storage preconditions before the first grant/admission. Only
    /// a title change may have intervened: all messages, execution records,
    /// snapshots and provenance must still have their exact captured JSON bytes.
    /// After admission even an uncertain operation can never be resealed.
    private func sealRecoveryDraft(_ operation: RecoveryOperation) throws {
        guard operation.sealedDraft == nil else { return }
        guard !operation.hasStorageAdmission else { throw NativeChatLibraryServiceError.inconsistentSnapshot }
        guard let source = operation.capturedThread, let current = document,
              let fresh = current.threads.first(where: { $0.id == source.id }),
              fresh.revision >= source.revision, fresh.updatedAtMilliseconds >= source.updatedAtMilliseconds else {
            throw NativeChatLibraryServiceError.inconsistentSnapshot
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let normalized = try NativeChatThreadRecord(id: source.id, revision: fresh.revision,
            title: fresh.title, titleIsUserDefined: fresh.titleIsUserDefined,
            createdAtMilliseconds: source.createdAtMilliseconds, updatedAtMilliseconds: fresh.updatedAtMilliseconds,
            messages: source.messages, executions: source.executions, lineage: source.lineage, project: source.project,
            responseStates: source.responseStates, inheritedResponseContexts: source.inheritedResponseContexts, toolHistory: source.toolHistory)
        let bytes = try encoder.encode(fresh)
        let sourceBytes = try encoder.encode(source)
        guard try encoder.encode(normalized) == bytes,
              fresh.revision > source.revision || sourceBytes == bytes else {
            throw NativeChatLibraryServiceError.inconsistentSnapshot
        }
        func rebound(_ mutation: NativeChatStorageMutation) throws -> NativeChatStorageMutation {
            switch mutation {
            case .beginExecution(let id, _, let user, let execution, let date, _, let attachments):
                return .beginExecution(threadID: id, expectedThreadRevision: fresh.revision, userMessage: user,
                    execution: execution, updatedAt: date, expectedGeneration: current.generation,
                    syncAttachments: attachments)
            case .startExecution(let id, _, let execution, let date, _):
                return .startExecution(threadID: id, expectedThreadRevision: fresh.revision,
                    execution: execution, updatedAt: date, expectedGeneration: current.generation)
            case .completeExecution(let id, _, let running, let assistant, let completed, let date, _):
                return .completeExecution(threadID: id, expectedThreadRevision: fresh.revision,
                    expectedRunning: running, assistantMessage: assistant, completedExecution: completed,
                    updatedAt: date, expectedGeneration: current.generation)
            case .terminalExecution(let id, _, let running, let terminal, let date, _):
                return .terminalExecution(threadID: id, expectedThreadRevision: fresh.revision,
                    expectedRunning: running, terminalExecution: terminal, updatedAt: date,
                    expectedGeneration: current.generation)
            case .interruptExecution(let id, _, let running, let interrupted, let date, _):
                return .interruptExecution(threadID: id, expectedThreadRevision: fresh.revision,
                    expectedRunning: running, interruptedExecution: interrupted, updatedAt: date,
                    expectedGeneration: current.generation)
            default: throw NativeChatLibraryServiceError.inconsistentSnapshot
            }
        }
        operation.sealedBase = current
        switch operation.capturedDraft {
        case .tool(let id, _, let record, let date, _):
            operation.sealedDraft = .tool(threadID: id, expectedThreadRevision: fresh.revision,
                record: record, updatedAt: date, expectedGeneration: current.generation)
        case .checkpoint(let id, _, let running, let snapshot, let date, _):
            operation.sealedDraft = .checkpoint(threadID: id, expectedThreadRevision: fresh.revision,
                expectedRunning: running, snapshot: snapshot, updatedAt: date, expectedGeneration: current.generation)
        case .ordinary(let mutation, let origin):
            operation.sealedDraft = .ordinary(try rebound(mutation), linkedPhoneOrigin: origin)
        case .terminal(let mutation, let snapshot): operation.sealedDraft = .terminal(mutation: try rebound(mutation), snapshot: snapshot)
        }
    }

    private func recoveryDraft(_ mutation: NativeChatStorageMutation) throws -> NativeChatRunMutationDraft {
        if mutation.kind == .terminalExecution || mutation.kind == .interruptExecution {
            let state = document?.threads.first(where: { $0.id == mutation.threadID })?
                .responseStates.first(where: { $0.executionID == mutation.executionID })
            let snapshot = try state.map {
                try NativeChatResponseSnapshot(sequence: $0.sequence, content: $0.content, isTruncated: $0.isTruncated)
            }
            return .terminal(mutation: mutation, snapshot: snapshot)
        }
        return .ordinary(mutation)
    }

    private func validateRecoveryAdmission(_ operation: RecoveryOperation) throws {
        switch operation.purpose {
        case .start(let owner):
            guard state == .ready, isCurrent(owner), !deletingThreads.contains(owner.threadID),
                  runContexts[owner] != nil else { throw NativeChatLibraryServiceError.staleSelection }
        case .toolHistory(let owner):
            // Quit only drains a renderer fact already captured by this run.
            let retainedRendererObservation: Bool
            if case .tool(_, _, let record, _, _) = operation.draft {
                retainedRendererObservation = record.isBrowserRendererTermination &&
                    browserRendererObservations[owner] != nil && operation.fence?.grantID == record.callID
            } else { retainedRendererObservation = false }
            guard state == .ready || (state == .shuttingDown && retainedRendererObservation),
                  isCurrent(owner), toolHistoryOperations[owner] === operation,
                  !deletingThreads.contains(owner.threadID), runContexts[owner] != nil,
                  let fence = operation.fence, fence.authorize(grantID: fence.grantID) else {
                throw NativeChatLibraryServiceError.staleSelection
            }
        case .checkpoint(let owner):
            guard isCurrent(owner), responseSessions[owner]?.checkpoint === operation,
                  runContexts[owner] != nil else { throw NativeChatLibraryServiceError.staleSelection }
        case .completion(let owner, _):
            guard isCurrent(owner), retainedCompletions[owner] === operation,
                  let fence = operation.fence, fence.authorize(grantID: fence.grantID) else {
                throw NativeRuntimeError.cancelled
            }
        case .terminal(let owner, let token):
            guard isCurrent(owner), retainedTerminals[owner]?.token == token else {
                throw NativeChatLibraryServiceError.staleSelection
            }
        case .terminalTool(let owner, let token, let callID):
            guard isCurrent(owner), let retained = retainedTerminals[owner], retained.token == token,
                  retained.toolRecoveryOperations[callID] === operation,
                  let evidence = retained.toolDeliveries[callID],
                  let publication = toolPublications[owner], operation.fence === publication.retentionFence,
                  case .tool(let threadID, _, let record, _, _) = operation.draft,
                  threadID == owner.threadID, record.executionID == owner.requestID, record.callID == callID,
                  record.toolName == evidence.toolName, record.relativePath == evidence.relativePath,
                  record.delivery == evidence.delivery else {
                throw NativeChatLibraryServiceError.staleSelection
            }
        }
    }

    /// Callers only join a finite current flight. No service caller is left in
    /// writer.submit's queue behind a write whose outcome needs explicit recovery.
    private func executeRecovery(_ operation: RecoveryOperation) async throws -> NativeChatStorageMutationResult {
        guard let folder = folderStorage else { throw NativeChatLibraryError.unsupportedSchema }
        if operation.settled, let result = operation.result { return result }
        if let rejection = operation.rejection { throw rejection }
        while let front = recoveryPending, front !== operation {
            guard let flight = front.flight else { throw NativeChatLibraryServiceError.blockedBeforeAdmission }
            _ = await flight.result
            guard recoveryPending !== front else { throw NativeChatLibraryServiceError.blockedBeforeAdmission }
        }
        if let flight = operation.flight { return try await flight.value }
        recoveryPending = operation
        let flightID = UUID()
        let flight = Task { [self, operation] () throws -> NativeChatStorageMutationResult in
            do {
                if !operation.hasStorageAdmission {
                    try validateRecoveryAdmission(operation)
                    try sealRecoveryDraft(operation)
                    // The unchanged chat format cannot recover a separate receipt.
                    // Stage it before the completion can become durable.
                    if operation.localCitation != nil, !operation.citationStagingAttempted {
                        operation.citationStagingAttempted = true
                        operation.stagedCitationEpoch = await stageLocalCitation(operation.localCitation, fence: operation.fence)
                        try validateRecoveryAdmission(operation)
                    }
                    try validateRecoveryAdmission(operation)
                    operation.folderMutationID = try await mintMutationID()
                }
                let result: NativeChatStorageMutationResult
                if let retained = operation.result { result = retained }
                else if let mutationID = operation.folderMutationID {
                    result = try await folder.mutateRun(owner: ownerID, mutationID: mutationID,
                        draft: operation.draft, fence: operation.fence)
                    operation.result = result
                    folderMessageCounts = await folder.messageCounts()
                } else { throw NativeChatLibraryServiceError.inconsistentSnapshot }
                let published = try publishCommitted(result.document, recoveryFence: operation.fence)
                incorporateResponseProof(operation, result: result)
                operation.settled = true
                // Explicit recovery may settle a retained operation after its
                // original wrapper has already returned an unresolved error.
                if case .toolHistory(let owner) = operation.purpose, operation.toolHistoryTask == nil,
                   toolHistoryOperations[owner] === operation {
                    toolHistoryOperations.removeValue(forKey: owner)
                }
                if recoveryPending === operation { recoveryPending = nil }
                isWriteRecoveryRequired = !unresolvedStartOwners.isEmpty
                let owner = operation.purpose.runOwner
                if retainedCompletions[owner] === operation {
                    retainedCompletions.removeValue(forKey: owner)
                    retainedTerminals.removeValue(forKey: owner)
                }
                return .init(document: published, receipt: result.receipt, replayed: result.replayed)
            } catch {
                if error is NativeChatFolderPublicationUncertain ||
                    (operation.folderMutationID != nil && operation.result != nil) {
                    operation.abandoned = true
                    isWriteRecoveryRequired = true
                    throw NativeChatLibraryServiceError.unresolvedRecovery(operation.id)
                }
                if operation.stagedCitationEpoch != nil {
                    await discardLocalCitation(operation.localCitation, epoch: operation.stagedCitationEpoch)
                }
                operation.rejection = error
                if recoveryPending === operation { recoveryPending = nil }
                let owner = operation.purpose.runOwner
                if retainedCompletions[owner] === operation {
                    retainedCompletions.removeValue(forKey: owner)
                }
                throw error
            }
        }
        operation.flight = flight; operation.flightID = flightID
        defer {
            if operation.flightID == flightID { operation.flight = nil; operation.flightID = nil }
        }
        return try await flight.value
    }

    /// One bounded settlement pass. Persistent uncertainty remains owned and
    /// returns false; it never spins or waits on a writer-queued operation.
    @discardableResult
    func recoverPendingWrites() async -> Bool {
        guard supportsResponseCheckpoints else { return true }
        var invalidatedSummarySources = false
        defer { if invalidatedSummarySources { summarySourceRecoveryCount -= 1 } }
        func invalidateBeforeResolution() {
            guard !invalidatedSummarySources else { return }
            invalidatedSummarySources = true
            summarySourceRecoveryCount += 1
            invalidateContextSources()
        }
        if let operation = recoveryPending {
            if operation.flight == nil, !operation.settled, operation.rejection == nil { invalidateBeforeResolution() }
            do { _ = try await executeRecovery(operation) }
            catch {
                // A revoked, definitely uncommitted completion has been retired.
                // Its still-running owner is terminalized by the ordinary drain.
                guard case .completion = operation.purpose, recoveryPending !== operation,
                      operation.rejection != nil else { return false }
            }
            if case .checkpoint(let owner) = operation.purpose, operation.abandoned {
                freezeResponse(owner: owner)
                cancelRun(owner)
                runTasks[owner]?.cancel()
            }
            if case .start(let owner) = operation.purpose, operation.abandoned,
               isCurrent(owner), requiresTerminalization(owner) {
                do { _ = try await terminalizeExecution(owner: owner, status: .cancelled) }
                catch { return false }
            }
            releaseRun(operation.purpose.runOwner)
        }
        // A checkpoint can be retained before reaching the shared lane when a
        // different operation failed ahead of it. Settle that exact captured
        // request as retention only before letting any finalizer bind its base.
        for (owner, session) in Array(responseSessions) {
            if let task = session.checkpointTask { await task.value }
            if let operation = session.checkpoint {
                if operation.flight == nil, !operation.settled, operation.rejection == nil { invalidateBeforeResolution() }
                do { _ = try await executeRecovery(operation) }
                catch { return false }
                if operation.abandoned { freezeResponse(owner: owner) }
            }
        }
        for (owner, operation) in Array(retainedCompletions) {
            if operation.flight == nil, !operation.settled, operation.rejection == nil { invalidateBeforeResolution() }
            do { _ = try await executeRecovery(operation); releaseRun(owner) }
            catch {
                guard recoveryPending !== operation, retainedCompletions[owner] !== operation else { return false }
            }
        }
        for owner in Array(unresolvedStartOwners) {
            guard isCurrent(owner), let context = runContexts[owner] else {
                unresolvedStartOwners.remove(owner); continue
            }
            guard runTasks[owner] == nil, finalizations[owner] == nil else {
                isWriteRecoveryRequired = true; return false
            }
            invalidateBeforeResolution()
            if retainedTerminals[owner] != nil {
                // A prior retry may already have committed cancellation. Prove
                // that exact retained terminal before asking whether start is
                // still running; a terminal execution is no longer a start.
                do {
                    _ = try await retryRetainedTerminal(owner: owner).value
                    unresolvedStartOwners.remove(owner)
                    releaseRun(owner)
                    continue
                } catch { isWriteRecoveryRequired = true; return false }
            }
            let readBack = await executionStartReadBack(context)
            guard isCurrent(owner), runContexts[owner] == context else {
                unresolvedStartOwners.remove(owner); continue
            }
            switch readBack {
            case .absent:
                provenUnpersistedRuns.insert(owner)
                unresolvedStartOwners.remove(owner)
                releaseRun(owner)
            case .running:
                do {
                    _ = try await terminalizeExecution(owner: owner, status: .cancelled)
                    unresolvedStartOwners.remove(owner)
                    releaseRun(owner)
                } catch { isWriteRecoveryRequired = true; return false }
            case .unresolved:
                isWriteRecoveryRequired = true
                return false
            }
        }
        // Cancellation can enroll a terminal save while this pass awaits an
        // earlier checkpoint. Join that exact already-running write once;
        // its presence is not evidence of a persistence failure. Do not start
        // another attempt, wait on queued admissions, or join provider work.
        if let operation = recoveryPending, !operation.abandoned,
           let flight = operation.flight {
            do { _ = try await flight.value }
            catch { return false }
        }
        let settled = recoveryPending == nil && retainedCompletions.isEmpty && unresolvedStartOwners.isEmpty
        isWriteRecoveryRequired = !settled
        return settled
    }

    private func trackedStorageLoad(excludingUnreadable: Set<UUID> = []) async throws -> NativeChatLibraryDocument {
        storageOperationCount += 1
        defer { finishStorageOperation() }
        let loaded: NativeChatLibraryDocument
        if let folderStorage, !excludingUnreadable.isEmpty {
            loaded = try await folderStorage.load(ownerID: ownerID, excludingUnreadable: excludingUnreadable)
        } else {
            loaded = try await storage.load(ownerID: ownerID)
        }
        if let folderStorage {
            folderMessageCounts = await folderStorage.messageCounts()
            let flags = await folderStorage.listFlags()
            pinnedChatIDs = flags.pinned
            archivedChatIDs = flags.archived
        }
        return loaded
    }

    private func performStorageMutation(
        _ mutation: NativeChatStorageMutation,
        mutationID: NativeChatMutationID,
        authorization: NativeChatCompletionAuthorization? = nil
    ) async throws -> NativeChatStorageMutationResult {
        storageOperationCount += 1
        defer { finishStorageOperation() }
        let result: NativeChatStorageMutationResult
        do {
            result = try await storage.mutate(ownerID: ownerID, mutationID: mutationID,
                mutation: mutation, authorization: authorization)
        } catch NativeChatLibraryError.unavailable {
            result = try await storage.mutate(ownerID: ownerID, mutationID: mutationID,
                mutation: mutation, authorization: authorization)
        }
        if let folderStorage { folderMessageCounts = await folderStorage.messageCounts() }
        return result
    }

    private func finishStorageOperation() {
        defer { thawCancelledShutdownIfSettled() }
        storageOperationCount -= 1
        if storageOperationCount == 0 {
            let waiters = storageDrainWaiters
            storageDrainWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
    }

    private func readyDocument(allowRecoveryBlocked: Bool = false,
                               allowClosingRendererObservation: Bool = false) throws -> NativeChatLibraryDocument {
        guard state == .ready || (state == .shuttingDown && allowClosingRendererObservation) else {
            throw state == .shuttingDown ? NativeChatLibraryServiceError.shuttingDown : .notReady
        }
        guard let document else { throw NativeChatLibraryServiceError.notReady }
        if !allowRecoveryBlocked, isWriteRecoveryRequired || (recoveryPending != nil && recoveryPending?.flight == nil) {
            throw NativeChatLibraryServiceError.blockedBeforeAdmission
        }
        return document
    }

    private func publish(_ document: NativeChatLibraryDocument, authorization: NativeChatCompletionAuthorization? = nil,
                         recoveryFence: NativeWorkspacePublicationFence? = nil) {
        let previous = self.document
        self.document = document; threads = document.threads; generation = document.generation
        sidebarOrder.update { $0.admit(recentThreads) }
        prunePanes()
        // A confirmed receipt always advances canonical history. Its originating
        // delivery can still be revoked; do not broadcast that late completion.
        // Explicit subsequent selection/reload may show already committed history.
        for pane in panes.values.compactMap(\.value) {
            if authorization?.allowsPublication == false || recoveryFence.map({ !$0.authorize(grantID: $0.grantID) }) == true { break }
            if usesFolderStorage, let id = pane.selectedThreadID,
               previous?.threads.first(where: { $0.id == id })?.revision != thread(id: id)?.revision {
                pane.archiveHistorySourceDidChange()
            } else {
                pane.refreshFromLibrary()
            }
        }
    }

    /// Independent storage continuations can resume out of order. Never let an
    /// older returned snapshot roll observable state back behind a newer commit.
    private func publishCommitted(_ candidate: NativeChatLibraryDocument,
                                  authorization: NativeChatCompletionAuthorization? = nil,
                                  recoveryFence: NativeWorkspacePublicationFence? = nil) throws -> NativeChatLibraryDocument {
        guard let current = document else {
            publish(candidate, authorization: authorization, recoveryFence: recoveryFence)
            return candidate
        }
        if candidate.generation > current.generation {
            publish(candidate, authorization: authorization, recoveryFence: recoveryFence)
            return candidate
        }
        if candidate.generation == current.generation {
            guard candidate == current else { throw NativeChatLibraryServiceError.inconsistentSnapshot }
            return current
        }
        return current
    }

    private func currentThread(_ id: UUID, in document: NativeChatLibraryDocument) throws -> NativeChatThreadRecord {
        guard let thread = document.threads.first(where: { $0.id == id }) else {
            throw NativeChatLibraryServiceError.threadNotFound
        }
        return thread
    }

    private func resultThread(_ id: UUID, in document: NativeChatLibraryDocument) throws -> NativeChatThreadRecord {
        try currentThread(id, in: document)
    }

    private func nextMessageDate(for thread: NativeChatThreadRecord) -> Date {
        let milliseconds = max(
            (try? NativeChatMessageRecord.milliseconds(now())) ?? thread.updatedAtMilliseconds,
            thread.messages.last?.createdAtMilliseconds ?? thread.createdAtMilliseconds
        )
        return Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
    }

    private func registerBranchConfirmation(
        kind: NativeChatThreadLineageKind,
        source: NativeChatThreadRecord,
        target: NativeChatMessageRecord,
        historicalRetry: Bool = false
    ) -> NativeChatBranchConfirmation {
        let confirmation = NativeChatBranchConfirmation(
            id: uuid(),
            kind: kind,
            sourceThreadID: source.id,
            sourceThreadRevision: source.revision,
            targetMessageID: target.id,
            targetMessageContent: target.content,
            targetMessageCreatedAtMilliseconds: target.createdAtMilliseconds,
            historicalRetry: historicalRetry
        )
        branchConfirmations[confirmation.id] = confirmation
        return confirmation
    }

    private func finishBranchOperation(_ owner: NativeChatBranchOperationOwner) {
        defer { thawCancelledShutdownIfSettled() }
        pendingBranchOperations.removeValue(forKey: owner)
        noteBranchAdmissionChange()
    }

    private func finishOwnedRun(_ owner: NativeChatRunOwner) {
        runTasks.removeValue(forKey: owner)
        runJoinTasks.removeValue(forKey: owner)
        noteBranchAdmissionChange()
        releaseRun(owner)
    }

    private func finishFinalization(_ owner: NativeChatRunOwner, token: UUID) {
        guard finalizations[owner]?.token == token else { return }
        finalizations.removeValue(forKey: owner)
    }

    private func finishRetainedTerminal(_ owner: NativeChatRunOwner, token: UUID) {
        guard retainedTerminals[owner]?.token == token else { return }
        retainedTerminals.removeValue(forKey: owner)
        finishFinalization(owner, token: token)
        releaseRun(owner)
    }

    private func hasPendingBranchOperation(sourceThreadID: UUID) -> Bool {
        pendingBranchOperations.keys.contains { $0.sourceThreadID == sourceThreadID }
    }

    private func noteBranchAdmissionChange() {
        branchAdmissionRevision &+= 1
    }

    private static func isAllowedDeleteEvolution(
        from frozen: NativeChatThreadRecord,
        to current: NativeChatThreadRecord,
        contexts: [NativeChatRunContext],
        admittedFinalizations: [FinalizationPayload]
    ) -> Bool {
        guard frozen.id == current.id,
              frozen.titleIsUserDefined == current.titleIsUserDefined,
              frozen.createdAtMilliseconds == current.createdAtMilliseconds,
              frozen.lineage == current.lineage,
              frozen.project == current.project else { return false }

        let persistedContextIDs = Set(contexts.compactMap { context in
            current.executions.contains(where: {
                $0.executionID == context.runningExecution.executionID
            }) ? context.runningExecution.executionID : nil
        })
        var expectedMessages = frozen.messages
        for context in contexts where persistedContextIDs.contains(context.runningExecution.executionID) {
            if let user = context.userMessage,
               !expectedMessages.contains(where: { $0.id == user.id }) {
                expectedMessages.append(user)
            }
        }
        for finalization in admittedFinalizations {
            if case .completion(let assistant, _) = finalization,
               !expectedMessages.contains(where: { $0.id == assistant.id }) {
                expectedMessages.append(assistant)
            }
        }
        var expectedTitle = frozen.title
        if !frozen.titleIsUserDefined, frozen.messages.isEmpty,
           let first = expectedMessages.first, first.role == .user {
            expectedTitle = NativeChatThreadRecord.derivedTitle(from: first.content)
        }
        guard current.title == expectedTitle, current.messages == expectedMessages else { return false }

        let contextsByID = Dictionary(uniqueKeysWithValues: contexts.map {
            ($0.runningExecution.executionID, $0)
        })
        let finalizationsByID = Dictionary(uniqueKeysWithValues: admittedFinalizations.map { payload in
            switch payload {
            case .completion(_, let execution), .terminal(let execution):
                return (execution.executionID, payload)
            }
        })
        var expectedExecutionIDs = Set(frozen.executions.map(\.executionID))
        expectedExecutionIDs.formUnion(persistedContextIDs)
        guard Set(current.executions.map(\.executionID)) == expectedExecutionIDs else { return false }

        var expectedRevision = frozen.revision
        var expectedUpdatedAt = frozen.updatedAtMilliseconds
        for execution in current.executions {
            if let original = frozen.executions.first(where: { $0.executionID == execution.executionID }),
               original.status != .running {
                guard execution == original else { return false }
                continue
            }
            let running = contextsByID[execution.executionID]?.runningExecution ??
                frozen.executions.first(where: { $0.executionID == execution.executionID })
            guard let running, running.status == .running, execution.hasSameStart(as: running) else {
                return false
            }
            if let admitted = finalizationsByID[execution.executionID] {
                switch admitted {
                case .completion(_, let expected), .terminal(let expected):
                    guard execution == expected else { return false }
                }
            } else {
                guard execution.status == .cancelled,
                      execution.assistantMessageID == nil,
                      execution.failureCode == nil || execution.failureCode == .userStopped,
                      execution.finishReason == nil,
                      execution.tokenUsage == nil else { return false }
            }
            if !frozen.executions.contains(where: { $0.executionID == execution.executionID }) {
                let (advanced, overflow) = expectedRevision.addingReportingOverflow(1)
                guard !overflow else { return false }
                expectedRevision = advanced
            }
            let (advanced, overflow) = expectedRevision.addingReportingOverflow(1)
            guard !overflow else { return false }
            expectedRevision = advanced
            guard let completedAt = execution.completedAtMilliseconds else { return false }
            let assistantCreatedAt: Int64
            if case .completion(let assistant, _) = finalizationsByID[execution.executionID] {
                assistantCreatedAt = assistant.createdAtMilliseconds
            } else {
                assistantCreatedAt = 0
            }
            expectedUpdatedAt = max(expectedUpdatedAt, completedAt, assistantCreatedAt)
        }
        return current.revision == expectedRevision && current.updatedAtMilliseconds == expectedUpdatedAt
    }

    /// Admission and publication share a synchronous main-actor boundary. A pane
    /// may display only the returned prefix, never its unbounded provider delta.
    func admitResponseDelta(_ text: String, owner: NativeChatRunOwner) throws -> NativeChatResponseDeltaAdmission {
        _ = try readyDocument()
        guard supportsResponseCheckpoints, isCurrent(owner), !deletingThreads.contains(owner.threadID),
              finalizations[owner] == nil, retainedCompletions[owner] == nil,
              retainedTerminals[owner] == nil, let session = responseSessions[owner],
              !session.buffer.isFrozen, let context = runContexts[owner], context == session.context,
              thread(id: owner.threadID)?.executions.contains(context.runningExecution) == true,
              let fence = runPublicationFences[owner], fence.authorize(grantID: fence.grantID) else {
            throw NativeChatLibraryServiceError.staleSelection
        }
        do { try session.buffer.append(text) }
        catch {
            freezeResponse(owner: owner)
            throw error
        }
        let snapshot = session.buffer.snapshot
        if snapshot.sequence > session.acknowledgedSequence, !snapshot.content.isEmpty {
            scheduleResponseCheckpoint(owner: owner)
        }
        guard isCurrent(owner), !session.failed else { throw NativeChatLibraryServiceError.terminalPersistenceFailed }
        return .init(content: snapshot.content, isTruncated: snapshot.isTruncated)
    }

    func freezeResponse(owner: NativeChatRunOwner) {
        guard supportsResponseCheckpoints, isCurrent(owner) else { return }
        responseClosedOwners.insert(owner)
        guard let session = responseSessions[owner] else { return }
        session.buffer.freeze()
        session.timer?.cancel()
        session.timer = nil
    }

    /// The captured request chooses this before any visible response is admitted.
    /// Late, foreign or frozen sessions cannot widen their retained-byte limit.
    func configureResponseLimit(owner: NativeChatRunOwner, maximumResponseBytes: Int) throws {
        guard maximumResponseBytes == NativeChatLibraryLimits.maximumMessageBytes ||
              maximumResponseBytes == NativeChatLibraryLimits.maximumStreamedAssistantMessageBytes else {
            throw NativeChatLibraryServiceError.inconsistentSnapshot
        }
        guard supportsResponseCheckpoints else { return }
        guard isCurrent(owner), !stateForbidsResponse(owner: owner),
              let session = responseSessions[owner], !session.buffer.isFrozen,
              session.buffer.snapshot.sequence == 0, session.checkpoint == nil else {
            throw NativeChatLibraryServiceError.inconsistentSnapshot
        }
        session.buffer = NativeChatResponseBuffer(maximumUTF8Bytes: maximumResponseBytes)
    }

    private func openResponseSession(_ context: NativeChatRunContext, committed: NativeChatThreadRecord) throws {
        guard supportsResponseCheckpoints else { return }
        let owner = context.owner
        guard isCurrent(owner), runContexts[owner] == context,
              let state = committed.responseStates.first(where: { $0.executionID == owner.requestID }),
              state.sequence == 0, state.content.isEmpty, !state.isTruncated,
              state.lastMutationReceipt == nil, responseSessions[owner] == nil else {
            throw NativeChatLibraryServiceError.inconsistentSnapshot
        }
        let session = ResponseSession(context: context)
        responseSessions[owner] = session
        // A start admitted before shutdown can complete afterward. It funds
        // retention, but cannot reopen output admission or a provider session.
        if stateForbidsResponse(owner: owner) { session.buffer.freeze() }
    }

    private func stateForbidsResponse(owner: NativeChatRunOwner) -> Bool {
        state != .ready || deletingThreads.contains(owner.threadID) || frozenTerminalOwners.contains(owner) ||
            responseClosedOwners.contains(owner) ||
            runPublicationFences[owner].map { !$0.authorize(grantID: $0.grantID) } != false
    }

    private func scheduleResponseCheckpoint(owner: NativeChatRunOwner) {
        guard toolHistoryOperations[owner] == nil, let session = responseSessions[owner], session.checkpoint == nil,
              session.checkpointTask == nil, session.timer == nil, !session.buffer.isFrozen else { return }
        if session.hasScheduledCheckpoint {
            session.timer = Task { [weak self, weak session] in
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self, let session, self.responseSessions[owner] === session else { return }
                session.timer = nil
                self.startResponseCheckpoint(owner: owner)
            }
        } else {
            startResponseCheckpoint(owner: owner)
        }
    }

    private func startResponseCheckpoint(owner: NativeChatRunOwner) {
        guard toolHistoryOperations[owner] == nil, let session = responseSessions[owner], session.checkpoint == nil,
              session.checkpointTask == nil, !session.buffer.isFrozen,
              session.buffer.snapshot.sequence > session.acknowledgedSequence else { return }
        do {
            let snapshot = try responseSnapshot(session.buffer.snapshot)
            guard snapshot.sequence > 0, let document, let thread = thread(id: owner.threadID) else { return }
            let operation = RecoveryOperation(draft: .checkpoint(threadID: owner.threadID,
                expectedThreadRevision: thread.revision, expectedRunning: session.context.runningExecution,
                snapshot: snapshot, updatedAt: now(), expectedGeneration: document.generation),
                purpose: .checkpoint(owner), capturedThread: thread)
            session.checkpoint = operation
            session.hasScheduledCheckpoint = true
            session.checkpointTask = Task { [self, session] in
                defer {
                    session.checkpointTask = nil
                    if !session.buffer.isFrozen { scheduleResponseCheckpoint(owner: owner) }
                    releaseRun(owner)
                }
                do { _ = try await executeRecovery(operation) }
                catch {
                    operation.abandoned = true
                    if operation.rejection != nil { session.checkpoint = nil }
                    failResponseCheckpoint(owner: owner)
                }
            }
        } catch {
            failResponseCheckpoint(owner: owner)
        }
    }

    private func failResponseCheckpoint(owner: NativeChatRunOwner) {
        responseSessions[owner]?.failed = true
        freezeResponse(owner: owner)
        runPublicationFences[owner]?.revoke()
        retainedCompletions[owner]?.fence?.revoke()
        // Reserve failure semantics before pane/runtime cancellation can race
        // Quit or Delete. The retained task joins this checkpoint only after
        // the synchronous callback returns; no checkpoint waits on that task.
        _ = try? prepareTerminalExecution(owner: owner, status: .error, failureCode: .storageFailure)
        // Starts cleanup synchronously without joining a pane task that may
        // itself be awaiting this checkpoint.
        cancelRun(owner)
        producerPane(for: owner)?.responseCheckpointFailed(owner: owner)
        runTasks[owner]?.cancel()
    }

    private func settleResponseCheckpoint(owner: NativeChatRunOwner, joinRendererObservations: Bool = true) async throws {
        if !NativeSkillRecording.isActive { await skillRecordings[owner]?.1.value }
        if joinRendererObservations {
            while let observation = browserRendererObservations[owner] { await observation.1.value }
        }
        if let operation = toolHistoryOperations[owner] {
            if let task = operation.toolHistoryTask { _ = await task.result }
            guard operation.settled || operation.rejection != nil else {
                throw NativeChatLibraryServiceError.unresolvedRecovery(operation.id)
            }
            if toolHistoryOperations[owner] === operation { toolHistoryOperations.removeValue(forKey: owner) }
        }
        guard let session = responseSessions[owner] else { return }
        if let task = session.checkpointTask { await task.value }
        // Do not silently retry an unknown checkpoint from a queued finalizer.
        // Explicit recovery/drain resolves the exact front admission first.
        if let operation = session.checkpoint {
            if operation.settled { session.checkpoint = nil }
            else { throw NativeChatLibraryServiceError.unresolvedRecovery(operation.id) }
        }
    }

    private func responseSnapshot(_ snapshot: NativeChatResponseBuffer.Snapshot) throws -> NativeChatResponseSnapshot {
        try .init(sequence: snapshot.sequence, content: snapshot.content, isTruncated: snapshot.isTruncated)
    }

    private func terminalResponseDraft(_ mutation: NativeChatStorageMutation,
                                       owner: NativeChatRunOwner) throws -> NativeChatRunMutationDraft {
        if let session = responseSessions[owner] {
            return .terminal(mutation: mutation, snapshot: try responseSnapshot(session.buffer.freeze()))
        }
        return try recoveryDraft(mutation)
    }

    private static func exactThread(_ lhs: NativeChatThreadRecord, _ rhs: NativeChatThreadRecord) -> Bool {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        guard let left = try? encoder.encode(lhs), let right = try? encoder.encode(rhs) else { return false }
        return left == right
    }

    /// Canonical publication precedes the writer acknowledgment await. A user
    /// may confirm in that interval. Admit deletion only against the exact
    /// retained checkpoint result, then let its ordinary settlement advance the
    /// rolling proof before the final destructive comparison.
    private func isPendingDeleteCheckpointEvolution(_ proof: DeleteProof,
                                                     current: NativeChatThreadRecord) -> Bool {
        guard let operation = recoveryPending,
              case .checkpoint(let owner) = operation.purpose,
              owner.threadID == current.id, isCurrent(owner),
              responseSessions[owner]?.checkpoint === operation,
              let result = operation.result, let base = operation.sealedBase,
              let previous = base.threads.first(where: { $0.id == current.id }),
              let next = result.document.threads.first(where: { $0.id == current.id }),
              Self.exactThread(proof.expected, previous), Self.exactThread(next, current),
              let expected = try? NativeChatStoredRunTransition.applyingRun(
                operation.draft, to: previous, receipt: result.receipt) else { return false }
        return Self.exactThread(expected, current)
    }

    private func incorporateResponseProof(_ operation: RecoveryOperation, result: NativeChatStorageMutationResult) {
        guard let base = operation.sealedBase,
              let previous = base.threads.first(where: { $0.id == operation.draft.threadID }),
              let next = result.document.threads.first(where: { $0.id == operation.draft.threadID }) else { return }
        let isCheckpoint: Bool
        if case .checkpoint = operation.purpose { isCheckpoint = true } else { isCheckpoint = false }
        for proof in deleteProofs.values where proof.confirmation.threadID == next.id && proof.isValid {
            guard isCheckpoint || proof.deleting else { proof.isValid = false; continue }
            // A confirmation may open during the acknowledgment await, after
            // canonical incorporation. It already approves the exact next state.
            if Self.exactThread(proof.expected, next) { continue }
            guard Self.exactThread(proof.expected, previous) else { proof.isValid = false; continue }
            proof.expected = next
        }
        let toolOwner: NativeChatRunOwner?
        switch operation.purpose {
        case .toolHistory(let owner), .terminalTool(let owner, _, _): toolOwner = owner
        default: toolOwner = nil
        }
        if let owner = toolOwner {
            let pending = [retainedCompletions[owner], retainedTerminals[owner]?.recoveryOperation].compactMap { $0 }
            for finalizer in pending where !finalizer.hasStorageAdmission && finalizer.sealedDraft == nil {
                guard let captured = finalizer.capturedThread else { continue }
                if Self.sameExceptTitle(captured, previous) { finalizer.capturedThread = next }
            }
        }
        if case .checkpoint(let owner) = operation.purpose {
            if let session = responseSessions[owner], session.checkpoint === operation {
                if case .checkpoint(_, _, _, let snapshot, _, _) = operation.draft {
                    session.acknowledgedSequence = snapshot.sequence
                }
                session.checkpoint = nil
            }
            // Pending finalizers captured immutable semantic payloads before
            // waiting. Only this exact owned checkpoint may advance their base.
            let pending = [retainedCompletions[owner], retainedTerminals[owner]?.recoveryOperation].compactMap { $0 }
            for finalizer in pending where !finalizer.hasStorageAdmission && finalizer.sealedDraft == nil {
                guard let captured = finalizer.capturedThread else { continue }
                if Self.exactThread(captured, next) { continue }
                if Self.sameExceptTitle(captured, previous) { finalizer.capturedThread = next }
            }
        }
    }

    private static func sameExceptTitle(_ source: NativeChatThreadRecord, _ fresh: NativeChatThreadRecord) -> Bool {
        guard fresh.revision >= source.revision, fresh.updatedAtMilliseconds >= source.updatedAtMilliseconds,
              let normalized = try? NativeChatThreadRecord(id: source.id, revision: fresh.revision,
                title: fresh.title, titleIsUserDefined: fresh.titleIsUserDefined,
                createdAtMilliseconds: source.createdAtMilliseconds, updatedAtMilliseconds: fresh.updatedAtMilliseconds,
                messages: source.messages, executions: source.executions, lineage: source.lineage, project: source.project,
                responseStates: source.responseStates, inheritedResponseContexts: source.inheritedResponseContexts, toolHistory: source.toolHistory) else { return false }
        return exactThread(normalized, fresh) && (fresh.revision > source.revision || exactThread(source, fresh))
    }

    private final class ResponseSession {
        let context: NativeChatRunContext
        var buffer = NativeChatResponseBuffer()
        var acknowledgedSequence: UInt64 = 0
        var failed = false
        var hasScheduledCheckpoint = false
        var checkpoint: RecoveryOperation?
        var checkpointTask: Task<Void, Never>?
        var timer: Task<Void, Never>?
        init(context: NativeChatRunContext) { self.context = context }
    }

    private final class DeleteProof {
        let confirmation: NativeChatDeleteConfirmation
        var expected: NativeChatThreadRecord
        var isValid = true
        var deleting = false
        init(confirmation: NativeChatDeleteConfirmation, thread: NativeChatThreadRecord) {
            self.confirmation = confirmation; self.expected = thread
        }
    }

    private static func retryTarget(in thread: NativeChatThreadRecord) -> NativeChatMessageRecord? {
        guard let last = thread.messages.last else { return nil }
        if last.role == .user { return last.composerAttachmentsIncluded ? nil : last }
        guard last.role == .assistant, thread.messages.count >= 2 else { return nil }
        let prior = thread.messages[thread.messages.count - 2]
        return prior.role == .user && !prior.composerAttachmentsIncluded ? prior : nil
    }

    private static func isExactInitialBranch(
        _ branch: NativeChatThreadRecord,
        for intent: NativeChatBranchIntent
    ) -> Bool {
        let expectedLineage = NativeChatThreadLineage(
            kind: intent.kind,
            parentThreadID: intent.sourceThreadID,
            parentMessageID: intent.targetMessageID
        )
        guard branch.id == intent.branchID,
              branch.revision == 1,
              branch.title == NativeChatThreadRecord.derivedTitle(from: intent.submittedContent),
              !branch.titleIsUserDefined,
              branch.createdAtMilliseconds == intent.branchCreatedAtMilliseconds,
              branch.updatedAtMilliseconds == intent.submittedMessageCreatedAtMilliseconds,
              branch.lineage == expectedLineage,
              branch.project == intent.project,
              branch.messages.count == intent.clonedMessages.count + 1 else { return false }
        for (message, clone) in zip(branch.messages.dropLast(), intent.clonedMessages) {
            guard message.id == clone.clonedMessageID,
                  message.role == clone.sourceRole,
                  message.content == clone.sourceContent,
                  message.createdAtMilliseconds == clone.clonedCreatedAtMilliseconds else { return false }
        }
        guard let submitted = branch.messages.last else { return false }
        return submitted.id == intent.submittedMessageID && submitted.role == .user &&
            submitted.content == intent.submittedContent &&
            submitted.createdAtMilliseconds == intent.submittedMessageCreatedAtMilliseconds
    }

    private func prunePanes() { panes = panes.filter { $0.value.value != nil } }

    private static func message(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? "The local chat library could not be loaded."
    }

    private final class WeakChatPane {
        weak var value: NativeChatPaneStore?
        init(_ value: NativeChatPaneStore) { self.value = value }
    }

    private enum FinalizationPayload {
        case completion(assistant: NativeChatMessageRecord, execution: NativeChatExecutionRecord)
        case terminal(execution: NativeChatExecutionRecord)
    }

    private struct FinalizationEntry {
        let token: UUID
        let payload: FinalizationPayload
        let task: Task<NativeChatThreadRecord, Error>
    }

    private struct RetainedTerminal {
        let token: UUID
        let payload: FinalizationPayload
        let mutation: NativeChatStorageMutation
        var mutationID: NativeChatMutationID?
        var capturedThread: NativeChatThreadRecord? = nil
        var recoveryOperation: RecoveryOperation? = nil
        let toolDeliveries: [String: NativeChatToolPublicationEvidence.Call]
        var toolRecoveryOperations: [String: RecoveryOperation] = [:]
    }

    private enum ExecutionStartReadBack {
        case absent, running, unresolved
    }


    private final class QuitAttempt {
        let generation: UInt64
        var frozen = false
        init(generation: UInt64) { self.generation = generation }
    }
}
