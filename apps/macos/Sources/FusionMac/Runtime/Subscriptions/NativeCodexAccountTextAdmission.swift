import Foundation

enum NativeCodexAccountTextTaskRole: Sendable { case activation, forwarder, controller }

/// Shared, one-use handoff. The actual receiving transport must attach an inert
/// native owner before scheduling text work. Attachment is not a lasting permit:
/// every native write claim also takes this gate. Lock order is admission -> run.
final class NativeCodexAccountTextAdmission: @unchecked Sendable {
    enum Signal: Sendable { case cancelled, failed(NativeCodexTransportError) }
    private enum State { case open, cancelled, failed(NativeCodexTransportError), published }
    let id = UUID()
    let slotID: UUID
    let input: NativeSubscriptionAttachmentAdmission.CodexInput?
    private let transportIdentity: ObjectIdentifier
    let signals: AsyncStream<Signal>
    private let continuation: AsyncStream<Signal>.Continuation
    private let lock = NSLock()
    private var state: State = .open
    private var native: NativeCodexTextTaskOwnership?
    private var attached = false
    private var released = false

    init(slotID: UUID, transportIdentity: ObjectIdentifier,
         input: NativeSubscriptionAttachmentAdmission.CodexInput? = nil) {
        self.slotID = slotID; self.transportIdentity = transportIdentity; self.input = input
        let pair = AsyncStream<Signal>.makeStream(bufferingPolicy: .bufferingOldest(1))
        signals = pair.stream; continuation = pair.continuation
    }
    var isOpen: Bool { lock.withLock { if case .open = state { return true }; return false } }
    var isPublished: Bool { lock.withLock { if case .published = state { return true }; return false } }
    var isCancelled: Bool { lock.withLock { if case .cancelled = state { return true }; return false } }
    var failure: NativeCodexTransportError? {
        lock.withLock {
            switch state { case .cancelled: .cancelled; case .failed(let error): error; default: nil }
        }
    }
    var hasNativeAttachment: Bool { lock.withLock { attached } }
    func attach(_ run: NativeCodexTextTaskOwnership, from receiver: ObjectIdentifier) -> Bool {
        lock.withLock {
            guard case .open = state, !attached, receiver == transportIdentity else { return false }
            attached = true; native = run; return true
        }
    }
    func withWorkAdmission(for run: NativeCodexTextTaskOwnership, _ claim: () -> Bool) -> Bool {
        lock.withLock {
            guard case .open = state, native === run else { return false }
            return claim()
        }
    }
    func cancel() { close(.cancelled) }
    func fail(_ error: NativeCodexTransportError) { close(.failed(error)) }
    private func close(_ signal: Signal) {
        let captured = lock.withLock { () -> (Bool, NativeCodexTextTaskOwnership?) in
            guard case .open = state else { return (false, nil) }
            switch signal { case .cancelled: state = .cancelled; case .failed(let error): state = .failed(error) }
            return (true, native)
        }
        guard captured.0 else { return }
        // No callback runs under the admission lock. Preserve the first cause.
        captured.1?.cancelLocally()
        continuation.yield(signal); continuation.finish()
    }
    func finishController() { continuation.finish() }
    /// Only meaningful after the activation root has externally returned. A
    /// rejected/failed pre-attachment activation cannot have installed native work.
    var nativeRootsReturnedAfterActivation: Bool {
        lock.withLock { released || (native?.rootsReturned ?? !attached) }
    }
    func claimPublication() -> Bool {
        lock.withLock {
            guard case .open = state, attached, native?.rootsReturned == true else { return false }
            state = .published; return true
        }
    }
    /// Break admission -> run -> admission only after wrapper joins and native
    /// task return evidence. This is not a claim about physical pipe cleanup.
    func releaseNativeAfterJoins() -> Bool {
        let result = lock.withLock { () -> (Bool, NativeCodexTextTaskOwnership?) in
            if released { return (true, nil) }
            guard native?.rootsReturned ?? !attached else { return (false, nil) }
            guard !isOpenLocked else { return (false, nil) }
            released = true
            let old = native; native = nil; return (true, old)
        }
        withExtendedLifetime(result.1) {}
        return result.0
    }
    private var isOpenLocked: Bool { if case .open = state { return true }; return false }
}
