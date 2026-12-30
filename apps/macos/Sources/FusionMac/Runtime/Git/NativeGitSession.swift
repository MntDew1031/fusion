import Foundation
import FusionCore
import Observation

/// Window/pane owner for native Git reads and explicit index actions. Views never own cleanup.
@MainActor
@Observable
final class NativeGitSession {
    private typealias CommitAllStop = NativeGitIndexMutationOperation.Outcome.CommitAllStop
    enum Phase { case idle, reading, cancelling, ready, cancelled, stale, failed, cleanupIncomplete }
    typealias MakeOperation = @MainActor @Sendable (ProjectRepositoryReadAuthorization, UUID, UUID,
        ContinuousClock.Instant) async throws -> any NativeGitReadOperating
    typealias MakePreviewOperation = @MainActor @Sendable (ProjectRepositoryReadAuthorization, UUID, UUID,
        ContinuousClock.Instant, NativeGitPreviewSelection) async throws -> any NativeGitReadOperating
    typealias MakeRepositoryRead = @MainActor @Sendable (ProjectRepositoryReadAuthorization, UUID, UUID,
        ContinuousClock.Instant, NativeGitReadRequest) async throws -> any NativeGitReadOperating

    typealias MakeMutationOperation = @MainActor @Sendable (NativeGitPreviewSelection,
        NativeGitIndexMutationIntent, UUID, UUID, @escaping @MainActor @Sendable () -> Bool) throws -> any NativeGitIndexMutationOperating
    typealias MakeRepositoryMutation = @MainActor @Sendable (NativeGitIndexMutationIntent, UUID, UUID,
        NativeGitWorktreeDestinationGrant?, @escaping @MainActor @Sendable () -> Bool) throws -> any NativeGitIndexMutationOperating

    struct MutationSelection: Equatable {
        let sessionID: UUID
        let statusOperationID: UUID
        let statusGeneration: UUID
        let rowID: NativeGitChangesPresentation.Row.ID
        var hunk: NativeGitHunkSelection? = nil
        var discardPreview: NativeGitReadOperation.PreviewReceipt? = nil
        var resolutionPreview: NativeGitReadOperation.PreviewReceipt? = nil
        var commit: NativeGitCommitRequest? = nil
        var expectedIndex: NativeGitExpectedIndex? = nil
    }

    let id = UUID()
    let selection: ProjectSelectionContext
    let paneID: UUID
    // All ownership/admission state is private and changes before notification.
    // A synchronous Observation callback therefore sees the reserved owner.
    private var notification = 0
    @ObservationIgnored private let scope: ProjectRepositoryReadScope
    @ObservationIgnored private let makeOperation: MakeOperation
    @ObservationIgnored private let makePreviewOperation: MakePreviewOperation?
    @ObservationIgnored private let makeRepositoryRead: MakeRepositoryRead?
    @ObservationIgnored private let makeRepositoryMutation: MakeRepositoryMutation?
    @ObservationIgnored private var active: Run?
    @ObservationIgnored private var mutation: MutationRun?
    @ObservationIgnored private var stagingBatch: StagingBatch?
    @ObservationIgnored private var pendingCommitAllStop: PendingCommitAllStop?
    @ObservationIgnored private let makeMutationOperation: MakeMutationOperation?
    @ObservationIgnored private var completedMutation: NativeGitIndexMutationOperation.Outcome?
    @ObservationIgnored private var failedStage: (operationID: UUID, anchor: NativeGitPreviewSelection)?
    @ObservationIgnored private var currentGeneration = UUID()
    @ObservationIgnored private var currentReadRevision = UUID()
    @ObservationIgnored private var completedGeneration: UUID?
    @ObservationIgnored private var completedPhase: Phase = .idle
    @ObservationIgnored private var completedReceipt: NativeGitReadOperation.Receipt?
    @ObservationIgnored private var statusRefreshedAt: Date?
    @ObservationIgnored private var completedChanges: NativeGitChangesPresentation?
    @ObservationIgnored private var completedFailure: NativeGitReadOperation.Failure?
    @ObservationIgnored private var pending: NativeGitReadRequest?
    @ObservationIgnored private var selectedPreview: NativeGitPreviewSelection?
    @ObservationIgnored private var preferredPreviewRowID: NativeGitChangesPresentation.Row.ID?
    @ObservationIgnored private var completedPreview: NativeGitReadOperation.PreviewReceipt?
    @ObservationIgnored private var previewFailureValue: NativeGitReadOperation.Failure?
    @ObservationIgnored private var previewCompletedGeneration: UUID?
    @ObservationIgnored private var previewCompletedPhase: Phase = .idle
    @ObservationIgnored private var retired = false
    @ObservationIgnored private var drainCalls = 0
    @ObservationIgnored private var refreshHeld = false
    @ObservationIgnored private var notifying = false
    private(set) var branches: [NativeGitBranchHistory.Branch]?
    private(set) var history: NativeGitReadOperation.HistoryReceipt?
    private(set) var commitFiles: NativeGitReadOperation.CommitFilesReceipt?
    private(set) var commitDiff: NativeGitReadOperation.CommitDiffReceipt?
    private(set) var worktrees: NativeGitWorktreeSnapshot?
    private(set) var repositoryReadFailure: NativeGitReadOperation.Failure?

    private final class Run {
        let id = UUID()
        let generation: UUID
        let request: NativeGitReadRequest
        var operation: (any NativeGitReadOperating)?
        var task: Task<Void, Never>?
        var drainTask: Task<Void, Never>?
        var drainFinished = false
        var cleanupDeadline: ContinuousClock.Instant?
        var cleanupPending = false
        init(generation: UUID, request: NativeGitReadRequest) { self.generation = generation; self.request = request }
    }

    private final class MutationRun {
        let id = UUID()
        let generation: UUID
        let anchor: NativeGitPreviewSelection?
        let intent: NativeGitIndexMutationIntent
        var operation: (any NativeGitIndexMutationOperating)?
        var task: Task<Void, Never>?
        var drainTask: Task<Void, Never>?
        var drainFinished = false
        var cleanupDeadline: ContinuousClock.Instant?
        var cleanupPending = false
        var cancelled = false
        var outcome: NativeGitIndexMutationOperation.Outcome?
        init(generation: UUID, anchor: NativeGitPreviewSelection?, intent: NativeGitIndexMutationIntent) {
            self.generation = generation; self.anchor = anchor; self.intent = intent
        }
    }

    private final class StagingBatch {
        let head: GitStatusSnapshot.Head
        let branch: Data?
        let message: String?
        let paths: [Data]
        let previouslyStaged: Set<Data>
        let recoveryPaths: Set<Data>
        var stagedCount = 0
        var expectedIndex: NativeGitExpectedIndex
        var awaitingStatus = false
        var committing = false
        var stopReason: CommitAllStop.Reason = .stageFailed

        init(receipt: NativeGitReadOperation.Receipt, message: String?, paths: [Data], previouslyStaged: Set<Data>) {
            head = receipt.status.head; branch = receipt.status.branch; self.message = message
            self.paths = paths; self.previouslyStaged = previouslyStaged
            recoveryPaths = receipt.recognizedRecoveryPaths
            expectedIndex = receipt.indexSHA256.map(NativeGitExpectedIndex.sha256) ?? .absent
        }

        var stagesOnly: Bool { message == nil }
    }

    private struct PendingCommitAllStop {
        let stop: CommitAllStop
        let operationID: UUID
        let generation: UUID
        let path: Data
    }

    init?(scope: ProjectRepositoryReadScope, makePreviewOperation: MakePreviewOperation? = nil,
          makeMutationOperation: MakeMutationOperation? = nil,
          makeRepositoryRead: MakeRepositoryRead? = nil,
          makeRepositoryMutation: MakeRepositoryMutation? = nil,
          makeOperation: @escaping MakeOperation) {
        self.scope = scope; selection = scope.selection; paneID = scope.paneID
        self.makeOperation = makeOperation
        self.makePreviewOperation = makePreviewOperation
        self.makeMutationOperation = makeMutationOperation
        self.makeRepositoryRead = makeRepositoryRead
        self.makeRepositoryMutation = makeRepositoryMutation
        guard scope.onRevocation({ [weak self] in self?.retire() }) else { return nil }
        NativeGitSessionObservations.shared.register(self)
    }

    var generation: UUID { _ = notification; return currentGeneration }
    var readRevision: UUID { _ = notification; return currentReadRevision }
    var isCurrent: Bool { _ = notification; return !retired && scope.isCurrent }
    var isSettled: Bool { _ = notification; return active == nil && mutation == nil }
    var isMutating: Bool { _ = notification; return mutation != nil }
    var mutationOutcome: NativeGitIndexMutationOperation.Outcome? {
        _ = notification; return isCurrent ? completedMutation : nil
    }
    func retryStageSelection() -> MutationSelection? {
        guard let failedStage, mutationOutcome?.operationID == failedStage.operationID,
              let receipt, receipt.status.head == failedStage.anchor.head,
              receipt.status.branch == failedStage.anchor.branch else { return nil }
        let entry = failedStage.anchor.entry
        guard receipt.status.entries.first(where: { $0.path.bytes == entry.path.bytes }) == entry else { return nil }
        let group: NativeGitChangesPresentation.Group = entry.kind == .untracked ? .untracked : .unstaged
        let row = NativeGitChangesPresentation.Row.ID(group: group, path: entry.path.bytes)
        guard let retry = mutationSelection(rowID: row), canMutate(selection: retry) else { return nil }
        return retry
    }

    var lastStatusRefreshAt: Date? {
        _ = notification
        return isCurrent ? statusRefreshedAt : nil
    }

    var isBusy: Bool { !isSettled }
    var phase: Phase {
        _ = notification
        if active?.cleanupPending == true || mutation?.cleanupPending == true { return .cleanupIncomplete }
        if !isCurrent { return .stale }
        if let mutation { return mutation.cancelled ? .cancelling : .reading }
        if let active { return active.generation == currentGeneration ? .reading : .cancelling }
        if completedReceipt != nil { return .ready }
        if completedGeneration == currentGeneration { return completedPhase }
        return completedGeneration == nil && completedPhase == .idle ? .idle : .cancelled
    }
    var receipt: NativeGitReadOperation.Receipt? {
        _ = notification
        // A preview has its own generation. Its read must not invalidate the
        // status anchor used to select another row while the preview is running.
        return isCurrent ? completedReceipt : nil
    }
    var changes: NativeGitChangesPresentation? { receipt == nil ? nil : completedChanges }
    var failure: NativeGitReadOperation.Failure? {
        _ = notification
        if active?.cleanupPending == true { return .cleanupFailed }
        return completedGeneration == currentGeneration ? completedFailure : nil
    }

    var previewSelection: NativeGitPreviewSelection? { _ = notification; return isCurrent ? selectedPreview : nil }
    var preview: NativeGitReadOperation.PreviewReceipt? {
        _ = notification
        return isCurrent && previewCompletedGeneration == currentGeneration ? completedPreview : nil
    }
    var previewFailure: NativeGitReadOperation.Failure? {
        _ = notification
        return isCurrent && previewCompletedGeneration == currentGeneration ? previewFailureValue : nil
    }
    var previewPhase: Phase {
        _ = notification
        if !isCurrent { return .stale }
        guard selectedPreview != nil else { return .idle }
        if active?.cleanupPending == true { return .cleanupIncomplete }
        if let active, case .selectedFile = active.request {
            return active.generation == currentGeneration ? .reading : .cancelling
        }
        return previewCompletedGeneration == currentGeneration ? previewCompletedPhase : .idle
    }
    var canSelectPreview: Bool {
        _ = notification
        return isCurrent && stagingBatch == nil && !refreshHeld && drainCalls == 0 && makePreviewOperation != nil &&
            completedReceipt != nil && active?.cleanupPending != true && mutation == nil
    }

    @discardableResult
    func selectPreview(rowID: NativeGitChangesPresentation.Row.ID) -> Bool {
        guard canSelectPreview, let receipt = completedReceipt,
              completedChanges?.sections.contains(where: { section in section.rows.contains { $0.id == rowID } }) == true else { return false }
        let entries = receipt.status.entries.filter { $0.path.bytes == rowID.path }
        guard entries.count == 1 else { return false }
        let kind: NativeGitPreviewScope
        switch rowID.group {
        case .staged: kind = .staged
        case .unstaged: kind = .workingTree
        case .untracked, .recoveryMetadata: kind = .untracked
        case .conflicts: kind = .workingTree
        }
        let anchor = NativeGitPreviewSelection(statusOperationID: receipt.operationID, statusGeneration: receipt.generation,
            sessionID: id, paneID: paneID, project: selection, entry: entries[0],
            head: receipt.status.head, branch: receipt.status.branch, scope: kind)
        currentGeneration = UUID(); currentReadRevision = currentGeneration
        selectedPreview = anchor; completedPreview = nil; previewFailureValue = nil
        preferredPreviewRowID = rowID
        previewCompletedGeneration = currentGeneration; previewCompletedPhase = .reading
        pending = .selectedFile(anchor)
        if let active { cancel(active); changed() }
        else { startPendingRequest() }
        return true
    }

    var canReadRepositoryDetails: Bool {
        isCurrent && stagingBatch == nil && receipt != nil && !notifying && !refreshHeld && !isBusy &&
            drainCalls == 0 && makeRepositoryRead != nil
    }

    func readRepositoryDetails(_ request: NativeGitReadRequest) {
        guard canReadRepositoryDetails else { return }
        switch request {
        case .branches: branches = nil
        case .history: history = nil; commitFiles = nil; commitDiff = nil
        case .commitFiles(let oid):
            guard history?.commits.contains(where: { $0.hash == oid }) == true else { return }
            commitFiles = nil; commitDiff = nil
        case .commitDiff(let oid, let path):
            guard let commitFiles, commitFiles.oid == oid,
                  commitFiles.files.contains(where: { $0.path == path }) else { return }
            commitDiff = nil
        case .worktrees: worktrees = nil
        case .status, .selectedFile: return
        }
        repositoryReadFailure = nil
        currentGeneration = UUID()
        pending = request
        startPendingRequest()
    }

    private func clearRepositoryDetails() {
        branches = nil; history = nil; commitFiles = nil; commitDiff = nil
        worktrees = nil; repositoryReadFailure = nil
    }

    /// At most one newest refresh waits for the previous owner's actual drain.
    func refresh(preservingStagingBatch: Bool = false) {
        let stoppedBatch = !preservingStagingBatch && stagingBatch != nil
        defer { if stoppedBatch { changed() } }
        if !preservingStagingBatch, let batch = stagingBatch {
            stopStagingBatch(batch, reason: isCurrent ? .cancelled : .accessChanged)
        }
        guard drainCalls == 0, !refreshHeld else { return }
        guard isCurrent else { retire(); return }
        guard active?.cleanupPending != true, mutation?.cleanupPending != true else { return }
        if let mutation {
            cancelMutation(mutation)
            pending = .status
            changed(); return
        }
        currentGeneration = UUID(); currentReadRevision = currentGeneration
        completedReceipt = nil; completedChanges = nil; completedFailure = nil
        clearRepositoryDetails()
        selectedPreview = nil; completedPreview = nil; previewFailureValue = nil
        pending = .status
        if let active { cancel(active); changed() }
        else { startPendingRequest() }
    }

    func cancel(preservingStagingBatch: Bool = false) {
        cancel(preservingStagingBatch: preservingStagingBatch, commitAllStopReason: .cancelled)
    }

    private func cancel(preservingStagingBatch: Bool,
                        commitAllStopReason: CommitAllStop.Reason) {
        if !preservingStagingBatch, let batch = stagingBatch {
            stopStagingBatch(batch, reason: commitAllStopReason)
        }
        pending = nil; currentGeneration = UUID()
        clearRepositoryDetails()
        if selectedPreview == nil || !isCurrent {
            completedReceipt = nil; completedChanges = nil; completedFailure = nil
        }
        if !isCurrent { selectedPreview = nil }
        completedPreview = nil; previewFailureValue = nil
        previewCompletedGeneration = currentGeneration; previewCompletedPhase = .cancelled
        completedPhase = .cancelled
        if let active { cancel(active) }
        if let mutation { cancelMutation(mutation) }
        changed()
    }

    func holdRefresh(_ held: Bool) {
        guard refreshHeld != held else { return }
        refreshHeld = held
        if held {
            if selectedPreview != nil || mutation != nil || stagingBatch != nil {
                // A loss hold invalidates preview publication but not the
                // captured read revision used by its cleanup receipt.
                cancel(preservingStagingBatch: false, commitAllStopReason: .accessChanged)
            }
            pending = nil
        }
        changed()
    }

    func retire() {
        guard !retired else { return }
        retired = true; scope.revoke()
        cancel(preservingStagingBatch: false, commitAllStopReason: .accessChanged)
    }

    /// Bounded join of the original attempt, including a still-pending lease
    /// mint. Timeout retains the run; it never frees or replays its work.
    func drain() async -> Bool {
        drainCalls += 1
        defer { drainCalls -= 1 }
        cancel()
        if let mutation { return await drainMutation(mutation) }
        guard let run = active else { return true }
        let end = run.cleanupDeadline!
        var requestedDrain = false
        while active === run {
            if run.task == nil, run.operation?.isSettled == true {
                // Physical cleanup may have finished after an earlier bounded
                // caller returned. A retry observes that proof immediately.
                run.operation = nil; active = nil; changed()
                return true
            }
            if !requestedDrain, run.operation != nil { startDrain(run); requestedDrain = true }
            if active !== run { return active == nil }
            if ContinuousClock.now >= end {
                run.cleanupPending = true; changed()
                return false
            }
            // Independent of caller cancellation; cancellation is not evidence
            // that the lease-mint Task or native cleanup actually returned.
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(20)) { continuation.resume() }
            }
        }
        return active == nil
    }

    func waitForRead() async { await active?.task?.value }

    private func cancel(_ run: Run) {
        if run.cleanupDeadline == nil { run.cleanupDeadline = .now.advanced(by: .seconds(5)) }
        run.operation?.cancel(); run.task?.cancel()
    }
    private func startDrain(_ run: Run) {
        guard let operation = run.operation, run.drainTask == nil || run.drainFinished else { return }
        run.drainFinished = false
        run.drainTask = Task { [self, run, operation] in
            let settled = await operation.drain()
            run.drainFinished = true
            if settled && operation.isSettled && run.task == nil && active === run {
                run.operation = nil; active = nil
                changed()
            }
        }
    }
    func mutationSelection(rowID: NativeGitChangesPresentation.Row.ID) -> MutationSelection? {
        _ = notification
        guard isCurrent, let receipt = completedReceipt, mutationAnchor(rowID) != nil else { return nil }
        var selection = MutationSelection(sessionID: id, statusOperationID: receipt.operationID,
                                          statusGeneration: receipt.generation, rowID: rowID)
        if rowID.group == .conflicts {
            guard let preview, preview.anchor == mutationAnchor(rowID),
                  case .text(let text) = preview.payload,
                  let raw = String(data: text.rawBytes, encoding: .utf8),
                  !NativeGitConflictDocument.hasMarkers(raw),
                  preview.mutationBinding?.file?.bytes == text.rawBytes else { return nil }
            selection.resolutionPreview = preview
        }
        return selection
    }

    func hunkMutationSelection(rowID: NativeGitChangesPresentation.Row.ID, ordinal: Int) -> MutationSelection? {
        guard var selection = mutationSelection(rowID: rowID), let preview,
              preview.anchor == mutationAnchor(rowID),
              let hunk = try? NativeGitHunkSelection(preview: preview, ordinal: ordinal) else { return nil }
        selection.hunk = hunk
        return selection
    }

    func discardMutationSelection(rowID: NativeGitChangesPresentation.Row.ID) -> MutationSelection? {
        guard rowID.group == .unstaged, var selection = mutationSelection(rowID: rowID),
              let preview, preview.anchor == mutationAnchor(rowID),
              let binding = preview.mutationBinding, let file = binding.file, binding.indexSHA256 != nil,
              file.missingComponent == nil || file.missingComponent == rowID.path.split(separator: 47).count - 1,
              preview.anchor.entry.modes.count == 3,
              ["100644", "100755"].contains(preview.anchor.entry.modes[1]),
              preview.anchor.entry.worktreeStatus == 77 || preview.anchor.entry.worktreeStatus == 68 else { return nil }
        selection.discardPreview = preview
        return selection
    }

    func commitMutationSelection(message: String) -> MutationSelection? {
        guard isCurrent, let receipt, receipt.status.branch != nil, let digest = receipt.indexSHA256,
              let staged = changes?.sections.first(where: { $0.id == .staged })?.rows.first,
              !(changes?.sections.contains { $0.id == .conflicts } ?? false) else { return nil }
        let request = NativeGitCommitRequest(head: receipt.status.head, branch: receipt.status.branch,
                                             indexSHA256: digest, message: message)
        guard request.hasUsableMessage else { return nil }
        return MutationSelection(sessionID: id, statusOperationID: receipt.operationID,
                                 statusGeneration: receipt.generation, rowID: staged.id, commit: request)
    }

    private var canStartStagingBatch: Bool {
        _ = notification
        return stagingBatch == nil && !notifying && isCurrent && !refreshHeld && drainCalls == 0 &&
            active == nil && mutation == nil && makeMutationOperation != nil && completedReceipt != nil
    }

    private func stagingCandidates(allowPreviouslyStaged: Bool) -> (paths: [Data], previouslyStaged: Set<Data>)? {
        guard let changes = completedChanges,
              !changes.sections.contains(where: { $0.id == .conflicts }) else { return nil }
        let staged = changes.sections.first(where: { $0.id == .staged })?.rows ?? []
        guard allowPreviouslyStaged || staged.isEmpty else { return nil }
        let rows = changes.sections.flatMap(\.rows).filter { $0.id.group == .unstaged || $0.id.group == .untracked }
        guard !rows.isEmpty, rows.count == Set(rows.map { $0.id.path }).count,
              rows.allSatisfy({ mutationAnchor($0.id) != nil }) else { return nil }
        return (rows.map { $0.id.path }.sorted { $0.lexicographicallyPrecedes($1) }, Set(staged.map { $0.id.path }))
    }

    func canStageAll() -> Bool {
        canStartStagingBatch && stagingCandidates(allowPreviouslyStaged: true) != nil
    }

    @discardableResult
    func stageAll() -> Bool {
        guard canStartStagingBatch, let receipt = completedReceipt,
              let candidates = stagingCandidates(allowPreviouslyStaged: true) else { return false }
        return startStagingBatch(.init(receipt: receipt, message: nil, paths: candidates.paths,
                                       previouslyStaged: candidates.previouslyStaged))
    }

    func canCommitAll(message: String) -> Bool {
        guard canStartStagingBatch, let receipt = completedReceipt, receipt.status.branch != nil,
              stagingCandidates(allowPreviouslyStaged: false) != nil else { return false }
        return NativeGitCommitRequest(head: receipt.status.head, branch: receipt.status.branch,
            indexSHA256: receipt.indexSHA256 ?? Data(repeating: 0, count: 32), message: message).hasUsableMessage
    }

    @discardableResult
    func commitAll(message: String) -> Bool {
        guard canCommitAll(message: message), let receipt = completedReceipt,
              let candidates = stagingCandidates(allowPreviouslyStaged: false) else { return false }
        return startStagingBatch(.init(receipt: receipt, message: message, paths: candidates.paths,
                                       previouslyStaged: candidates.previouslyStaged))
    }

    private func startStagingBatch(_ batch: StagingBatch) -> Bool {
        stagingBatch = batch
        guard advanceStagingBatch(batch) else {
            stopStagingBatch(batch, reason: batch.stopReason)
            changed()
            return false
        }
        changed()
        return true
    }

    private func stopStagingBatch(_ batch: StagingBatch, reason: CommitAllStop.Reason) {
        guard stagingBatch === batch else { return }
        stagingBatch = nil
        // Once Commit was submitted its own physical outcome is authoritative;
        // it may still report an uncertain publication.
        guard !batch.committing else { return }
        var stop = CommitAllStop(stagedCount: batch.stagedCount,
                                 totalCount: batch.paths.count, reason: reason, stagesOnly: batch.stagesOnly)
        if var outcome = completedMutation {
            if let run = mutation, run.intent.action == .stage,
               batch.stagedCount < batch.paths.count,
               run.intent.rawPath == batch.paths[batch.stagedCount],
               outcome.operationID == run.id, outcome.generation == run.generation,
               outcome.intent.rawPath == run.intent.rawPath {
                var count = stop.stagedCount
                if case .committed = outcome.index { count += 1 }
                let dispositionReason: CommitAllStop.Reason = outcome.index == .publicationUnknown
                    ? .stagePublicationUnknown : reason
                stop = CommitAllStop(stagedCount: count, totalCount: stop.totalCount,
                                     reason: dispositionReason, stagesOnly: stop.stagesOnly)
            }
            outcome.commitAllStop = stop
            completedMutation = outcome
        } else if let run = mutation, run.intent.action == .stage,
                  batch.stagedCount < batch.paths.count,
                  run.intent.rawPath == batch.paths[batch.stagedCount] {
            pendingCommitAllStop = PendingCommitAllStop(stop: stop, operationID: run.id,
                                                        generation: run.generation, path: run.intent.rawPath)
        }
    }

    private func applyPendingCommitAllStop() {
        guard let pending = pendingCommitAllStop, var outcome = completedMutation else { return }
        pendingCommitAllStop = nil
        guard outcome.operationID == pending.operationID,
              outcome.generation == pending.generation,
              outcome.intent.action == .stage,
              outcome.intent.rawPath == pending.path else { return }
        var stagedCount = pending.stop.stagedCount
        if case .committed = outcome.index { stagedCount += 1 }
        let reason: CommitAllStop.Reason
        if outcome.index == .publicationUnknown { reason = .stagePublicationUnknown }
        else if !outcome.isSettled { reason = .cleanupIncomplete }
        else { reason = pending.stop.reason }
        outcome.commitAllStop = CommitAllStop(stagedCount: min(stagedCount, pending.stop.totalCount),
                                              totalCount: pending.stop.totalCount, reason: reason,
                                              stagesOnly: pending.stop.stagesOnly)
        completedMutation = outcome
    }

    /// Each continuation is admitted only from a fresh status receipt. A
    /// successful Stage receipt is the next expected index; no path is inferred
    /// from a partially completed attempt.
    private func advanceStagingBatch(_ batch: StagingBatch) -> Bool {
        guard stagingBatch === batch else { return false }
        guard isCurrent, !refreshHeld, drainCalls == 0 else {
            batch.stopReason = .accessChanged; return false
        }
        guard active == nil, mutation == nil, let receipt = completedReceipt else {
            batch.stopReason = .readUnavailable; return false
        }
        guard receipt.status.head == batch.head, receipt.status.branch == batch.branch else {
            batch.stopReason = .headChanged; return false
        }
        guard batch.expectedIndex.matches(receipt.indexSHA256) else {
            batch.stopReason = .indexChanged; return false
        }
        guard receipt.recognizedRecoveryPaths == batch.recoveryPaths else {
            batch.stopReason = .recoverySetChanged; return false
        }
        guard !receipt.status.entries.contains(where: { $0.kind == .unmerged }) else {
            batch.stopReason = .conflictsAppeared; return false
        }
        let sections = completedChanges?.sections ?? []
        let stagedRows = sections.first(where: { $0.id == .staged })?.rows ?? []
        let remainingRows = sections.filter { $0.id == .unstaged || $0.id == .untracked }.flatMap(\.rows)
        let staged = Set(stagedRows.map { $0.id.path })
        let remaining = Set(remainingRows.map { $0.id.path })
        let processed = Set(batch.paths.prefix(batch.stagedCount))
        // Staging the working copy can restore a previously staged path to HEAD.
        // The exact index and all unprocessed paths still have to match.
        let matchesStaged = batch.stagesOnly
            ? staged.subtracting(processed) == batch.previouslyStaged.subtracting(processed)
            : staged == processed
        guard matchesStaged, stagedRows.count == staged.count,
              remaining == Set(batch.paths.dropFirst(batch.stagedCount)),
              remainingRows.count == batch.paths.count - batch.stagedCount else {
            batch.stopReason = .fileSetChanged; return false
        }
        var selection: MutationSelection
        if batch.stagedCount == batch.paths.count {
            if batch.stagesOnly {
                guard var outcome = completedMutation else { batch.stopReason = .stageFailed; return false }
                outcome.stageAllCompletedCount = batch.stagedCount
                completedMutation = outcome
                stagingBatch = nil
                return true
            }
            guard let message = batch.message, let branch = batch.branch, let digest = receipt.indexSHA256,
                  let stagedRow = completedChanges?.sections.first(where: { $0.id == .staged })?.rows.first else {
                batch.stopReason = .fileSetChanged; return false
            }
            let request = NativeGitCommitRequest(head: batch.head, branch: branch,
                indexSHA256: digest, message: message)
            guard request.hasUsableMessage else { batch.stopReason = .stageFailed; return false }
            selection = MutationSelection(sessionID: id, statusOperationID: receipt.operationID,
                statusGeneration: receipt.generation, rowID: stagedRow.id)
            selection.commit = request
        } else {
            let path = batch.paths[batch.stagedCount]
            let rowID = completedChanges?.sections.flatMap(\.rows).first {
                $0.id.path == path && ($0.id.group == .unstaged || $0.id.group == .untracked)
            }?.id
            guard let rowID, mutationAnchor(rowID) != nil else {
                batch.stopReason = .fileSetChanged; return false
            }
            selection = MutationSelection(sessionID: id, statusOperationID: receipt.operationID,
                statusGeneration: receipt.generation, rowID: rowID)
            selection.expectedIndex = batch.expectedIndex
        }
        guard let (anchor, intent) = resolvedMutation(selection), let makeMutationOperation else {
            batch.stopReason = .accessChanged; return false
        }
        batch.committing = selection.commit != nil
        let started = beginMutation(anchor: anchor, intent: intent, onFactoryRefusal: {
            batch.committing = false
            self.stopStagingBatch(batch, reason: .accessChanged)
        }) { id, generation, current in
            try makeMutationOperation(anchor, intent, id, generation, current)
        }
        if !started && stagingBatch === batch { batch.stopReason = .stageFailed }
        return started
    }

    private func resolvedMutation(_ selection: MutationSelection)
        -> (NativeGitPreviewSelection, NativeGitIndexMutationIntent)? {
        guard let receipt = completedReceipt else { return nil }
        let anchor: NativeGitPreviewSelection
        if let commit = selection.commit {
            guard selection.rowID.group == .staged, commit.hasUsableMessage,
                  commit.indexSHA256 == receipt.indexSHA256, commit.head == receipt.status.head,
                  commit.branch == receipt.status.branch,
                  let entry = receipt.status.entries.first(where: { $0.path.bytes == selection.rowID.path && $0.indexStatus != nil && $0.indexStatus != 46 }),
                  !receipt.status.entries.contains(where: { $0.kind == .unmerged }) else { return nil }
            anchor = NativeGitPreviewSelection(statusOperationID: receipt.operationID, statusGeneration: receipt.generation,
                sessionID: id, paneID: paneID, project: self.selection, entry: entry,
                head: receipt.status.head, branch: receipt.status.branch, scope: .staged)
            return (anchor, NativeGitIndexMutationIntent(commit: commit, statusOperationID: receipt.operationID,
                                                         statusGeneration: receipt.generation, sessionID: id))
        }
        guard let current = mutationAnchor(selection.rowID),
              selection.hunk == nil || selection.hunk?.preview == preview,
              selection.discardPreview == nil || selection.discardPreview == preview,
              selection.resolutionPreview == nil || selection.resolutionPreview == preview else { return nil }
        anchor = current
        let action: NativeGitIndexMutationIntent.Action = selection.discardPreview != nil ? .discard
            : (selection.rowID.group == .conflicts ? .resolve : anchor.scope == .staged ? .unstage : .stage)
        guard let intent = try? NativeGitIndexMutationIntent(action: action, rawPath: selection.rowID.path,
            statusOperationID: receipt.operationID, statusGeneration: receipt.generation, sessionID: id,
            hunk: selection.hunk, discardPreview: selection.discardPreview,
            resolutionPreview: selection.resolutionPreview, expectedIndex: selection.expectedIndex) else { return nil }
        return (anchor, intent)
    }

    func canMutate(selection: MutationSelection?) -> Bool {
        _ = notification
        guard let selection, selection.sessionID == id,
              selection.statusOperationID == completedReceipt?.operationID,
              selection.statusGeneration == completedReceipt?.generation else { return false }
        return stagingBatch == nil && !notifying && isCurrent && !refreshHeld && drainCalls == 0 && active == nil && mutation == nil &&
            makeMutationOperation != nil && resolvedMutation(selection) != nil
    }

    private func mutationAnchor(_ rowID: NativeGitChangesPresentation.Row.ID) -> NativeGitPreviewSelection? {
        guard let receipt = completedReceipt,
              completedChanges?.sections.contains(where: { $0.rows.contains { $0.id == rowID } }) == true else { return nil }
        let entries = receipt.status.entries.filter { $0.path.bytes == rowID.path }
        guard entries.count == 1 else { return nil }
        let entry = entries[0]
        guard entry.modes.allSatisfy({ ["000000", "100644", "100755"].contains($0) }),
              entry.submodule == nil || entry.submodule == "N..." else { return nil }
        let kind: NativeGitPreviewScope
        switch rowID.group {
        case .staged:
            guard entry.kind == .ordinary, entry.indexStatus != nil, entry.indexStatus != 46 else { return nil }
            kind = .staged
        case .unstaged:
            guard entry.kind == .ordinary, entry.worktreeStatus != nil, entry.worktreeStatus != 46 else { return nil }
            kind = .workingTree
        case .untracked:
            guard entry.kind == .untracked else { return nil }
            kind = .untracked
        case .conflicts:
            guard entry.kind == .unmerged else { return nil }
            kind = .workingTree
        case .recoveryMetadata: return nil
        }
        guard (try? NativeGitIndexMutationIntent(action: kind == .staged ? .unstage : .stage, rawPath: rowID.path,
            statusOperationID: receipt.operationID, statusGeneration: receipt.generation, sessionID: id)) != nil else { return nil }
        return NativeGitPreviewSelection(statusOperationID: receipt.operationID, statusGeneration: receipt.generation,
            sessionID: id, paneID: paneID, project: selection, entry: entry,
            head: receipt.status.head, branch: receipt.status.branch, scope: kind)
    }

    @discardableResult
    func mutate(selection: MutationSelection?) -> Bool {
        guard canMutate(selection: selection), let selection,
              let (anchor, intent) = resolvedMutation(selection), let makeMutationOperation else { return false }
        return beginMutation(anchor: anchor, intent: intent) { id, generation, current in
            try makeMutationOperation(anchor, intent, id, generation, current)
        }
    }

    var canMutateRepository: Bool { canReadRepositoryDetails && makeRepositoryMutation != nil }

    func mutateBranch(_ action: NativeGitBranchMutationRequest.Action, name: String, targetOID: String? = nil) {
        guard canMutateRepository, let receipt, let makeRepositoryMutation,
              let request = NativeGitBranchMutationRequest(action: action, name: name,
                  expectedHead: receipt.status.head, expectedBranch: receipt.status.branch, targetOID: targetOID) else { return }
        let intent = NativeGitIndexMutationIntent(branch: request, statusOperationID: receipt.operationID,
            statusGeneration: receipt.generation, sessionID: id)
        _ = beginMutation(anchor: nil, intent: intent) { id, generation, current in
            try makeRepositoryMutation(intent, id, generation, nil, current)
        }
    }

    func mutateWorktree(_ request: NativeGitWorktreeRequest, grant: NativeGitWorktreeDestinationGrant) -> Bool {
        guard canMutateRepository, let receipt, let makeRepositoryMutation else {
            grant.closeAfterDrain()
            return false
        }
        let intent = NativeGitIndexMutationIntent(worktree: request, statusOperationID: receipt.operationID,
            statusGeneration: receipt.generation, sessionID: id)
        return beginMutation(anchor: nil, intent: intent) { id, generation, current in
            do { return try makeRepositoryMutation(intent, id, generation, grant, current) }
            catch { grant.closeAfterDrain(); throw error }
        }
    }

    private func beginMutation(anchor: NativeGitPreviewSelection?, intent: NativeGitIndexMutationIntent,
        onFactoryRefusal: (() -> Void)? = nil,
        makeOperation: (UUID, UUID, @escaping @MainActor @Sendable () -> Bool) throws -> any NativeGitIndexMutationOperating
    ) -> Bool {
        let run = MutationRun(generation: UUID(), anchor: anchor, intent: intent)
        // Reserve before factory calls or Observation notification. A synchronous
        // reentrant click/freeze cannot mint another action or replace this owner.
        mutation = run; pending = nil; completedMutation = nil; pendingCommitAllStop = nil
        currentGeneration = run.generation; currentReadRevision = run.generation
        completedPreview = nil; previewFailureValue = nil
        do {
            let operation = try makeOperation(run.id, run.generation) { [weak self, weak run] in
                guard let self, let run else { return false }
                return self.mutationIsCurrent(run)
            }
            run.operation = operation
            guard operation.operationID == run.id, operation.generation == run.generation,
                  operation.selection == self.selection, operation.intent == intent else {
                run.cancelled = true; operation.cancel()
                startMutation(run); changed(); return false
            }
            if !mutationIsCurrent(run) { cancelMutation(run) }
            startMutation(run)
            changed()
            return !run.cancelled
        } catch {
            // Factory is synchronous and must not mint a lease before returning
            // an owner. The production factory constructs the owner only.
            mutation = nil
            completedMutation = .init(operationID: run.id, generation: run.generation, selection: self.selection,
                intent: intent, index: .notCommitted, blob: nil, failure: .accessRevoked,
                needsInspection: false, isSettled: true)
            onFactoryRefusal?()
            changed(); return false
        }
    }

    private func mutationIsCurrent(_ run: MutationRun) -> Bool {
        guard mutation === run, !run.cancelled, !retired, !refreshHeld, drainCalls == 0,
              scope.isCurrent, completedReceipt?.operationID == run.intent.statusOperationID,
              completedReceipt?.generation == run.intent.statusGeneration else { return false }
        if let commit = run.intent.commit {
            return completedReceipt?.indexSHA256 == commit.indexSHA256 &&
                completedReceipt?.status.head == commit.head && completedReceipt?.status.branch == commit.branch
        }
        if let expected = run.intent.expectedIndex,
           !expected.matches(completedReceipt?.indexSHA256) { return false }
        if let branch = run.intent.branch {
            return completedReceipt?.status.head == branch.expectedHead && completedReceipt?.status.branch == branch.expectedBranch
        }
        if run.intent.worktree != nil { return true }
        guard let anchor = run.anchor else { return false }
        let matching = completedReceipt?.status.entries.filter { $0.path.bytes == run.intent.rawPath }
        return matching?.count == 1 && matching?.first == anchor.entry &&
            completedReceipt?.status.head == anchor.head && completedReceipt?.status.branch == anchor.branch
    }

    private func startMutation(_ run: MutationRun) {
        guard run.operation != nil, run.task == nil else { return }
        run.task = Task { [self, run] in
            guard await executeMutation(run) else { return }
            run.task = nil
            finishMutation(run)
        }
    }

    private func executeMutation(_ run: MutationRun) async -> Bool {
        guard let operation = run.operation else { return false }
        if !mutationIsCurrent(run) || Task.isCancelled { operation.cancel() }
        let outcome = await operation.result()
        // Keep physical outcome even if cancellation or selection retirement
        // wins after commit. It must never be turned into cancelled/no-change.
        run.outcome = outcome
        if !operation.isSettled {
            _ = await operation.drain()
            if !operation.isSettled {
                run.cleanupPending = true; pending = nil; run.task = nil
                if outcomeMatches(outcome, run: run) { completedMutation = outcome }
                applyPendingCommitAllStop()
                if let batch = stagingBatch { stopStagingBatch(batch, reason: .cleanupIncomplete) }
                changed(); return false
            }
        }
        return true
    }

    private func outcomeMatches(_ outcome: NativeGitIndexMutationOperation.Outcome, run: MutationRun) -> Bool {
        outcome.operationID == run.id && outcome.generation == run.generation &&
            outcome.selection == selection && outcome.intent == run.intent
    }
    private func finishMutation(_ run: MutationRun) {
        guard mutation === run, run.task == nil, run.operation?.isSettled == true else { return }
        let outcome = run.operation?.latestOutcome ?? run.outcome
        run.operation = nil; mutation = nil
        if let outcome, outcomeMatches(outcome, run: run) { completedMutation = outcome }
        else {
            completedMutation = .init(operationID: run.id, generation: run.generation, selection: selection,
                intent: run.intent, index: .publicationUnknown, blob: nil, failure: .unavailable,
                needsInspection: true, isSettled: true)
        }
        applyPendingCommitAllStop()
        var preservingBatch = false
        if let batch = stagingBatch {
            if batch.committing {
                stagingBatch = nil
            } else if !run.cancelled, let outcome = completedMutation,
                      outcome.failure == nil, !outcome.needsInspection, outcome.isSettled,
                      case .committed(let published) = outcome.index,
                      run.intent.action == .stage,
                      run.intent.rawPath == batch.paths[batch.stagedCount] {
                batch.stagedCount += 1
                batch.expectedIndex = .sha256(published.candidate.sha256)
                batch.awaitingStatus = true
                preservingBatch = true
            } else {
                if let outcome = completedMutation,
                   case .committed = outcome.index,
                   run.intent.action == .stage,
                   batch.stagedCount < batch.paths.count,
                   run.intent.rawPath == batch.paths[batch.stagedCount] {
                    batch.stagedCount += 1
                }
                let reason: CommitAllStop.Reason
                if run.cancelled { reason = .cancelled }
                else if completedMutation?.index == .publicationUnknown { reason = .stagePublicationUnknown }
                else if completedMutation?.isSettled == false { reason = .cleanupIncomplete }
                else if completedMutation?.failure == .accessRevoked { reason = .accessChanged }
                else if completedMutation?.failure == .repositoryChanged { reason = .repositoryChanged }
                else { reason = .stageFailed }
                stopStagingBatch(batch, reason: reason)
            }
        }
        failedStage = retryableStage(from: completedMutation, run: run)
        // Invalidate old status before any user callback can admit another action.
        completedReceipt = nil; completedChanges = nil; selectedPreview = nil; completedPreview = nil
        if let outcome = completedMutation, outcome.index != .notCommitted || outcome.commitHash != nil ||
            outcome.discarded || outcome.branchResult != nil || outcome.worktreeResult != nil || outcome.needsInspection {
            NativeGitSessionObservations.shared.repositoryChanged(root: selection.rootIdentity, sourceID: id,
                preservingSourceBatch: preservingBatch)
        } else { repositoryChanged() }
        changed()
    }

    private func retryableStage(from outcome: NativeGitIndexMutationOperation.Outcome?, run: MutationRun)
        -> (operationID: UUID, anchor: NativeGitPreviewSelection)? {
        guard let outcome, let anchor = run.anchor, !run.cancelled, outcome.index == .notCommitted,
              outcome.isSettled, !outcome.needsInspection, outcome.intent.action == .stage,
              outcome.intent.hunk == nil, outcome.intent.expectedIndex == nil else { return nil }
        switch outcome.failure {
        case .busy, .indexLocked, .repositoryChanged, .staleSelection, .timedOut, .commandFailed:
            return (outcome.operationID, anchor)
        default: return nil
        }
    }

    private func cancelMutation(_ run: MutationRun) {
        run.cancelled = true
        if run.cleanupDeadline == nil { run.cleanupDeadline = .now.advanced(by: .seconds(5)) }
        run.operation?.cancel(); run.task?.cancel()
    }
    private func startMutationDrain(_ run: MutationRun) {
        guard let operation = run.operation, run.drainTask == nil || run.drainFinished else { return }
        run.drainFinished = false
        run.drainTask = Task { [self, run, operation] in
            _ = await operation.drain()
            run.drainFinished = true
            if operation.isSettled, run.task == nil { finishMutation(run) }
        }
    }
    private func drainMutation(_ run: MutationRun) async -> Bool {
        cancelMutation(run)
        var requested = false
        while mutation === run {
            if run.task == nil, run.operation?.isSettled == true { finishMutation(run); return mutation == nil }
            if !requested, run.operation != nil { startMutationDrain(run); requested = true }
            if mutation !== run { return mutation == nil }
            guard ContinuousClock.now < run.cleanupDeadline! else {
                run.cleanupPending = true; changed(); return false
            }
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(20)) { continuation.resume() }
            }
        }
        return mutation == nil
    }

    /// A mutation in any window invalidates observations of this physical root.
    /// This is an invalidation signal only; it carries no file data or authority.
    fileprivate func repositoryChanged(refresh: Bool = true, preservingStagingBatch: Bool = false) {
        cancel(preservingStagingBatch: preservingStagingBatch,
               commitAllStopReason: .repositoryChanged)
        completedReceipt = nil; completedChanges = nil; selectedPreview = nil; completedPreview = nil
        clearRepositoryDetails()
        if !refresh || refreshHeld || drainCalls != 0 || !isCurrent {
            pending = nil
            if let active { cancel(active) }
            changed(); return
        }
        self.refresh(preservingStagingBatch: preservingStagingBatch)
    }

    static func workingTreeChanged(root: ProjectFileIdentity) {
        NativeGitSessionObservations.shared.repositoryChanged(root: root, sourceID: nil)
    }

    func waitForMutation() async { await mutation?.task?.value }

    private func changed() {
        guard !notifying else { return }
        notifying = true
        notification &+= 1
        notifying = false
    }

    private func startPendingRequest() {
        guard let request = pending, !refreshHeld, drainCalls == 0, active == nil, mutation == nil, isCurrent else { return }
        pending = nil
        let authorization: ProjectRepositoryReadAuthorization
        do { authorization = try scope.authorizeOperation() }
        catch { retire(); return }
        let run = Run(generation: currentGeneration, request: request)
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        active = run
        run.task = Task { [self, run] in
            let outcome: NativeGitReadOperation.Outcome
            do {
                let owned: any NativeGitReadOperating
                switch request {
                case .status: owned = try await makeOperation(authorization, run.id, run.generation, deadline)
                case .selectedFile(let anchor):
                    guard let makePreviewOperation else { throw NativeGitReadOperation.Failure.unsupportedRepository }
                    owned = try await makePreviewOperation(authorization, run.id, run.generation, deadline, anchor)
                default:
                    guard let makeRepositoryRead else { throw NativeGitReadOperation.Failure.unsupportedRepository }
                    owned = try await makeRepositoryRead(authorization, run.id, run.generation, deadline, request)
                }
                // Adopt before checking cancellation. Every late lease becomes
                // an operation responsible for its successful claim and close.
                run.operation = owned
                if !isCurrent || currentGeneration != run.generation || Task.isCancelled { owned.cancel() }
                outcome = await owned.result()
                if !owned.isSettled {
                    let drained = await owned.drain()
                    if !drained || !owned.isSettled {
                        if let batch = stagingBatch {
                            stopStagingBatch(batch, reason: .cleanupIncomplete)
                        }
                        run.cleanupPending = true; pending = nil; run.task = nil
                        changed()
                        return
                    }
                }
                run.operation = nil
            } catch {
                // The production factory either returns the allocated lease in
                // its owner or finishes cleanup before it throws.
                outcome = .failed(Task.isCancelled ? .cancelled : .accessRevoked)
            }
            run.task = nil
            guard active === run else { return }
            active = nil
            if isCurrent, currentGeneration == run.generation {
                publish(outcome, for: run)
            }
            if let batch = stagingBatch, batch.awaitingStatus {
                batch.awaitingStatus = false
                if !advanceStagingBatch(batch) { stopStagingBatch(batch, reason: batch.stopReason) }
            }
            changed()
            startPendingRequest()
        }
        // Both the private owner and its task are in place before reentrancy.
        changed()
    }

    private func publish(_ outcome: NativeGitReadOperation.Outcome, for run: Run) {
        func failure(_ outcome: NativeGitReadOperation.Outcome) -> NativeGitReadOperation.Failure {
            switch outcome {
            case .failed(let reason), .cleanupIncomplete(let reason): return reason
            default: return .accessRevoked
            }
        }
        switch run.request {
        case .status:
            completedGeneration = run.generation
            if case .ready(let value) = outcome, value.operationID == run.id,
               value.generation == run.generation, value.selection == selection {
                completedReceipt = value; completedChanges = NativeGitChangesPresentation(snapshot: value.status, recognizedRecoveryPaths: value.recognizedRecoveryPaths)
                statusRefreshedAt = Date()
                completedFailure = nil; completedPhase = .ready
            } else {
                let reason = failure(outcome)
                completedReceipt = nil; completedChanges = nil; completedFailure = reason
                completedPhase = reason == .cancelled ? .cancelled : .failed
            }
        case .selectedFile(let anchor):
            previewCompletedGeneration = run.generation
            if case .previewReady(let value) = outcome, value.operationID == run.id,
               value.generation == run.generation, value.selection == selection,
               value.anchor == anchor, selectedPreview == anchor,
               completedReceipt?.operationID == anchor.statusOperationID,
               completedReceipt?.generation == anchor.statusGeneration {
                completedPreview = value; previewFailureValue = nil; previewCompletedPhase = .ready
            } else {
                let reason = failure(outcome)
                completedPreview = nil; previewFailureValue = reason
                previewCompletedPhase = reason == .cancelled ? .cancelled : .failed
            }
        default:
            func matches(_ operation: UUID, _ generation: UUID, _ owner: ProjectSelectionContext,
                         _ status: GitStatusSnapshot) -> Bool {
                operation == run.id && generation == run.generation && owner == selection &&
                    status.head == completedReceipt?.status.head && status.branch == completedReceipt?.status.branch
            }
            switch (run.request, outcome) {
            case (.branches, .branchesReady(let value)) where matches(value.operationID, value.generation, value.selection, value.status):
                branches = value.branches
            case (.history(let skip), .historyReady(let value)) where skip == value.skip &&
                matches(value.operationID, value.generation, value.selection, value.status):
                history = value
            case (.commitFiles(let oid), .commitFilesReady(let value)) where oid == value.oid &&
                matches(value.operationID, value.generation, value.selection, value.status):
                commitFiles = value
            case (.commitDiff(let oid, let path), .commitDiffReady(let value)) where oid == value.oid &&
                path == value.path && matches(value.operationID, value.generation, value.selection, value.status):
                commitDiff = value
            case (.worktrees, .worktreesReady(let value)) where matches(value.operationID, value.generation, value.selection, value.status):
                worktrees = value.worktrees
            default: repositoryReadFailure = failure(outcome)
            }
        }
    }

    /// A status receipt is the only source for this convenience selection. A
    /// former row may move between staged and unstaged after an explicit action.
    var suggestedPreviewRowID: NativeGitChangesPresentation.Row.ID? {
        _ = notification
        return preferredOrSolePreviewRowID()
    }

    private func preferredOrSolePreviewRowID() -> NativeGitChangesPresentation.Row.ID? {
        guard let changes = completedChanges else { return nil }
        let rows = changes.sections.flatMap(\.rows).filter { $0.id.group != .recoveryMetadata }
        if let preferredPreviewRowID {
            if rows.contains(where: { $0.id == preferredPreviewRowID }) { return preferredPreviewRowID }
            let matching = rows.filter { $0.id.path == preferredPreviewRowID.path }
            if let row = matching.first(where: { $0.id.group == .unstaged }) ?? matching.first {
                return row.id
            }
        }
        guard let path = rows.first?.id.path, rows.allSatisfy({ $0.id.path == path }) else { return nil }
        return (rows.first { $0.id.group == .unstaged } ?? rows.first)?.id
    }
}

/// MainActor weak membership; no observer task can extend a window's lifetime.
@MainActor
private final class NativeGitSessionObservations {
    static let shared = NativeGitSessionObservations()
    private final class Weak { weak var value: NativeGitSession?; init(_ value: NativeGitSession) { self.value = value } }
    private var sessions: [UUID: Weak] = [:]
    func register(_ session: NativeGitSession) {
        sessions = sessions.filter { $0.value.value != nil }; sessions[session.id] = Weak(session)
    }
    func repositoryChanged(root: ProjectFileIdentity, sourceID: UUID?, preservingSourceBatch: Bool = false) {
        let current = sessions.values.compactMap(\.value).filter { $0.selection.rootIdentity == root }
        for session in current {
            session.repositoryChanged(refresh: sourceID == nil || session.id == sourceID,
                preservingStagingBatch: preservingSourceBatch && session.id == sourceID)
        }
    }
}
