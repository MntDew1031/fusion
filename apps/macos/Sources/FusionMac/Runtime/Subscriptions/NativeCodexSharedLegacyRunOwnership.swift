import Foundation

/// Shared legacy streams use this closed-enrollment owner instead of the old
/// installRoot/finish API. The original operation must record either its actual
/// account run or no-native-work before returning. Missing disposition is pending.
final class NativeCodexSharedLegacyRunOwnership: @unchecked Sendable {
    let requestID: String
    private let registryIdentity: NativeCodexPreparedRunRegistry.Identity
    let nativeAdmission = NativeCodexPreparedNativeAdmission()
    private enum NativeDisposition { case unresolved, absent, run(NativeCodexPreparedAccountRun) }
    private let fence: NativeWorkspacePublicationFence?
    private let lock = NSLock()
    private var started = false, cancelled = false, cancellationApplying = false, acknowledged = false
    private var native: NativeDisposition = .unresolved
    private var nativeEnrollmentClosed = false
    private var operationJoined = false
    private var root: Task<Void, Never>?
    private var attempt: UUID?
    private var observation: NativeRuntimeCleanupState = .pending
    private var retained: NativeCodexSharedLegacyRunOwnership?

    init(requestID: String, fence: NativeWorkspacePublicationFence?, registryIdentity: NativeCodexPreparedRunRegistry.Identity) {
        self.requestID = requestID; self.fence = fence; self.registryIdentity = registryIdentity
    }
    var isCancelled: Bool { lock.withLock { cancelled } }
    var isAcknowledged: Bool { lock.withLock { acknowledged } }
    var state: NativeRuntimeCleanupState { lock.withLock { observation } }
    var hasJoinedOperation: Bool { lock.withLock { operationJoined } }
    func belongs(to identity: NativeCodexPreparedRunRegistry.Identity) -> Bool { registryIdentity === identity }

    /// Claims and enrolls the original task before exposing startup. Cancellation
    /// and a second start cannot create an unregistered replacement root.
    @discardableResult func start(operationDidReturnBody: @escaping @Sendable () async -> Void = {},
        operation: @escaping @Sendable (NativeCodexSharedLegacyRunOwnership) async -> Void) -> Bool {
        let accepted = lock.withLock {
            guard !started, !cancelled, !acknowledged else { return false }
            started = true; retained = self
            root = Task { [self] in
                await operation(self)
                // Close enrollment in the original task, before it can return.
                // The outside observer proves its return; it cannot close it late.
                lock.withLock { nativeEnrollmentClosed = true }
                await operationDidReturnBody()
            }
            return true
        }
        if accepted { observeSettlement() }
        return accepted
    }
    /// Called from the original operation before it returns, never by a successor.
    func installNative(_ run: NativeCodexPreparedAccountRun) throws {
        try lock.withLock {
            guard started, !acknowledged, !nativeEnrollmentClosed, case .unresolved = native else { throw NativeRuntimeError.busy }
            native = .run(run)
        }
    }
    func finishedWithoutNativeWork() throws {
        try lock.withLock {
            guard started, !acknowledged, !nativeEnrollmentClosed, case .unresolved = native else { throw NativeRuntimeError.busy }
            native = .absent
        }
    }
    func cancel() {
        let captured = lock.withLock { () -> (Bool, Task<Void, Never>?) in
            guard !cancelled, !acknowledged else { return (false, nil) }
            cancelled = true; cancellationApplying = true
            if !started { observation = .settled }
            return (true, root)
        }
        guard captured.0 else { return }
        fence?.revoke(); nativeAdmission.cancel(); captured.1?.cancel()
        lock.withLock { cancellationApplying = false }
        observeSettlement()
    }
    /// The outside observer publishes state only after the original join task
    /// returns. Pending results can retry this same native owner; unknown is sticky.
    func observeSettlement() {
        lock.withLock {
            guard observation == .pending, attempt == nil, let root else { return }
            let id = UUID(); attempt = id
            let join = Task { [self, root] in
                await root.value
                let disposition = lock.withLock {
                    operationJoined = true
                    return native
                }
                switch disposition {
                case .unresolved: return NativeRuntimeCleanupState.pending
                case .absent: return .settled
                case .run(let run): return await run.waitForSettlement()
                }
            }
            Task.detached { [self, join] in
                let result = await join.value
                lock.withLock {
                    guard attempt == id else { return }
                    observation = result
                    if result == .pending { attempt = nil }
                    if result == .settled {
                        nativeAdmission.finish(); self.root = nil; native = .absent; retained = nil
                    }
                }
            }
        }
    }
    func acknowledge(registry identity: NativeCodexPreparedRunRegistry.Identity) -> Bool {
        lock.withLock {
            guard registryIdentity === identity else { return false }
            guard observation == .settled, !cancellationApplying else { return false }
            acknowledged = true; return true
        }
    }
}
