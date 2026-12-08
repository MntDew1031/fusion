import Foundation
import FusionCore

/// Lossless bounded delivery. Only adjacent queued text deltas may coalesce;
/// controls retain their order, and summary consumers still see every UTF-8 byte.
final class NativeRuntimeEventRelay: @unchecked Sendable {
    private typealias Waiter = CheckedContinuation<NativeRuntimeEvent?, Error>
    private let lock = NSLock()
    private var queue: [NativeRuntimeEvent] = []
    private var queuedTextBytes = 0
    private var waiter: Waiter?
    private var terminal: Result<Void, Error>?
    private var ordinaryCompletionAdmitted = false

    // One bounded streamed answer plus its independently validated terminal copy.
    private let maximumTextBytes: Int
    private let maximumQueuedTextBytes: Int

    init(maximumTextBytes: Int = NativeRuntimeProtocolV1.maximumOutputBytes) {
        self.maximumTextBytes = maximumTextBytes
        self.maximumQueuedTextBytes = min(maximumTextBytes, NativeChatLibraryLimits.maximumAssistantMessageBytes) * 2
    }

    static let overflow = NativeRuntimeError.runtimeFailure(code: "response-event-buffer-overflow", message: "")

    func stream(onCancel: @escaping @Sendable () -> Void) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        let lifetime = ConsumerLifetime { [self] in
            if cancelIfOpen() { onCancel() }
        }
        return AsyncThrowingStream(unfolding: { [self, lifetime] in
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                let event = try await withCheckedThrowingContinuation { take($0) }
                try Task.checkCancellation()
                return event
            } onCancel: { lifetime.cancel() }
        })
    }

    func yield(_ event: NativeRuntimeEvent) throws {
        let textBytes = Self.textBytes(event)
        // A completion shares the run's retained String; it is not another
        // streamed chunk. Keep finite backpressure on queued deltas independently
        // of the total answer length, and permit the single terminal reference.
        let bytes = queuedBytes(event)
        let ready = try lock.withLock { () throws -> Waiter? in
            guard terminal == nil else { throw NativeRuntimeError.cancelled }
            guard !ordinaryCompletionAdmitted else { throw Self.overflow }
            if maximumTextBytes == NativeChatLibraryLimits.maximumStreamedAssistantMessageBytes,
               case .completed = event { ordinaryCompletionAdmitted = true }
            guard textBytes <= maximumTextBytes else {
                throw NativeRuntimeError.outputTooLarge
            }
            if let current = waiter { waiter = nil; return current }
            guard bytes <= maximumQueuedTextBytes - queuedTextBytes else { throw Self.overflow }
            if case .delta(let text) = event, case .delta = queue.last {
                // Remove the stored reference before appending to avoid copying a growing prefix.
                if case .delta(var previous) = queue.removeLast() {
                    previous.append(text)
                    queue.append(.delta(previous))
                }
            } else if case .reasoningDelta(let text) = event, case .reasoningDelta = queue.last {
                if case .reasoningDelta(var previous) = queue.removeLast() {
                    previous.append(text)
                    queue.append(.reasoningDelta(previous))
                }
            } else {
                guard queue.count < NativeRuntimeProtocolV1.maximumBufferedEvents else { throw Self.overflow }
                queue.append(event)
            }
            queuedTextBytes += bytes
            return nil
        }
        ready?.resume(returning: event)
    }

    func finish(throwing error: Error? = nil) {
        let completion: Result<Void, Error> = error.map(Result.failure) ?? .success(())
        let ready = lock.withLock { () -> Waiter? in
            guard terminal == nil else { return nil }
            terminal = completion
            let current = waiter; waiter = nil
            return current
        }
        ready?.resume(with: completion.map { nil })
    }

    private func take(_ continuation: Waiter) {
        let result = lock.withLock { () -> Result<NativeRuntimeEvent?, Error>? in
            if !queue.isEmpty {
                let event = queue.removeFirst()
                queuedTextBytes -= queuedBytes(event)
                return .success(event)
            }
            if let terminal { return terminal.map { nil } }
            guard waiter == nil else { return .failure(NativeRuntimeError.busy) }
            waiter = continuation
            return nil
        }
        if let result { continuation.resume(with: result) }
    }

    private func cancelIfOpen() -> Bool {
        let result = lock.withLock { () -> (Bool, Waiter?) in
            guard terminal == nil else { return (false, nil) }
            terminal = .failure(NativeRuntimeError.cancelled)
            queue.removeAll(); queuedTextBytes = 0
            let current = waiter; waiter = nil
            return (true, current)
        }
        result.1?.resume(throwing: NativeRuntimeError.cancelled)
        return result.0
    }

    private func queuedBytes(_ event: NativeRuntimeEvent) -> Int {
        if maximumTextBytes == NativeChatLibraryLimits.maximumStreamedAssistantMessageBytes,
           case .completed = event { return 0 }
        return Self.textBytes(event)
    }

    private static func textBytes(_ event: NativeRuntimeEvent) -> Int {
        switch event {
        case .delta(let text), .reasoningDelta(let text), .completed(let text, _, _), .fileProposal(let text, _, _, _): text.utf8.count
        default: 0
        }
    }

    /// Releasing an unconsumed stream must still retire its exact producer.
    private final class ConsumerLifetime: @unchecked Sendable {
        let cancel: @Sendable () -> Void
        init(cancel: @escaping @Sendable () -> Void) { self.cancel = cancel }
        deinit { cancel() }
    }
}
