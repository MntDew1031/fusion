import Foundation

/// One synchronous liveness leaf. Invalidation closes new admissions and joins
/// the already-admitted constant-time critical section before returning.
final class ProjectFileWriteLivenessLeaf: @unchecked Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    private let condition = NSCondition()
    private let requestLock = NSLock()
    private let invalidationCheckpoint: @Sendable () -> Void
    private var valid = true
    private var invalidationRequested = false

    init(invalidationCheckpoint: @escaping @Sendable () -> Void = {}) {
        self.invalidationCheckpoint = invalidationCheckpoint
    }

    func validate() throws {
        condition.lock(); defer { condition.unlock() }
        guard valid, !hasInvalidationRequest else {
            throw ProjectFileWriteOperationError.staleOperation
        }
    }

    func withAdmission<T>(_ body: () throws -> T) throws -> T {
        condition.lock()
        defer { condition.unlock() }
        guard valid, !hasInvalidationRequest else {
            throw ProjectFileWriteOperationError.staleOperation
        }
        // Keep the exact leaf locked for the whole nested commit admission.
        // The composite gate acquires source then service and releases them in
        // reverse order, so invalidation either wins before admission or joins
        // the complete constant-time critical section.
        return try body()
    }

    func invalidateAndWait() {
        requestLock.lock()
        invalidationRequested = true
        requestLock.unlock()
        // Content-free deterministic seam, deliberately outside the lifecycle
        // lock. Production leaves use the default no-op.
        invalidationCheckpoint()
        condition.lock()
        valid = false
        condition.unlock()
    }

    private var hasInvalidationRequest: Bool {
        requestLock.lock(); defer { requestLock.unlock() }
        return invalidationRequested
    }

    var description: String { "ProjectFileWriteLivenessLeaf([redacted])" }
    var debugDescription: String { description }
}

/// The only commit-admission order: source, then project service, then the
/// authoritative S1c operation gate. The supplied closure is synchronous and
/// T1 uses it only to record a constant event; later S2 owns the exchange call.
enum ProjectFileWriteLiveOwnerGateError: Error { case operationRefused }

struct ProjectFileWriteLiveOwnerGate {
    let source: ProjectFileWriteLivenessLeaf
    let service: ProjectFileWriteLivenessLeaf
    let operationAdmission: @Sendable () -> Bool

    func admitCommit(_ body: () throws -> Void) throws {
        try source.withAdmission {
            try service.withAdmission {
                guard operationAdmission() else {
                    throw ProjectFileWriteLiveOwnerGateError.operationRefused
                }
                try body()
            }
        }
    }

    /// Bounded observation holds the same source -> service order but never
    /// reaches the operation commit gate. Invalidation that starts during the
    /// read joins it, and its pre-lock request prevents later worker admission.
    func observe<T>(_ body: () throws -> T) throws -> T {
        let value = try source.withAdmission {
            try service.withAdmission { try body() }
        }
        try source.validate()
        try service.validate()
        return value
    }

}
