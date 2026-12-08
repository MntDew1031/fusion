import Foundation

/// The concrete account binds this observation to its original operation before
/// returning a stream. Only an outside retained observer may await this join.
struct NativeCodexPreparedAccountRun: Sendable {
    let events: AsyncThrowingStream<NativeCodexTextEvent, Error>
    let waitForSettlement: @Sendable () async -> NativeRuntimeCleanupState
}

/// Bridges cancellation across the store-to-account actor hop. Each receiving
/// owner installs its original cancellation target before scheduling native work.
final class NativeCodexPreparedNativeAdmission: @unchecked Sendable {
    enum Role: Hashable { case activation, operation }
    let input: NativeSubscriptionAttachmentAdmission.CodexInput?

    init(input: NativeSubscriptionAttachmentAdmission.CodexInput? = nil) {
        self.input = input
    }
    private let lock = NSLock()
    private var cancelled = false
    private var finished = false
    private var actions: [Role: @Sendable () -> Void] = [:]
    var isCancelled: Bool { lock.withLock { cancelled } }
    func check() throws {
        try lock.withLock {
            guard !cancelled, !finished else { throw NativeRuntimeError.cancelled }
        }
    }
    func install(_ role: Role, action: @escaping @Sendable () -> Void) {
        let stop = lock.withLock {
            guard !finished, actions[role] == nil else { return true }
            actions[role] = action
            return cancelled
        }
        if stop { action() }
    }
    func cancel() {
        let targets = lock.withLock {
            cancelled = true
            return Array(actions.values)
        }
        for action in targets { action() }
    }
    func finish() { lock.withLock { finished = true; actions.removeAll() } }
}
