import Foundation
import Darwin

/// A stream result and a returned cancellation request are not cleanup proof.
enum NativeRuntimeCleanupState: Sendable, Equatable {
    case settled, pending, ownershipUnknown
}
enum NativeRuntimeCleanupMode: Sendable, Equatable { case finish, cancel }

/// Retains physical ownership independently of any pane, stream, or external
/// observer. The task joins run callbacks from outside those callbacks.
final class NativeRuntimeCleanupOwner: @unchecked Sendable {
    private let lock = NSLock()
    private var begun = false
    private var joined = false
    private var observed: NativeRuntimeCleanupState = .pending
    private var finalObservation: (@Sendable () -> NativeRuntimeCleanupState)?
    private var retained: NativeRuntimeCleanupOwner?
    private var joinWaiters: [CheckedContinuation<Void, Never>] = []

    var state: NativeRuntimeCleanupState {
        let observe = lock.withLock { joined ? finalObservation : nil }
        if let observe { publish(observe()) }
        return lock.withLock { observed }
    }

    /// Synchronizes only the initial task-snapshot join, not a pending process
    /// wait. Callers may then observe genuine pending/unknown physical cleanup.
    func waitForInitialJoin() async {
        await withCheckedContinuation { continuation in
            let returned = lock.withLock {
                if joined { return true }
                joinWaiters.append(continuation); return false
            }
            if returned { continuation.resume() }
        }
    }

    func begin(tasks: [Task<Void, Never>], finalObservation: @escaping @Sendable () -> NativeRuntimeCleanupState) {
        let start = lock.withLock {
            guard !begun else { return false }
            begun = true
            self.finalObservation = finalObservation
            retained = self
            return true
        }
        guard start else { return }
        Task.detached { [self] in
            for task in tasks { await task.value }
            let waiters = lock.withLock {
                joined = true
                let values = joinWaiters; joinWaiters = []; return values
            }
            for waiter in waiters { waiter.resume() }
            while state == .pending {
                // This retained observer is not a public timeout waiter. A
                // pending native command continues to own its process/lease.
                do { try await Task.sleep(for: .milliseconds(50)) }
                catch { return }
            }
        }
    }

    private func publish(_ value: NativeRuntimeCleanupState) {
        let released: (NativeRuntimeCleanupOwner?, (@Sendable () -> NativeRuntimeCleanupState)?) = lock.withLock {
            guard observed != .ownershipUnknown, observed != .settled else { return (nil, nil) }
            observed = value
            guard value == .settled else { return (nil, nil) }
            let old = (retained, finalObservation)
            retained = nil; finalObservation = nil
            return old
        }
        withExtendedLifetime(released) {}
    }
}

final class NativeRuntimeCancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}

/// One-use reservation. Registry identity and this object's closed state survive
/// acknowledgment; an old ticket can never resolve to a newer same-name run.
final class NativeRuntimeRunAdmission: @unchecked Sendable {
    let requestID: String
    let cancellation = NativeRuntimeCancellationToken()
    let cleanupOwner = NativeRuntimeCleanupOwner()
    let legacy: Bool
    private let lock = NSLock()
    private var acknowledged = false
    var isAcknowledged: Bool { lock.withLock { acknowledged } }
    func markAcknowledged() { lock.withLock { acknowledged = true } }
    private var activated = false
    private var closed = false
    private var startTask: Task<Void, Never>?
    private var cancellationAction: (@Sendable () -> Void)?

    init(requestID: String, legacy: Bool) { self.requestID = requestID; self.legacy = legacy }
    func activate() -> Bool {
        lock.withLock {
            guard !activated, !closed else { return false }
            activated = true; return true
        }
    }
    func installStartTask(_ task: Task<Void, Never>) { lock.withLock { startTask = task } }
    var activationTask: Task<Void, Never>? { lock.withLock { startTask } }
    var wasActivated: Bool { lock.withLock { activated } }
    var isClosed: Bool { lock.withLock { closed } }
    func close() { lock.withLock { closed = true; cancellationAction = nil } }
    func installCancellationAction(_ action: @escaping @Sendable () -> Void) {
        let invoke = lock.withLock {
            guard !closed else { return cancellation.isCancelled }
            cancellationAction = action
            return cancellation.isCancelled
        }
        if invoke { action() }
    }
    func cancel() {
        let action = lock.withLock { () -> (@Sendable () -> Void)? in
            guard !closed else { return nil }
            closed = true; cancellation.cancel()
            let action = cancellationAction; cancellationAction = nil
            return action
        }
        action?()
    }
    func authorizeLaunch<T>(_ operation: () throws -> T) throws -> T {
        try lock.withLock {
            guard activated, !closed, !cancellation.isCancelled else { throw NativeRuntimeError.cancelled }
            return try operation()
        }
    }
}

final class NativeRuntimeRunRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: NativeRuntimeRunAdmission] = [:]
    private var legacyTombstones = Set<String>()
    private var legacyAdmissionClosed = false
    private let capacity: Int
    init(capacity: Int = 128) { self.capacity = capacity }

    func reserve(_ id: String, legacy: Bool) throws -> NativeRuntimeRunAdmission {
        try lock.withLock {
            guard !id.isEmpty, id.utf8.count <= 128 else { throw NativeRuntimeError.malformedResponse }
            guard !legacyTombstones.contains(id), !(legacy && legacyAdmissionClosed) else { throw NativeRuntimeError.cancelled }
            guard entries[id] == nil, entries.count < capacity else { throw NativeRuntimeError.busy }
            let value = NativeRuntimeRunAdmission(requestID: id, legacy: legacy)
            entries[id] = value; return value
        }
    }
    func contains(_ value: NativeRuntimeRunAdmission) -> Bool { lock.withLock { entries[value.requestID] === value } }
    func lookup(_ id: String) -> NativeRuntimeRunAdmission? { lock.withLock { entries[id] } }
    func legacyCancellation(_ id: String) -> NativeRuntimeRunAdmission? {
        lock.withLock {
            if let value = entries[id] { return value }
            guard id.utf8.count <= 128, legacyTombstones.count < capacity else {
                legacyAdmissionClosed = true; return nil
            }
            legacyTombstones.insert(id)
            return nil
        }
    }
    func acknowledge(_ value: NativeRuntimeRunAdmission) -> Bool {
        if value.isAcknowledged { return true }
        guard value.isClosed, value.cleanupOwner.state == .settled else { return false }
        return lock.withLock {
            if value.isAcknowledged { return true }
            guard let current = entries[value.requestID] else { return false }
            guard current === value else { return false }
            entries[value.requestID] = nil; value.markAcknowledged(); return true
        }
    }
}

/// Opaque native ticket. Methods retain their exact runtime/admission, never
/// rediscover ownership from the currently selected provider or request string.
final class NativeRuntimeRunTicket: @unchecked Sendable {
    let requestID: String
    fileprivate let admission: NativeRuntimeRunAdmission
    private let observe: @Sendable (NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState
    private let acknowledge: @Sendable () -> Bool
    init(admission: NativeRuntimeRunAdmission,
         observe: @escaping @Sendable (NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState,
         acknowledge: @escaping @Sendable () -> Bool) {
        requestID = admission.requestID; self.admission = admission
        self.observe = observe; self.acknowledge = acknowledge
    }
    func requestCancellation() { admission.cancel() }
    /// Does not join physical work. Actor scheduling and launch admission mean
    /// this is not a strict wall-clock deadline guarantee.
    func cleanup(_ mode: NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState {
        if case .cancel = mode { requestCancellation() }
        return await observe(mode)
    }
    /// The caller acknowledges only after its producer has joined.
    func acknowledgeCleanup() -> Bool { acknowledge() }
    func belongs(to value: NativeRuntimeRunAdmission) -> Bool { admission === value }
    var reservation: NativeRuntimeRunAdmission { admission }
}

/// Owns temporary parent descriptors used only while preparing posix_spawn.
/// A failed close is recorded once: retrying could close a reused descriptor.
final class NativeRuntimeSpawnDescriptorOwner: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptors: [Int32] = []
    private var closed = false
    private var unknown = false
    private let closeDescriptor: @Sendable (Int32) -> Int32
    init(closeDescriptor: @escaping @Sendable (Int32) -> Int32 = { Darwin.close($0) }) {
        self.closeDescriptor = closeDescriptor
    }
    func adopt(_ descriptor: Int32) {
        lock.withLock {
            precondition(!closed && descriptor >= 3)
            descriptors.append(descriptor)
        }
    }
    func closeAll() {
        lock.withLock {
            guard !closed else { return }
            closed = true
            for descriptor in descriptors {
                if closeDescriptor(descriptor) != 0 { unknown = true }
            }
        }
    }
    var state: NativeRuntimeCleanupState {
        lock.withLock { unknown ? .ownershipUnknown : (closed || descriptors.isEmpty ? .settled : .pending) }
    }
}
