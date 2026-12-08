import Foundation

/// Owns one prepared runtime reservation when a chat pane has no durable
/// library. Presentation may move or close while this object continues to own
/// the exact producer and physical-cleanup acknowledgement.
@MainActor
final class NativeStandaloneRuntimeRun {
    enum ProducerState: Equatable {
        case reserved
        case attached
        case joined
        case sealed
    }

    let requestID: String
    let selectionGeneration: UInt64
    let threadID: UUID?
    let prepared: NativePreparedRuntimeRun

    private(set) var producerState: ProducerState = .reserved
    private(set) var cleanupState: NativeRuntimeCleanupState = .pending
    private(set) var cancellationRequested = false
    private(set) var acknowledgmentPending = false
    private(set) var isReleased = false

    private var producer: Task<Void, Never>?
    private var joiner: Task<Void, Never>?
    private var cleanupWatcher: Task<Void, Never>?
    private var releaseWaiters: [CheckedContinuation<Bool, Never>] = []
    // If the pane/window disappears while ownership is pending or unknown, the
    // owner must remain alive. A settled acknowledged run breaks this cycle.
    private var retainedOwner: NativeStandaloneRuntimeRun?
    private let didChange: @MainActor @Sendable (NativeStandaloneRuntimeRun) -> Void

    init(
        requestID: String,
        selectionGeneration: UInt64,
        threadID: UUID?,
        prepared: NativePreparedRuntimeRun,
        didChange: @escaping @MainActor @Sendable (NativeStandaloneRuntimeRun) -> Void
    ) throws {
        guard prepared.requestID == requestID else {
            throw NativeRuntimeError.invalidRequest("Prepared runtime ownership did not match the request.")
        }
        self.requestID = requestID
        self.selectionGeneration = selectionGeneration
        self.threadID = threadID
        self.prepared = prepared
        self.didChange = didChange
        retainedOwner = self
    }

    /// Starts the exact producer once. The independent joiner remains alive
    /// after pane cancellation and is the only evidence that it returned.
    func start(
        _ operation: @escaping @MainActor @Sendable () async -> Void
    ) throws -> Task<Void, Never> {
        guard producerState == .reserved, !cancellationRequested, !isReleased else {
            throw NativeRuntimeError.cancelled
        }
        producerState = .attached
        let task = Task { await operation() }
        producer = task
        joiner = Task { [self, task] in
            await task.value
            producerDidReturn()
        }
        didChange(self)
        return task
    }

    /// Seals the adapter synchronously, then observes cancellation cleanup
    /// independently of the producer join. This is safe before `events()` starts.
    func requestCancellation() {
        guard !isReleased else { return }
        if !cancellationRequested {
            cancellationRequested = true
            prepared.requestCancellation()
            if producerState == .reserved { producerState = .sealed }
            producer?.cancel()
            didChange(self)
        }
        beginCleanupObservation()
        releaseIfProven()
    }

    /// The pane may read already-authenticated usage after Stop or failure. This
    /// is observation only and never grants publication or cleanup authority.
    func contextAccountingSnapshot() -> NativeRuntimeContextAccountingSnapshot? {
        prepared.contextAccountingSnapshot()
    }

    /// Nil means this owner was acknowledged and released. A settled adapter is
    /// still pending until the exact producer joined/sealed and acknowledgement
    /// succeeded.
    var blockingCleanupState: NativeRuntimeCleanupState? {
        guard !isReleased else { return nil }
        return cleanupState == .ownershipUnknown ? .ownershipUnknown : .pending
    }

    /// Native Quit takes a bounded snapshot. Background observation continues
    /// to own a pending reservation without freezing the Quit coordinator.
    func drainForShutdown() -> Bool { isReleased }

    /// A lifecycle owner uses this separate waiter to remove a released run
    /// after its pane disappears. Unknown ownership is sticky and fails closed.
    func waitForRelease() async -> Bool {
        if isReleased { return true }
        if cleanupState == .ownershipUnknown { return false }
        return await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    func waitForRelease(upTo timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !isReleased, cleanupState != .ownershipUnknown, ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(25)) }
            catch { return false }
        }
        return isReleased
    }

    private func producerDidReturn() {
        guard !isReleased else { return }
        if producerState != .sealed { producerState = .joined }
        producer = nil
        didChange(self)
        beginCleanupObservation()
        releaseIfProven()
    }

    private func beginCleanupObservation() {
        guard cleanupWatcher == nil, !isReleased, cleanupState != .ownershipUnknown else { return }
        cleanupWatcher = Task { [self] in
            while !Task.isCancelled, !isReleased {
                let observed = await prepared.cleanup(cancellationRequested ? .cancel : .finish)
                observeCleanup(observed)
                guard !isReleased, cleanupState != .ownershipUnknown else { break }
                do { try await Task.sleep(for: .milliseconds(50)) }
                catch { break }
            }
            cleanupWatcher = nil
        }
    }

    private func observeCleanup(_ observed: NativeRuntimeCleanupState) {
        guard !isReleased else { return }
        if cleanupState != .ownershipUnknown, cleanupState != .settled,
           cleanupState != observed {
            cleanupState = observed
            didChange(self)
        }
        if cleanupState == .ownershipUnknown {
            resumeReleaseWaiters(with: false)
        }
        releaseIfProven()
    }

    private func releaseIfProven() {
        guard !isReleased,
              producerState == .joined || producerState == .sealed,
              cleanupState == .settled else { return }
        guard prepared.acknowledgeCleanup() else {
            if !acknowledgmentPending {
                acknowledgmentPending = true
                didChange(self)
            }
            beginCleanupObservation()
            return
        }
        acknowledgmentPending = false
        isReleased = true
        producer = nil
        joiner?.cancel()
        joiner = nil
        cleanupWatcher?.cancel()
        cleanupWatcher = nil
        didChange(self)
        resumeReleaseWaiters(with: true)
        retainedOwner = nil
    }

    private func resumeReleaseWaiters(with result: Bool) {
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume(returning: result) }
    }
}
