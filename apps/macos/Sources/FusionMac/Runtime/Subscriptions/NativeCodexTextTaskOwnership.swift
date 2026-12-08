import Foundation

/// Finite roles for one text operation; the AppServer actor owns registration.
enum NativeCodexTextRPCStage: Hashable, Sendable {
    case threadStart, turnStart, unsubscribe
}
enum NativeCodexTextTaskRole: Hashable, Sendable {
    case start, turnDeadline, unsubscribe, controller
    case writer(NativeCodexTextRPCStage), rpcDeadline(NativeCodexTextRPCStage)
}

/// Synchronous admission shared with stream termination and detached writers.
/// This is not a provider cleanup receipt: connection/pipe ownership is separate.
final class NativeCodexTextTaskOwnership: @unchecked Sendable {
    let id = UUID()
    let cancellations: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private let lock = NSLock()
    private let accountAdmission: NativeCodexAccountTextAdmission?
    private var joined = false
    private enum Phase { case active, cancelled, successCandidate, published, failed }
    private var phase: Phase = .active
    private var writeID: Int?
    private var writeClaimed = false

    init(accountAdmission: NativeCodexAccountTextAdmission? = nil) {
        self.accountAdmission = accountAdmission
        let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
        cancellations = pair.stream; continuation = pair.continuation
    }
    var isOpen: Bool { withAccountAdmission { lock.withLock { phase == .active } } }
    var rootsReturned: Bool { lock.withLock { joined } }
    func markRootsReturned() { lock.withLock { joined = true } }
    private func withAccountAdmission(_ claim: () -> Bool) -> Bool {
        if let accountAdmission { return accountAdmission.withWorkAdmission(for: self, claim) }
        return claim()
    }
    func installWrite(id: Int) -> Bool {
        withAccountAdmission { lock.withLock {
            guard phase == .active, writeID == nil else { return false }
            writeID = id; writeClaimed = false; return true
        } }
    }
    /// Linearization point immediately before captured-child I/O. An already
    /// claimed write remains owned and joined if cancellation wins afterward.
    func claimWrite(id: Int) -> Bool {
        withAccountAdmission { lock.withLock {
            guard phase == .active, writeID == id, !writeClaimed else { return false }
            writeClaimed = true; return true
        } }
    }
    func closeWrite(id: Int) {
        lock.withLock { if writeID == id { writeID = nil } }
    }
    func requestCancellation() {
        if let accountAdmission { accountAdmission.cancel() }
        else { cancelLocally() }
    }
    func cancelLocally() {
        let signal = lock.withLock {
            guard phase == .active || phase == .successCandidate else { return false }
            phase = .cancelled; writeID = nil; return true
        }
        // Invoke callbacks outside the lock. No new cancellation Task is spawned.
        if signal { continuation.yield(()); continuation.finish() }
    }
    func sealSuccess() -> Bool {
        let success = lock.withLock {
            guard phase == .active, writeID == nil else { return false }
            phase = .successCandidate; return true
        }
        return success
    }
    func finishController() { continuation.finish() }
    /// Cancellation remains authoritative until the externally joined observer
    /// commits terminal publication, even if its controller has just returned.
    func claimPublication() -> Bool {
        lock.withLock {
            guard phase == .successCandidate else { return false }
            phase = .published; return true
        }
    }
    func sealFailure(_ error: NativeCodexTransportError = .cancelled) {
        accountAdmission?.fail(error)
        lock.withLock { phase = .failed; writeID = nil }
        continuation.finish()
    }
}
