import Foundation

/// One original provider run, reserved before the MainActor can admit a chat.
/// Public cleanup samples receipts; independently retained tasks perform joins.
final class NativeCodexPreparedRunOwnership: @unchecked Sendable {
    let requestID: String
    fileprivate var registryIdentity: NativeCodexPreparedRunRegistry.Identity?
    let nativeAdmission: NativeCodexPreparedNativeAdmission
    private let fence: NativeWorkspacePublicationFence?
    private let lock = NSLock()
    private var activated = false
    private var cancelled = false
    private var acknowledged = false
    private var cancellationApplying = false
    private let cancellationWillApply: @Sendable () -> Void
    private var startup: Task<Void, Never>?
    private var startupJoined = false
    private var attached = false
    private var storeJoined = false
    private var noNativeWork = false
    private var native: NativeCodexPreparedAccountRun?
    private var nativeState: NativeRuntimeCleanupState = .pending
    private var cancelAction: (@Sendable () async -> NativeRuntimeCleanupState)?
    private var cancellationAttempt: UUID?
    private var cancellationState: NativeRuntimeCleanupState = .pending
    private var observation: NativeRuntimeCleanupState = .pending
    private var settlementWaiters: [CheckedContinuation<NativeRuntimeCleanupState, Never>] = []
    private var retained: NativeCodexPreparedRunOwnership?
    private var abandonedAcknowledgment: (@Sendable () -> Void)?

    init(requestID: String, fence: NativeWorkspacePublicationFence?,
         input: NativeSubscriptionAttachmentAdmission.CodexInput? = nil,
         cancellationWillApply: @escaping @Sendable () -> Void = {}) {
        self.requestID = requestID; self.fence = fence; self.cancellationWillApply = cancellationWillApply
        nativeAdmission = NativeCodexPreparedNativeAdmission(input: input)
    }
    var isCancelled: Bool { lock.withLock { cancelled } }
    var isAcknowledged: Bool { lock.withLock { acknowledged } }
    var state: NativeRuntimeCleanupState { lock.withLock { observation } }
    /// Outside FIFO observer joins the original receipt, independently of UI acknowledgment.
    func waitForSettlement() async -> NativeRuntimeCleanupState {
        await withCheckedContinuation { continuation in
            lock.withLock {
                if observation != .pending { continuation.resume(returning: observation) }
                else { settlementWaiters.append(continuation) }
            }
        }
    }
    private func resumeSettlementWaitersLocked() {
        let waiters = settlementWaiters; settlementWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: observation) }
    }
    func activate() -> Bool {
        lock.withLock {
            guard !activated, !cancelled, !acknowledged else { return false }
            activated = true; retained = self; return true
        }
    }
    func installStartup(_ task: Task<Void, Never>) {
        let cancel = lock.withLock { startup = task; return cancelled }
        if cancel { task.cancel() }
        Task.detached { [self, task] in
            await task.value
            lock.withLock { startupJoined = true; updateLocked() }
        }
    }
    func attach(cancel: @escaping @Sendable () async -> NativeRuntimeCleanupState) {
        let begin = lock.withLock {
            attached = true; cancelAction = cancel; return cancelled
        }
        if begin { startCancellationAttempt() }
    }
    func check() throws {
        try lock.withLock {
            guard !cancelled, !acknowledged else { throw NativeRuntimeError.cancelled }
        }
    }
    func publish(_ event: NativeRuntimeEvent, to continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) throws {
        try lock.withLock {
            guard !cancelled, !acknowledged, observation != .ownershipUnknown else { throw NativeRuntimeError.cancelled }
            switch continuation.yield(event) {
            case .enqueued: break
            case .dropped: throw NativeRuntimeError.outputTooLarge
            case .terminated: throw NativeRuntimeError.cancelled
            @unknown default: throw NativeRuntimeError.cancelled
            }
        }
    }
    func installNative(_ run: NativeCodexPreparedAccountRun) { lock.withLock { native = run } }
    /// The ChatGPT adapter owns a fresh child per run and returns its original join receipt.
    func settleFailedChatGPTRequest() async -> Bool {
        nativeAdmission.cancel()
        let run = lock.withLock { native }
        if let run, await run.waitForSettlement() != .settled { return false }
        lock.withLock {
            noNativeWork = run == nil
            // The pane may still request cleanup after consuming the terminal error.
            cancelAction = { .settled }
        }
        return true
    }
    func finishedWithoutNativeWork() { lock.withLock { noNativeWork = true } }

    func installStoreObserver(_ observer: Task<Void, Never>) {
        let join = Task { [self, observer] in
            await observer.value
            let captured = lock.withLock { (native, noNativeWork) }
            if let native = captured.0 { return await native.waitForSettlement() }
            return captured.1 ? NativeRuntimeCleanupState.settled : .pending
        }
        Task.detached { [self, join] in
            let result = await join.value
            lock.withLock {
                nativeState = result; storeJoined = true; updateLocked()
            }
        }
    }
    func requestCancellation() {
        let action = lock.withLock { () -> (Bool, Task<Void, Never>?) in
            guard !acknowledged, !cancelled else { return (false, nil) }
            cancelled = true; cancellationApplying = true
            updateLocked()
            return (true, startup)
        }
        guard action.0 else { return }
        cancellationWillApply()
        fence?.revoke(); nativeAdmission.cancel(); action.1?.cancel()
        lock.withLock { cancellationApplying = false; scheduleAbandonedAcknowledgmentLocked() }
        startCancellationAttempt()
    }
    func cleanup(_ mode: NativeRuntimeCleanupMode) -> NativeRuntimeCleanupState {
        if mode == .cancel { requestCancellation() }
        else if lock.withLock({ !activated }) { requestCancellation() }
        if isCancelled { startCancellationAttempt() }
        return state
    }
    private func startCancellationAttempt() {
        let pending = lock.withLock { () -> (UUID, @Sendable () async -> NativeRuntimeCleanupState)? in
            guard cancelled, observation != .settled, cancellationAttempt == nil,
                  cancellationState == .pending, let cancelAction else { return nil }
            let id = UUID(); cancellationAttempt = id
            return (id, cancelAction)
        }
        guard let (id, action) = pending else { return }
        let task = Task { await action() }
        Task.detached { [self, task] in
            let result = await task.value
            lock.withLock {
                guard cancellationAttempt == id else { return }
                cancellationState = result
                // Only this outside observer clears a returned pending attempt.
                if result == .pending { cancellationAttempt = nil }
                updateLocked()
            }
        }
    }
    private func updateLocked() {
        guard observation == .pending else { return }
        if cancellationState == .ownershipUnknown || (storeJoined && nativeState == .ownershipUnknown) {
            observation = .ownershipUnknown; retained = self; resumeSettlementWaitersLocked(); return
        }
        if !activated && cancelled { observation = .settled }
        else if startupJoined {
            if !attached { observation = .settled }
            else if storeJoined {
                if cancelled && cancellationState == .settled { observation = .settled }
                else if !cancelled && nativeState == .settled { observation = .settled }
            }
        }
        if observation == .settled {
            // Native owners have returned. An old ticket can only revoke its
            // own fence now, never disconnect a successor on this account.
            resumeSettlementWaitersLocked()
            nativeAdmission.finish()
            cancelAction = nil; native = nil; startup = nil; retained = nil
            scheduleAbandonedAcknowledgmentLocked()
        }
    }
    private func scheduleAbandonedAcknowledgmentLocked() {
        guard observation == .settled, !cancellationApplying, let acknowledge = abandonedAcknowledgment else { return }
        abandonedAcknowledgment = nil
        // Never enter the registry while the owner lock is held.
        Task.detached { acknowledge() }
    }
    func abandon(acknowledge: @escaping @Sendable () -> Void) {
        lock.withLock {
            guard !acknowledged else { return }
            abandonedAcknowledgment = acknowledge
        }
        requestCancellation()
        lock.withLock { scheduleAbandonedAcknowledgmentLocked() }
    }
    func acknowledge() -> Bool {
        lock.withLock {
            guard observation == .settled, !cancellationApplying else { return false }
            acknowledged = true; return true
        }
    }
}

/// Only public ticket closures retain this sentinel. A dropped ticket closes
/// unused admission or retains the exact active cleanup until it can acknowledge.
final class NativeCodexPreparedHandleLifetime: @unchecked Sendable {
    private let owner: NativeCodexPreparedRunOwnership
    private let registry: NativeCodexPreparedRunRegistry
    init(owner: NativeCodexPreparedRunOwnership, registry: NativeCodexPreparedRunRegistry) {
        self.owner = owner; self.registry = registry
    }
    deinit {
        let owner = owner, registry = registry
        owner.abandon { _ = registry.acknowledge(owner) }
    }
}

/// The store shares admission across its runtime proxies and legacy callers.
/// Opaque identity, rather than a request-string lookup, owns cancellation.
final class NativeCodexPreparedRunRegistry: @unchecked Sendable {
    enum Capacity { case exclusive, queued, shared }
    final class Identity: Sendable { fileprivate init() {} }
    private let identity = Identity()
    private var capacity: Capacity
    private let lock = NSLock()
    private var prepared: [ObjectIdentifier: NativeCodexPreparedRunOwnership] = [:]
    private var sharedLegacy: [ObjectIdentifier: NativeCodexSharedLegacyRunOwnership] = [:]
    private var legacy: NativeCodexLegacyRunOwnership?
    init(capacity: Capacity = .exclusive) { self.capacity = capacity }
    var queuesPreparedRuns: Bool { lock.withLock { capacity == .queued } }
    func setQueueingEnabled(_ enabled: Bool) {
        lock.withLock { capacity = enabled ? .queued : .exclusive }
    }
    private var count: Int { prepared.count + sharedLegacy.count + (legacy == nil ? 0 : 1) }
    var activeCount: Int { lock.withLock { count } }
    private func checkReservation(_ requestID: String) throws {
        guard !requestID.isEmpty, requestID.utf8.count <= 128 else { throw NativeRuntimeError.malformedResponse }
        guard count < (capacity == .exclusive ? 1 : 4),
              capacity != .queued || legacy == nil else { throw NativeRuntimeError.busy }
    }
    func reserve(_ requestID: String, fence: NativeWorkspacePublicationFence?,
                 input: NativeSubscriptionAttachmentAdmission.CodexInput? = nil) throws -> NativeCodexPreparedRunOwnership {
        try lock.withLock {
            try checkReservation(requestID)
            let owner = NativeCodexPreparedRunOwnership(requestID: requestID, fence: fence, input: input)
            owner.registryIdentity = identity
            prepared[ObjectIdentifier(owner)] = owner
            return owner
        }
    }
    func permits(_ owner: NativeCodexPreparedRunOwnership?) -> Bool {
        lock.withLock {
            if let owner {
                return prepared[ObjectIdentifier(owner)] === owner && !owner.isCancelled && !owner.isAcknowledged
            }
            // Unscoped compatibility admission is never a shared-run authority.
            return capacity != .shared && count == 0
        }
    }
    func reserveLegacy(_ requestID: String, fence: NativeWorkspacePublicationFence? = nil) throws -> NativeCodexLegacyRunOwnership {
        try lock.withLock {
            guard capacity != .shared, count == 0 else { throw NativeRuntimeError.busy }
            try checkReservation(requestID)
            let owner = NativeCodexLegacyRunOwnership(requestID: requestID, fence: fence)
            legacy = owner; return owner
        }
    }
    func permitsLegacy(_ owner: NativeCodexLegacyRunOwnership) -> Bool {
        lock.withLock { capacity != .shared && legacy === owner }
    }
    func legacyRun(requestID: String) -> NativeCodexLegacyRunOwnership? {
        lock.withLock { capacity != .shared && legacy?.requestID == requestID ? legacy : nil }
    }
    func finishLegacy(_ owner: NativeCodexLegacyRunOwnership) {
        lock.withLock {
            guard capacity != .shared, legacy === owner else { return }
            owner.finish(); legacy = nil
        }
    }
    func reserveSharedLegacy(_ requestID: String, fence: NativeWorkspacePublicationFence? = nil) throws -> NativeCodexSharedLegacyRunOwnership {
        try lock.withLock {
            guard capacity == .shared else { throw NativeRuntimeError.busy }
            try checkReservation(requestID)
            let owner = NativeCodexSharedLegacyRunOwnership(requestID: requestID, fence: fence, registryIdentity: identity)
            sharedLegacy[ObjectIdentifier(owner)] = owner
            return owner
        }
    }
    func permitsSharedLegacy(_ owner: NativeCodexSharedLegacyRunOwnership) -> Bool {
        lock.withLock { sharedLegacy[ObjectIdentifier(owner)] === owner && !owner.isCancelled }
    }
    func finishSharedLegacy(_ owner: NativeCodexSharedLegacyRunOwnership) -> Bool {
        guard owner.belongs(to: identity) else { return false }
        owner.observeSettlement()
        return lock.withLock {
            guard owner.belongs(to: identity) else { return false }
            if owner.isAcknowledged { return true }
            guard sharedLegacy[ObjectIdentifier(owner)] === owner, owner.acknowledge(registry: identity) else { return false }
            sharedLegacy.removeValue(forKey: ObjectIdentifier(owner)); return true
        }
    }
    func acknowledge(_ owner: NativeCodexPreparedRunOwnership) -> Bool {
        lock.withLock {
            guard owner.registryIdentity === identity else { return false }
            if owner.isAcknowledged { return true }
            guard prepared[ObjectIdentifier(owner)] === owner, owner.acknowledge() else { return false }
            prepared.removeValue(forKey: ObjectIdentifier(owner)); return true
        }
    }
}
