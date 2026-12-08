import Foundation

enum NativeClaudePreparedTaskRole: Sendable { case producer }
enum NativeClaudePreparedPublicationRole: Sendable { case event, terminal }

/// Synchronous admission and independently retained exact cleanup. Public
/// observation only starts/coalesces an attempt; it never awaits original work.
final class NativeClaudePreparedRunOwner: @unchecked Sendable {
    private let lock = NSLock()
    private var started = false
    private var cancelled = false
    private var acknowledged = false
    private var cancellationApplying = false
    private var abandoned = false
    private var cancellationSealed = false
    private var producer: Task<Void, Never>?
    private var cancellationTask: Task<Void, Never>?
    private var attempt: (id: UUID, task: Task<NativeRuntimeCleanupState, Never>)?
    private var observer: Task<Void, Never>?
    private var observed: NativeRuntimeCleanupState = .pending
    private var retained: NativeClaudePreparedRunOwner?
    private var runBody: (@Sendable (AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) async -> Void)?
    private var cleanupBody: (@Sendable (NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState)?
    private var beginCancellation: (@Sendable () async -> Void)?
    private var cancelAdmission: (@Sendable () -> Void)?
    private var finishCancellation: (@Sendable () -> Void)?
    private var release: (@Sendable () -> Bool)?

    init(run: @escaping @Sendable (AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) async -> Void,
         cleanup: @escaping @Sendable (NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState,
         beginCancellation: @escaping @Sendable () async -> Void,
         cancelAdmission: @escaping @Sendable () -> Void,
         finishCancellation: @escaping @Sendable () -> Void,
         release: @escaping @Sendable () -> Bool) {
        runBody = run; cleanupBody = cleanup; self.beginCancellation = beginCancellation
        self.cancelAdmission = cancelAdmission; self.finishCancellation = finishCancellation; self.release = release
        retained = self
    }
    var state: NativeRuntimeCleanupState { lock.withLock { observed } }
    func events() -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingOldest(128)) { continuation in
            let admitted = lock.withLock {
                guard !started, !cancelled, !acknowledged, let runBody else { return false }
                started = true
                producer = Task { await runBody(continuation) }
                return true
            }
            guard admitted else { continuation.finish(throwing: NativeRuntimeError.cancelled); return }
            continuation.onTermination = { [self] reason in
                if case .cancelled = reason { requestCancellation() }
            }
            _ = observe(.finish)
        }
    }
    func requestCancellation() {
        let actions = lock.withLock { () -> ((@Sendable () -> Void)?, (@Sendable () -> Void)?, Bool) in
            guard !acknowledged, !cancelled else { return (nil, nil, false) }
            cancelled = true
            cancellationApplying = true
            if !started {
                observed = .settled
                return (cancelAdmission, finishCancellation, true)
            }
            if !cancellationSealed, cancellationTask == nil, let beginCancellation {
                cancellationTask = Task { await beginCancellation() }
            }
            // Lower initiation has an owned handle before upstream cancellation.
            producer?.cancel()
            return (cancelAdmission, nil, true)
        }
        actions.0?(); actions.1?()
        if actions.2 { lock.withLock { cancellationApplying = false } }
        _ = observe(.finish)
        if lock.withLock({ abandoned && observed == .settled && !cancellationApplying }) { _ = acknowledge() }
    }
    func observe(_ mode: NativeRuntimeCleanupMode) -> NativeRuntimeCleanupState {
        if mode == .cancel { requestCancellation() }
        return lock.withLock {
            guard observed == .pending, attempt == nil, started, let cleanupBody else { return observed }
            let producer = producer, id = UUID()
            let task = Task { [self] in
                await producer?.value
                let cancellation = lock.withLock { cancellationSealed = true; return cancellationTask }
                await cancellation?.value
                let mode: NativeRuntimeCleanupMode = lock.withLock { cancelled ? .cancel : .finish }
                return await cleanupBody(mode)
            }
            attempt = (id, task)
            observer = Task { [self] in
                let state = await task.value
                apply(state, attemptID: id)
            }
            return observed
        }
    }
    private func apply(_ state: NativeRuntimeCleanupState, attemptID: UUID) {
        let actions = lock.withLock { () -> ((@Sendable () -> Void)?, Bool) in
            guard attempt?.id == attemptID else { return (nil, false) }
            if observed != .ownershipUnknown && observed != .settled { observed = state }
            if observed == .pending { attempt = nil }
            return (finishCancellation, abandoned && observed == .settled)
        }
        actions.0?()
        if actions.1 { _ = acknowledge() }
    }
    func acknowledge() -> Bool {
        lock.withLock {
            if acknowledged { return true }
            guard observed == .settled, !cancellationApplying, let release else { return false }
            // Registry cancel snapshots its entry and drops its lock before
            // calling this owner. Exact release and ack therefore commit as one
            // owner claim, without a registry-to-owner lock inversion.
            guard release() else { return false }
            acknowledged = true
            producer = nil; cancellationTask = nil; attempt = nil; observer = nil
            runBody = nil; cleanupBody = nil; beginCancellation = nil
            cancelAdmission = nil; finishCancellation = nil; self.release = nil; retained = nil
            return true
        }
    }
    func abandon() {
        lock.withLock { abandoned = true }
        requestCancellation()
        if state == .settled { _ = acknowledge() }
    }
}

/// This sentinel belongs only to the public ticket's closures. Dropping a ticket
/// cannot orphan its unused admission or its independently retained cleanup.
final class NativeClaudePreparedHandleLifetime: @unchecked Sendable {
    private let owner: NativeClaudePreparedRunOwner
    init(_ owner: NativeClaudePreparedRunOwner) { self.owner = owner }
    deinit { owner.abandon() }
}
