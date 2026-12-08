import Foundation

enum NativeClaudeWorkspaceDeliveryTaskRole: Sendable { case producer, controller }

/// Thread-safe bounded candidate buffer. The producer forwards only nonterminal
/// events; its outside observer alone may publish the recorded terminal.
final class NativeClaudeWorkspaceDeliveryCandidate: @unchecked Sendable {
    private let lock = NSLock()
    private var terminal: NativeRuntimeEvent?
    func receive(_ event: NativeRuntimeEvent,
                 continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) throws {
        try lock.withLock {
            guard terminal == nil else { throw NativeRuntimeError.malformedResponse }
            if case .completed = event { terminal = event; return }
            try Self.yield(event, continuation: continuation)
        }
    }
    func publish(continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) throws {
        try lock.withLock {
            guard let terminal else { throw NativeRuntimeError.malformedResponse }
            try Self.yield(terminal, continuation: continuation)
        }
    }
    private static func yield(_ event: NativeRuntimeEvent,
                              continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) throws {
        switch continuation.yield(event) {
        case .enqueued: break
        case .dropped: throw NativeRuntimeError.outputTooLarge
        case .terminated: throw NativeRuntimeError.cancelled
        @unknown default: throw NativeRuntimeError.cancelled
        }
    }
}
