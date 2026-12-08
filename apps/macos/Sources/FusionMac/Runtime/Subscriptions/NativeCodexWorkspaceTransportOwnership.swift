import Foundation

enum NativeCodexWorkspaceTransportTaskRole: Hashable, Sendable {
    case reader, controller, requestWriter(Int), writer(Int), closeInput, failureNotification
}

/// Nonisolated cancellation and exact command receipt delivery; no I/O under lock.
final class NativeCodexWorkspaceTransportOwnership: @unchecked Sendable {
    let signals: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private let lock = NSLock()
    private var cancelled = false
    private var cleanupState: NativeRuntimeCleanupState = .pending
    private var commands: NativeSubscriptionCommandOwnership?
    init() {
        let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
        signals = pair.stream; continuation = pair.continuation
    }
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() {
        let first = lock.withLock { if cancelled { return false }; cancelled = true; return true }
        if first { continuation.yield(()); continuation.finish() }
    }
    func finishController() { continuation.finish() }
    func attach(_ value: NativeSubscriptionCommandOwnership) {
        let observed = lock.withLock { () -> NativeRuntimeCleanupState? in
            guard commands == nil || commands === value else { return nil }
            commands = value; return cleanupState
        }
        if let observed { value.observeVendorCleanup(observed) }
    }
    func observe(_ value: NativeRuntimeCleanupState) -> NativeRuntimeCleanupState {
        let result = lock.withLock { () -> (NativeRuntimeCleanupState, NativeSubscriptionCommandOwnership?) in
            switch value {
            case .ownershipUnknown:
                cleanupState = .ownershipUnknown
            case .settled:
                if cleanupState != .ownershipUnknown { cleanupState = .settled }
            case .pending:
                break
            }
            return (cleanupState, commands)
        }
        result.1?.observeVendorCleanup(result.0)
        return result.0
    }
}
