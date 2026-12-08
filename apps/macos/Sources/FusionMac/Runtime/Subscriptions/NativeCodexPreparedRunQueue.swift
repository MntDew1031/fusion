import Foundation

/// Predispatch FIFO for the exclusive Codex account connectors. A slot belongs
/// to the opaque prepared owner, never a request label or the current account.
/// The outside settlement observer releases it only after the original owner
/// joins startup, store delivery, native work and any cancellation retirement.
final class NativeCodexPreparedRunQueue: @unchecked Sendable {
    private struct Waiting {
        let owner: NativeCodexPreparedRunOwnership
        let continuation: CheckedContinuation<Void, Error>
    }
    private let lock = NSLock()
    private var active: NativeCodexPreparedRunOwnership?
    private var waiting: [Waiting] = []
    private var failed = false
    private static let cleanupFailure = NativeRuntimeError.invalidRequest(
        "Fusion stopped the queued ChatGPT turn because cleanup of the previous turn could not be verified."
    )

    func acquire(_ owner: NativeCodexPreparedRunOwnership,
                 waiting publish: @Sendable () throws -> Void) async throws {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try owner.check()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if owner.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: NativeRuntimeError.cancelled)
                } else if failed {
                    lock.unlock()
                    continuation.resume(throwing: Self.cleanupFailure)
                } else if active == nil {
                    active = owner
                    lock.unlock()
                    observe(owner)
                    continuation.resume()
                } else {
                    // Registry admission independently bounds this queue to four
                    // original owners, including the currently running one.
                    waiting.append(.init(owner: owner, continuation: continuation))
                    lock.unlock()
                    do { try publish() }
                    catch { cancelWaiting(owner) }
                }
            }
            try Task.checkCancellation()
            try owner.check()
        } onCancel: { self.cancelWaiting(owner) }
    }

    private func observe(_ owner: NativeCodexPreparedRunOwnership) {
        Task.detached { [self, owner] in
            let state = await owner.waitForSettlement()
            release(owner, state: state)
        }
    }

    private func cancelWaiting(_ owner: NativeCodexPreparedRunOwnership) {
        let removed: Waiting? = lock.withLock {
            guard let index = waiting.firstIndex(where: { $0.owner === owner }) else { return nil }
            return waiting.remove(at: index)
        }
        removed?.continuation.resume(throwing: NativeRuntimeError.cancelled)
    }

    private func release(_ owner: NativeCodexPreparedRunOwnership, state: NativeRuntimeCleanupState) {
        lock.lock()
        guard active === owner else { lock.unlock(); return }
        guard state == .settled else {
            // Unknown ownership never permits a successor to use this account.
            // Keep the exact owner retained; cancel only the undispatched queue.
            failed = true
            let rejected = waiting; waiting.removeAll()
            lock.unlock()
            for entry in rejected { entry.continuation.resume(throwing: Self.cleanupFailure) }
            return
        }
        active = nil
        let next: Waiting? = waiting.isEmpty ? nil : waiting.removeFirst()
        active = next?.owner
        lock.unlock()
        if let next {
            observe(next.owner)
            next.continuation.resume()
        }
    }
}
