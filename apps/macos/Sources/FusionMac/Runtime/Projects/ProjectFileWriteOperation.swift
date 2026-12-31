import Darwin
import Foundation
import FusionCore

enum ProjectFileWriteOperationError: String, Error, Equatable, Sendable {
    case staleOperation
    case invalidState
    case coordinationFailed
    case sourceChanged
}

struct ProjectFileWriteOperationKey: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    let accessKey: ProjectFileWriteAccessKey
    let generation: UUID
    var description: String { "ProjectFileWriteOperationKey([redacted])" }
    var debugDescription: String { description }
}

/// S1c coordination is synchronous. The selected URL is supplied only by the
/// sealed access owner; callers of ProjectFileWriteOperation never provide one.
protocol ProjectFileWriteCoordinating: Sendable {
    func coordinate(writingItemAt selectedURL: URL,
                    accessor: (_ coordinatedURL: URL) throws -> Void) throws
}

/// One owned result, visible only after the operation's terminal/service drain.
/// Its initializer is confined to the authoritative operation owner below.
final class ProjectFileWriteVerifiedResult: @unchecked Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    struct Payload: Sendable {
        let operationKey: ProjectFileWriteOperationKey
        let oldSource: EditorSourceBinding
        let oldIdentity: ProjectFileIdentity
        let committedIdentity: ProjectFileIdentity
        let oldBaseline: ProjectFileWriteRecoveryPayloadLinkV1
        let sourceContractSHA256: String
        let proposedBytes: Data
        let format: EditorTextFormat
    }
    private let lock = NSLock()
    private var owned: (Payload, ProjectResourceBudget.Reservation)?

    fileprivate init(payload: Payload, reservation: ProjectResourceBudget.Reservation) {
        owned = (payload, reservation)
    }

    /// Validation and application occur synchronously in the editor's actor.
    /// Every attempt consumes ownership, including a foreign key or rejection.
    @MainActor
    func consume(expecting operationKey: ProjectFileWriteOperationKey,
                 _ validateAndApply: (Payload) throws -> Bool) rethrows -> Bool {
        guard let (payload, reservation) = claim() else { return false }
        defer { reservation.release() }
        guard payload.operationKey == operationKey else { return false }
        return try validateAndApply(payload)
    }

    private func claim() -> (Payload, ProjectResourceBudget.Reservation)? {
        lock.lock(); defer { lock.unlock() }
        let value = owned; owned = nil; return value
    }

    deinit { owned?.1.release() }
    var description: String { "ProjectFileWriteVerifiedResult([redacted])" }
    var debugDescription: String { description }
}

/// One retained S1a submission and reservation. Construction is module-only and
/// the exact owner can enter an operation only through Mint's one-shot transfer.
final class ProjectFileWriteOperationOwner: @unchecked Sendable {
    private enum State: Equatable {
        case prepared
        case running
        case coordinating(UUID)
        case commitAdmitted(cancellationRequested: Bool)
        case cancelledBeforeCommit
        case finishing
        case finished
    }

    struct Coordination: Sendable {
        let access: ProjectFileWriteTransferredAccess
        let accessorGeneration: UUID
    }

    let attemptKey: EditorWriteAttemptKey
    private let lock = NSLock()
    private let submittedFormat: EditorTextFormat?
    private var pendingVerifiedResult: ProjectFileWriteVerifiedResult?
    private var attempt: EditorWriteAttempt?
    private var reservation: ProjectResourceBudget.Reservation?
    private var operationKey: ProjectFileWriteOperationKey?
    private var transferredAccess: ProjectFileWriteTransferredAccess?
    private var state: State = .prepared
    private var executorActive = false
    private var preparedSnapshotBorrowActive = false
    private var snapshotAdmissionClosed = false
    private var activeSnapshotCallbacks = 0
    private var snapshotDrainWaiters: [CheckedContinuation<Void, Never>] = []
    private var terminalCapturedCheckpoint: (@Sendable () async -> Void)?
    private var terminalPending: ProjectFileWriteOperation.TerminalObservation?
    private var terminal: ProjectFileWriteOperation.TerminalObservation?
    private var terminalWaiters: [CheckedContinuation<ProjectFileWriteOperation.TerminalObservation, Never>] = []

    init(precondition: EditorSaveBytePrecondition, ownerGeneration: UUID,
         reservation: ProjectResourceBudget.Reservation, submittedFormat: EditorTextFormat? = nil) throws {
        let attempt = try EditorWriteAttempt(
            precondition: precondition, ownerGeneration: ownerGeneration)
        self.submittedFormat = submittedFormat
        self.attempt = attempt
        self.attemptKey = attempt.key
        self.reservation = reservation
    }

    deinit { reservation?.release() }

    func releaseUnsealed() {
        lock.lock(); defer { lock.unlock() }
        guard operationKey == nil, transferredAccess == nil, state == .prepared else { return }
        attempt = nil
        reservation?.release()
        reservation = nil
        state = .finished
    }

    func seal(
        access: ProjectFileWriteTransferredAccess,
        generation: UUID,
        terminalCapturedCheckpoint: @escaping @Sendable () async -> Void
    ) throws -> ProjectFileWriteOperation {
        lock.lock(); defer { lock.unlock() }
        guard operationKey == nil, transferredAccess == nil, state == .prepared,
              access.key.attemptKey == attemptKey else {
            throw ProjectFileWriteOperationError.staleOperation
        }
        let key = ProjectFileWriteOperationKey(accessKey: access.key, generation: generation)
        operationKey = key
        transferredAccess = access
        self.terminalCapturedCheckpoint = terminalCapturedCheckpoint
        return ProjectFileWriteOperation(key: key, owner: self)
    }

    /// Read-only enrollment against the still-unstarted exact submission. This
    /// dedicated borrow fences begin without holding the owner lock across UI
    /// validation, and participates in the same terminal snapshot drain.
    func withPreparedSnapshot(expecting expected: ProjectFileWriteOperationKey,
        _ body: (UnsafeRawBufferPointer, UnsafeRawBufferPointer) throws -> Void) throws {
        lock.lock()
        guard operationKey == expected, state == .prepared, !executorActive,
              !preparedSnapshotBorrowActive, !snapshotAdmissionClosed,
              terminal == nil, terminalPending == nil,
              let attempt, !attempt.cancellationRequested else {
            lock.unlock(); throw ProjectFileWriteOperationError.staleOperation
        }
        preparedSnapshotBorrowActive = true
        activeSnapshotCallbacks += 1
        let snapshot = attempt.snapshot
        lock.unlock()
        defer {
            lock.lock(); preparedSnapshotBorrowActive = false; lock.unlock()
            finishSnapshotCallback()
        }
        try snapshot.baselineBytes.withUnsafeBytes { baseline in
            try snapshot.proposedBytes.withUnsafeBytes { proposed in
                try body(baseline, proposed)
            }
        }
        lock.lock()
        let stillPrepared = operationKey == expected && state == .prepared
            && !executorActive && !snapshotAdmissionClosed && terminal == nil
            && terminalPending == nil && self.attempt?.cancellationRequested == false
        lock.unlock()
        guard stillPrepared else { throw ProjectFileWriteOperationError.staleOperation }
    }

    func withSnapshot(expecting expected: ProjectFileWriteOperationKey,
                      _ body: (UnsafeRawBufferPointer, UnsafeRawBufferPointer) throws -> Void) throws {
        lock.lock()
        guard operationKey == expected, !snapshotAdmissionClosed,
              state != .finishing, state != .finished,
              terminal == nil, let snapshot = attempt?.snapshot else {
            lock.unlock()
            throw ProjectFileWriteOperationError.staleOperation
        }
        activeSnapshotCallbacks += 1
        lock.unlock()
        defer { finishSnapshotCallback() }
        try snapshot.baselineBytes.withUnsafeBytes { baseline in
            try snapshot.proposedBytes.withUnsafeBytes { proposed in
                try body(baseline, proposed)
            }
        }
    }

    private func finishSnapshotCallback() {
        lock.lock()
        precondition(activeSnapshotCallbacks > 0)
        activeSnapshotCallbacks -= 1
        let waiters: [CheckedContinuation<Void, Never>]
        if snapshotAdmissionClosed, activeSnapshotCallbacks == 0 {
            waiters = snapshotDrainWaiters
            snapshotDrainWaiters.removeAll()
        } else {
            waiters = []
        }
        lock.unlock()
        for waiter in waiters { waiter.resume() }
    }

    /// Freezes new byte views and joins every already-admitted nonescaping
    /// callback. The authoritative attempt remains retained throughout.
    func closeSnapshotAdmissionAndWait(
        expecting expected: ProjectFileWriteOperationKey
    ) async -> Bool {
        guard let alreadyDrained = closeSnapshotAdmission(expecting: expected) else {
            return false
        }
        guard !alreadyDrained else { return true }
        await withCheckedContinuation { continuation in
            lock.lock()
            if activeSnapshotCallbacks == 0 {
                lock.unlock()
                continuation.resume()
            } else {
                snapshotDrainWaiters.append(continuation)
                lock.unlock()
            }
        }
        return true
    }

    private func closeSnapshotAdmission(
        expecting expected: ProjectFileWriteOperationKey
    ) -> Bool? {
        lock.lock()
        guard operationKey == expected, executorActive,
              terminalPending == nil, terminal == nil else {
            lock.unlock()
            return nil
        }
        snapshotAdmissionClosed = true
        let alreadyDrained = activeSnapshotCallbacks == 0
        lock.unlock()
        return alreadyDrained
    }

    func begin(expecting expected: ProjectFileWriteOperationKey) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard operationKey == expected, state == .prepared, !preparedSnapshotBorrowActive, var attempt,
              attempt.begin(expecting: attemptKey) else { return false }
        self.attempt = attempt
        state = .running
        return true
    }

    /// Returns whether cancellation was accepted and whether this caller must
    /// start the owner-retained cleanup executor.
    func requestCancellation(expecting expected: ProjectFileWriteOperationKey)
        -> (accepted: Bool, startFinalization: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard operationKey == expected, state != .finishing, state != .finished,
              var attempt,
              attempt.requestCancellation(expecting: attemptKey) else {
            return (false, false)
        }
        self.attempt = attempt
        switch state {
        case .prepared, .running, .coordinating:
            state = .cancelledBeforeCommit
        case .commitAdmitted:
            state = .commitAdmitted(cancellationRequested: true)
        case .cancelledBeforeCommit, .finishing, .finished:
            return (false, false)
        }
        return (true, !executorActive)
    }

    func prepareCoordination(expecting expected: ProjectFileWriteOperationKey) throws -> Coordination {
        lock.lock(); defer { lock.unlock() }
        guard operationKey == expected, state == .running, !executorActive,
              let transferredAccess else {
            throw ProjectFileWriteOperationError.invalidState
        }
        let accessorGeneration = UUID()
        executorActive = true
        state = .coordinating(accessorGeneration)
        return Coordination(access: transferredAccess,
                            accessorGeneration: accessorGeneration)
    }

    func enterAccessor(expecting expected: ProjectFileWriteOperationKey,
                       generation: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard operationKey == expected,
              state == .coordinating(generation), executorActive else { return false }
        return true
    }

    func leaveAccessor(expecting expected: ProjectFileWriteOperationKey,
                       generation: UUID) {
        lock.lock(); defer { lock.unlock() }
        guard operationKey == expected, executorActive else { return }
        if state == .coordinating(generation) { state = .running }
    }

    func admitCommit(expecting expected: ProjectFileWriteOperationKey,
                     accessorGeneration: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard operationKey == expected, state == .coordinating(accessorGeneration),
              var attempt,
              attempt.recordCommitMayHaveHappened(expecting: attemptKey) else { return false }
        self.attempt = attempt
        state = .commitAdmitted(cancellationRequested: attempt.cancellationRequested)
        return true
    }

    /// Step 3: capture the only content-free terminal value while S1a ownership
    /// and the service-retention entry are both still live.
    fileprivate func acceptVerifiedCleanup(_ proof: ProjectFileWriteVerifiedCleanupProof,
        expecting expected: ProjectFileWriteOperationKey) throws {
        lock.lock(); defer { lock.unlock() }
        guard operationKey == expected, case .commitAdmitted = state,
              executorActive, !snapshotAdmissionClosed, activeSnapshotCallbacks > 0,
              terminal == nil, pendingVerifiedResult == nil,
              let attempt, let reservation, let submittedFormat,
              proof.attemptKey == attemptKey, proof.claim(expecting: attemptKey),
              proof.baseline.byteCount == attempt.snapshot.baselineBytes.count,
              proof.proposal.byteCount == attempt.snapshot.proposedBytes.count,
              proof.baseline.sha256 == ProjectFileWriteRecoveryStore.sha256(attempt.snapshot.baselineBytes),
              proof.proposal.sha256 == ProjectFileWriteRecoveryStore.sha256(attempt.snapshot.proposedBytes) else {
            throw ProjectFileWriteOperationError.invalidState
        }
        let oldIdentity = try Self.fileIdentity(proof.oldIdentity)
        let committedIdentity = try Self.fileIdentity(proof.committedIdentity)
        guard oldIdentity == expected.accessKey.oldSourceIdentity else {
            throw ProjectFileWriteOperationError.staleOperation
        }
        var demands: [ProjectResourceBudget.Demand] = [.init(.activeSourceSave)]
        if !attempt.snapshot.proposedBytes.isEmpty {
            demands.append(.init(.retainedSourceSaveByte, attempt.snapshot.proposedBytes.count))
        }
        let partition = try reservation.partition(demands)
        pendingVerifiedResult = ProjectFileWriteVerifiedResult(payload: .init(
            operationKey: expected, oldSource: expected.accessKey.context.source,
            oldIdentity: oldIdentity, committedIdentity: committedIdentity,
            oldBaseline: proof.baseline, sourceContractSHA256: proof.sourceContractSHA256,
            proposedBytes: attempt.snapshot.proposedBytes, format: submittedFormat), reservation: partition)
    }

    private static func fileIdentity(_ identity: ProjectFileWriteRecoveryIdentityV1) throws -> ProjectFileIdentity {
        guard identity.kind == .regular, identity.linkCount == 1,
              identity.generation <= UInt64(UInt32.max) else { throw ProjectFileWriteOperationError.invalidState }
        var metadata = Darwin.stat()
        metadata.st_dev = dev_t(truncatingIfNeeded: identity.device)
        metadata.st_ino = ino_t(identity.inode)
        metadata.st_gen = UInt32(identity.generation)
        metadata.st_mode = mode_t(S_IFREG)
        return try ProjectDescriptorIdentity(metadata: metadata).fileIdentity
    }

    fileprivate func takeVerifiedResult(expecting expected: ProjectFileWriteOperationKey) -> ProjectFileWriteVerifiedResult? {
        lock.lock(); defer { lock.unlock() }
        guard operationKey == expected, state == .finished, terminal != nil,
              attempt == nil, reservation == nil, transferredAccess == nil else { return nil }
        let result = pendingVerifiedResult
        pendingVerifiedResult = nil
        return result
    }

    func captureTerminal(expecting expected: ProjectFileWriteOperationKey,
                         executionFailed: Bool)
        -> ProjectFileWriteOperation.TerminalObservation? {
        lock.lock(); defer { lock.unlock() }
        guard operationKey == expected, executorActive,
              snapshotAdmissionClosed, activeSnapshotCallbacks == 0,
              terminalPending == nil, terminal == nil, var attempt else { return nil }
        if executionFailed { pendingVerifiedResult = nil }
        let cancellation = attempt.cancellationRequested
        let risk = attempt.commitMayHaveHappened
        let resolution: ProjectFileWriteOperation.TerminalObservation.Resolution
        if risk {
            resolution = .commitRisk
            if attempt.phase == .running {
                _ = attempt.receive(EditorWriteReport(key: attemptKey, disposition: .uncertain))
            }
        } else if cancellation {
            resolution = .cancelledBeforeCommit
            if attempt.phase == .running {
                _ = attempt.receive(EditorWriteReport(
                    key: attemptKey, disposition: .notCommitted(.cancelled)))
            }
        } else if executionFailed {
            resolution = .failedBeforeCommit
            if attempt.phase == .running {
                _ = attempt.receive(EditorWriteReport(
                    key: attemptKey, disposition: .notCommitted(.failed)))
            }
        } else {
            resolution = .completedWithoutCommit
            if attempt.phase == .running {
                _ = attempt.receive(EditorWriteReport(
                    key: attemptKey, disposition: .notCommitted(.failed)))
            }
        }
        self.attempt = attempt
        state = .finishing
        let observation = ProjectFileWriteOperation.TerminalObservation(
            resolution: resolution,
            cancellationRequested: cancellation,
            commitMayHaveHappened: risk)
        terminalPending = observation
        return observation
    }

    /// Test-only lifecycle observation is injected at construction and carries
    /// no operation data. Claiming it is one-shot and can occur only after the
    /// terminal value is fixed but before the S1a submission is released.
    func runTerminalCapturedCheckpoint(
        expecting expected: ProjectFileWriteOperationKey
    ) async -> Bool {
        guard let checkpoint = claimTerminalCapturedCheckpoint(expecting: expected) else {
            return false
        }
        await checkpoint()
        return true
    }

    private func claimTerminalCapturedCheckpoint(
        expecting expected: ProjectFileWriteOperationKey
    ) -> (@Sendable () async -> Void)? {
        lock.lock(); defer { lock.unlock() }
        guard operationKey == expected, state == .finishing,
              terminalPending != nil, terminal == nil,
              let checkpoint = terminalCapturedCheckpoint else { return nil }
        terminalCapturedCheckpoint = nil
        return checkpoint
    }

    /// Step 4: drop the authoritative attempt/snapshot and explicitly return the
    /// complete S0 reservation before service retention can be released.
    func releaseSubmission(expecting expected: ProjectFileWriteOperationKey) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard operationKey == expected, state == .finishing,
              snapshotAdmissionClosed, activeSnapshotCallbacks == 0,
              terminalPending != nil, attempt != nil else { return false }
        attempt = nil
        reservation?.release()
        reservation = nil
        transferredAccess = nil
        return true
    }

    /// Final publication occurs only after the caller has joined service-entry
    /// removal. Every waiter observes the same fixed value.
    func publish(_ observation: ProjectFileWriteOperation.TerminalObservation,
                 expecting expected: ProjectFileWriteOperationKey) {
        lock.lock()
        guard operationKey == expected, state == .finishing,
              terminalPending == observation, terminal == nil else {
            lock.unlock(); return
        }
        terminalPending = nil
        terminal = observation
        state = .finished
        executorActive = false
        let waiters = terminalWaiters
        terminalWaiters.removeAll()
        lock.unlock()
        for waiter in waiters { waiter.resume(returning: observation) }
    }

    func terminalObservation() async -> ProjectFileWriteOperation.TerminalObservation {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let terminal {
                lock.unlock()
                continuation.resume(returning: terminal)
            } else {
                terminalWaiters.append(continuation)
                lock.unlock()
            }
        }
    }
}

final class ProjectFileWriteCommitGate: @unchecked Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    private let capability: ProjectFileWriteExecutionCapability

    fileprivate init(capability: ProjectFileWriteExecutionCapability) {
        self.capability = capability
    }

    @discardableResult
    func admitCommit() -> Bool {
        do {
            // S1c's compatibility surface now traverses the same exact-target
            // revalidation and source -> service -> operation admission as the
            // production writer. Its closure remains deliberately non-mutating.
            try capability.admitCommit {}
            return true
        } catch {
            return false
        }
    }

    var description: String { "ProjectFileWriteCommitGate([redacted])" }
    var debugDescription: String { description }
}

/// A sealed, one-use orchestration wrapper. It has no URL, descriptor, mutation,
/// report or completion-authority surface.
final class ProjectFileWriteOperation: @unchecked Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    struct TerminalObservation: Equatable, Sendable,
        CustomStringConvertible, CustomDebugStringConvertible {
        enum Resolution: Equatable, Sendable {
            case completedWithoutCommit
            case cancelledBeforeCommit
            case failedBeforeCommit
            case commitRisk
        }

        let resolution: Resolution
        let cancellationRequested: Bool
        let commitMayHaveHappened: Bool

        fileprivate init(resolution: Resolution, cancellationRequested: Bool,
                         commitMayHaveHappened: Bool) {
            self.resolution = resolution
            self.cancellationRequested = cancellationRequested
            self.commitMayHaveHappened = commitMayHaveHappened
        }

        var description: String { "ProjectFileWriteOperation.TerminalObservation([redacted])" }
        var debugDescription: String { description }
    }

    /// This value never leaves the operation's private implementation. It makes
    /// terminal cleanup authority lexical and unforgeable to @testable.
    private struct CompletionAuthority {}

    let key: ProjectFileWriteOperationKey
    private let owner: ProjectFileWriteOperationOwner

    fileprivate init(key: ProjectFileWriteOperationKey,
                     owner: ProjectFileWriteOperationOwner) {
        self.key = key
        self.owner = owner
    }

    deinit {
        let decision = owner.requestCancellation(expecting: key)
        if decision.startFinalization {
            Self.startDetachedFinalization(owner: owner, key: key)
        }
    }

    func withPreparedSnapshot(expecting expected: ProjectFileWriteOperationKey,
        _ body: (UnsafeRawBufferPointer, UnsafeRawBufferPointer) throws -> Void) throws {
        try owner.withPreparedSnapshot(expecting: expected, body)
    }

    func withSnapshot(expecting expected: ProjectFileWriteOperationKey,
                      _ body: (UnsafeRawBufferPointer, UnsafeRawBufferPointer) throws -> Void) throws {
        try owner.withSnapshot(expecting: expected, body)
    }

    @discardableResult
    func begin(expecting expected: ProjectFileWriteOperationKey) -> Bool {
        owner.begin(expecting: expected)
    }

    @discardableResult
    func requestCancellation(expecting expected: ProjectFileWriteOperationKey) -> Bool {
        let decision = owner.requestCancellation(expecting: expected)
        if decision.startFinalization {
            Self.startDetachedFinalization(owner: owner, key: key)
        }
        return decision.accepted
    }

    func coordinate(
        expecting expected: ProjectFileWriteOperationKey,
        using coordinator: any ProjectFileWriteCoordinating,
        _ body: @Sendable (ProjectFileWriteCommitGate) throws -> Void
    ) async throws -> TerminalObservation {
        let coordination = try owner.prepareCoordination(expecting: expected)
        var borrow: ProjectFileWriteOperationBorrow?
        var executionFailed = false
        do {
            try await coordination.access.validate()
            let claimedBorrow = try await coordination.access.borrowOnce()
            borrow = claimedBorrow
            try await claimedBorrow.validate()
            try claimedBorrow.coordinate(
                expecting: key.accessKey, using: coordinator) { [owner, key] in
                guard owner.enterAccessor(
                    expecting: key, generation: coordination.accessorGeneration) else {
                    throw ProjectFileWriteOperationError.staleOperation
                }
                defer {
                    owner.leaveAccessor(
                        expecting: key, generation: coordination.accessorGeneration)
                }
                let admission: @Sendable () -> Bool = { [owner, key] in
                    owner.admitCommit(
                        expecting: key,
                        accessorGeneration: coordination.accessorGeneration)
                }
                try claimedBorrow.withExecutionCapability(
                    operationAdmission: admission,
                    admissionRequired: false
                ) { capability in
                    try body(ProjectFileWriteCommitGate(capability: capability))
                }
            }
        } catch {
            executionFailed = true
        }

        if let borrow { await borrow.close() }
        let observation = await Self.finish(
            owner: owner, access: coordination.access, key: key,
            executionFailed: executionFailed, authority: CompletionAuthority())
        if executionFailed { throw ProjectFileWriteOperationError.coordinationFailed }
        return observation
    }

    /// Operation-only execution path. The fixed worker receives one nonescaping
    /// capability and the authoritative S1a byte views only inside the exact
    /// synchronous coordinator accessor on the caller's off-main thread.
    func executeWriter(
        coordinatorFactory: any ProjectFileWriteCoordinatorMaking,
        sourceObserver: any ProjectFileWriteSourceObserving,
        worker: any ProjectFileWriteWorking
    ) async throws -> TerminalObservation {
        let coordination = try owner.prepareCoordination(expecting: key)
        var borrow: ProjectFileWriteOperationBorrow?
        var executionFailed = false
        var postCommitFailure: ProjectFileWritePostCommitFailure?
        var knownSourceConflict = false
        do {
            try await coordination.access.validate()
            let claimedBorrow = try await coordination.access.borrowOnce()
            borrow = claimedBorrow
            try await claimedBorrow.validate()
            let coordinator = coordinatorFactory.makeCoordinator()
            try claimedBorrow.coordinate(
                expecting: key.accessKey, using: coordinator) { [owner, key] in
                guard owner.enterAccessor(
                    expecting: key, generation: coordination.accessorGeneration) else {
                    throw ProjectFileWriteOperationError.staleOperation
                }
                defer {
                    owner.leaveAccessor(
                        expecting: key, generation: coordination.accessorGeneration)
                }
                let admission: @Sendable () -> Bool = { [owner, key] in
                    owner.admitCommit(
                        expecting: key,
                        accessorGeneration: coordination.accessorGeneration)
                }
                try owner.withSnapshot(expecting: key) { baseline, proposed in
                    try claimedBorrow.withExecutionCapability(
                        operationAdmission: admission,
                        admissionRequired: true,
                        sourceObserver: sourceObserver,
                        observationRequired: true,
                        snapshot: (baseline, proposed),
                        verifiedCleanup: { try owner.acceptVerifiedCleanup($0, expecting: key) }
                    ) { capability in
                        let source = try capability.observeSource(matching: baseline)
                        try worker.execute(
                            capability: capability,
                            source: source,
                            baseline: baseline,
                            proposed: proposed)
                    }
                }
            }
        } catch {
            executionFailed = true
            postCommitFailure = error as? ProjectFileWritePostCommitFailure
            knownSourceConflict = error as? ProjectFileWriteObservationError == .sourceChanged ||
                error as? ProjectFileWriteAccessError == .sourceChanged
            if !knownSourceConflict, !(error is CancellationError) {
                ProjectSourceSaveDiagnostics.record(error, stage: "coordinated write")
            }
        }

        if let borrow { await borrow.close() }
        let observation = await Self.finish(
            owner: owner, access: coordination.access, key: key,
            executionFailed: executionFailed, authority: CompletionAuthority())
        if observation.commitMayHaveHappened, let postCommitFailure { throw postCommitFailure }
        if executionFailed, knownSourceConflict, !observation.commitMayHaveHappened {
            throw ProjectFileWriteOperationError.sourceChanged
        }
        if executionFailed { throw ProjectFileWriteOperationError.coordinationFailed }
        return observation
    }

    func takeVerifiedResult(expecting expected: ProjectFileWriteOperationKey) -> ProjectFileWriteVerifiedResult? {
        owner.takeVerifiedResult(expecting: expected)
    }

    func terminalObservation() async -> TerminalObservation {
        await owner.terminalObservation()
    }

    var description: String { "ProjectFileWriteOperation([redacted])" }
    var debugDescription: String { description }

    private static func startDetachedFinalization(
        owner: ProjectFileWriteOperationOwner,
        key: ProjectFileWriteOperationKey
    ) {
        Task {
            // Cancellation has already moved the state beyond coordination.
            // Claim the sealed access only through the cancellation path.
            guard let access = owner.accessForCancelledFinalization(expecting: key) else { return }
            _ = await finish(owner: owner, access: access, key: key,
                             executionFailed: false, authority: CompletionAuthority())
        }
    }

    private static func finish(
        owner: ProjectFileWriteOperationOwner,
        access: ProjectFileWriteTransferredAccess,
        key: ProjectFileWriteOperationKey,
        executionFailed: Bool,
        authority: CompletionAuthority
    ) async -> TerminalObservation {
        _ = authority
        // 1-2: any controlled borrow has already closed; now join local scope,
        // descriptor and child cleanup while service retention stays installed.
        guard await access.closeAfterDrain() else {
            return await owner.terminalObservation()
        }
        guard await owner.closeSnapshotAdmissionAndWait(expecting: key) else {
            return await owner.terminalObservation()
        }
        // 3: capture the fixed observation while the S1a owner is still live.
        guard let observation = owner.captureTerminal(
            expecting: key, executionFailed: executionFailed) else {
            return await owner.terminalObservation()
        }
        guard await owner.runTerminalCapturedCheckpoint(expecting: key) else {
            return await owner.terminalObservation()
        }
        // 4: release the S1a attempt/snapshot and reservation.
        guard owner.releaseSubmission(expecting: key) else {
            return await owner.terminalObservation()
        }
        // 5: only after S1a release may the retained service entry disappear.
        guard await access.releaseServiceRetention() else {
            return await owner.terminalObservation()
        }
        // 6: publication is last.
        owner.publish(observation, expecting: key)
        return observation
    }
}

private extension ProjectFileWriteOperationOwner {
    func accessForCancelledFinalization(
        expecting expected: ProjectFileWriteOperationKey
    ) -> ProjectFileWriteTransferredAccess? {
        lock.lock(); defer { lock.unlock() }
        guard operationKey == expected, state == .cancelledBeforeCommit,
              !executorActive, let transferredAccess else { return nil }
        executorActive = true
        return transferredAccess
    }
}
