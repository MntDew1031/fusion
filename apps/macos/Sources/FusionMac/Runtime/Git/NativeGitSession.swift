import Foundation
import FusionCore
import Observation

/// Window/pane owner for native Git reads and explicit index actions. Views never own cleanup.
@MainActor
@Observable
final class NativeGitSession {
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
    @ObservationIgnored private let makeMutationOperation: MakeMutationOperation?
    @ObservationIgnored private var completedMutation: NativeGitIndexMutationOperation.Outcome?
    @ObservationIgnored private var currentGeneration = UUID()
    @ObservationIgnored private var currentReadRevision = UUID()
    @ObservationIgnored private var completedGeneration: UUID?
    @ObservationIgnored private var completedPhase: Phase = .idle
    @ObservationIgnored private var completedReceipt: NativeGitReadOperation.Receipt?
    @ObservationIgnored private var completedChanges: NativeGitChangesPresentation?
    @ObservationIgnored private var completedFailure: NativeGitReadOperation.Failure?
    @ObservationIgnored private var pending: NativeGitReadRequest?
    @ObservationIgnored private var selectedPreview: NativeGitPreviewSelection?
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
        return isCurrent && !refreshHeld && drainCalls == 0 && makePreviewOperation != nil &&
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
        previewCompletedGeneration = currentGeneration; previewCompletedPhase = .reading
        pending = .selectedFile(anchor)
        if let active { cancel(active); changed() }
        else { startPendingRequest() }
        return true
    }

    var canReadRepositoryDetails: Bool {
        isCurrent && receipt != nil && !notifying && !refreshHeld && !isBusy &&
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
    func refresh() {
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

    func cancel() {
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
            if selectedPreview != nil || mutation != nil {
                // A loss hold invalidates preview publication but not the
                // captured read revision used by its cleanup receipt.
                cancel()
            }
            pending = nil
        }
        changed()
    }

    func retire() {
        guard !retired else { return }
        retired = true; scope.revoke(); cancel()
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
            resolutionPreview: selection.resolutionPreview) else { return nil }
        return (anchor, intent)
    }

    func canMutate(selection: MutationSelection?) -> Bool {
        _ = notification
        guard let selection, selection.sessionID == id,
              selection.statusOperationID == completedReceipt?.operationID,
              selection.statusGeneration == completedReceipt?.generation else { return false }
        return !notifying && isCurrent && !refreshHeld && drainCalls == 0 && active == nil && mutation == nil &&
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
        makeOperation: (UUID, UUID, @escaping @MainActor @Sendable () -> Bool) throws -> any NativeGitIndexMutationOperating
    ) -> Bool {
        let run = MutationRun(generation: UUID(), anchor: anchor, intent: intent)
        // Reserve before factory calls or Observation notification. A synchronous
        // reentrant click/freeze cannot mint another action or replace this owner.
        mutation = run; pending = nil; completedMutation = nil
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
        guard let operation = run.operation, run.task == nil else { return }
        run.task = Task { [self, run, operation] in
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
                    changed(); return
                }
            }
            run.task = nil
            finishMutation(run)
        }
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
        // Invalidate old status before any user callback can admit another action.
        completedReceipt = nil; completedChanges = nil; selectedPreview = nil; completedPreview = nil
        if let outcome = completedMutation, outcome.index != .notCommitted || outcome.commitHash != nil ||
            outcome.discarded || outcome.branchResult != nil || outcome.worktreeResult != nil || outcome.needsInspection {
            NativeGitSessionObservations.shared.repositoryChanged(root: selection.rootIdentity, sourceID: id)
        } else { repositoryChanged() }
        changed()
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
    fileprivate func repositoryChanged(refresh: Bool = true) {
        cancel()
        completedReceipt = nil; completedChanges = nil; selectedPreview = nil; completedPreview = nil
        clearRepositoryDetails()
        if !refresh || refreshHeld || drainCalls != 0 || !isCurrent {
            pending = nil
            if let active { cancel(active) }
            changed(); return
        }
        self.refresh()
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
    func repositoryChanged(root: ProjectFileIdentity, sourceID: UUID?) {
        let current = sessions.values.compactMap(\.value).filter { $0.selection.rootIdentity == root }
        for session in current { session.repositoryChanged(refresh: sourceID == nil || session.id == sourceID) }
    }
}
