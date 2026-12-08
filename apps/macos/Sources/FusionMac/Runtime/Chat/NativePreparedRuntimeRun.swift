import Foundation

/// An adapter-owned reservation, captured before scheduling a provider producer.
/// Its closures must target the original native ownership, never current selection.
/// Runtime adapters remain responsible for sealing any queued native activation.
final class NativePreparedRuntimeRun: @unchecked Sendable {
    let requestID: String
    private let lock = NSLock()
    private var started = false
    private var closed = false
    private var observed: NativeRuntimeCleanupState = .pending
    private var acknowledged = false
    private var acknowledgementInFlight = false
    private let start: @Sendable () -> AsyncThrowingStream<NativeRuntimeEvent, Error>
    private let cancel: @Sendable () -> Void
    private let observe: @Sendable (NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState
    private let acknowledge: @Sendable () -> Bool
    private let readContextAccounting: @Sendable () -> NativeRuntimeContextAccountingSnapshot?

    init(requestID: String,
         start: @escaping @Sendable () -> AsyncThrowingStream<NativeRuntimeEvent, Error>,
         cancel: @escaping @Sendable () -> Void,
         cleanup: @escaping @Sendable (NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState,
         acknowledge: @escaping @Sendable () -> Bool,
         contextAccounting: @escaping @Sendable () -> NativeRuntimeContextAccountingSnapshot? = { nil }) {
        self.requestID = requestID; self.start = start; self.cancel = cancel
        observe = cleanup; self.acknowledge = acknowledge
        readContextAccounting = contextAccounting
    }

    /// Reads the exact reservation's authenticated accounting, independently of
    /// whether the event consumer survived. This does not grant publication.
    func contextAccountingSnapshot() -> NativeRuntimeContextAccountingSnapshot? {
        let snapshot = readContextAccounting()
        return snapshot?.requestID == requestID ? snapshot : nil
    }

    func events() -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        let admitted = lock.withLock {
            guard !closed, !started else { return false }
            started = true
            return true
        }
        guard admitted else { return AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.cancelled) } }
        // Never call an adapter while holding our lock. Its exact reservation
        // seals activation if cancellation wins between admission and start.
        return start()
    }

    /// Synchronously seals this reservation and the adapter's native admission.
    func requestCancellation() {
        let apply = lock.withLock { () -> Bool in
            guard !closed else { return false }
            closed = true; return true
        }
        if apply { cancel() }
    }

    /// Adapters observe independently retained cleanup; they must not join a
    /// producer from this call. Scheduling is not a wall-clock deadline guarantee.
    func cleanup(_ mode: NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState {
        // A producer can return before entering events (e.g. persistence failure).
        // Dispose that unused reservation rather than leave it forever pending.
        let mustCancel = lock.withLock { !started || closed || mode == .cancel }
        if mustCancel { requestCancellation() }
        let value = await observe(mustCancel ? .cancel : mode)
        return lock.withLock {
            if observed == .ownershipUnknown || observed == .settled { return observed }
            observed = value
            return value
        }
    }

    /// The library calls this only after the exact producer has joined.
    func acknowledgeCleanup() -> Bool {
        let invoke = lock.withLock {
            guard !acknowledged, observed == .settled, !acknowledgementInFlight else { return false }
            acknowledgementInFlight = true
            return true
        }
        guard invoke else { return lock.withLock { acknowledged } }
        let accepted = acknowledge()
        return lock.withLock {
            acknowledgementInFlight = false
            if accepted { acknowledged = true; closed = true }
            return acknowledged
        }
    }
}
