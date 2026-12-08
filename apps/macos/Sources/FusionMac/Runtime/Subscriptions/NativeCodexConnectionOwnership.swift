import Foundation

enum NativeCodexConnectionTaskRole: Hashable, Sendable {
    case reader, controller, writer(Int), rpcDeadline(Int), initialized, denial(Int), textJoin(UUID)
}
enum NativeCodexConnectionReadDisposition: Equatable, Sendable {
    case pending, validatedEOF, rejectedEOF, abandoned
}

/// One original connection. Nonisolated cancellation seals write admission before
/// actor dispatch. The preinstalled controller is the only cancellation dispatch.
final class NativeCodexConnectionOwnership: @unchecked Sendable {
    let signals: AsyncStream<NativeCodexTransportError>
    private let continuation: AsyncStream<NativeCodexTransportError>.Continuation
    private let lock = NSLock()
    private var failure: NativeCodexTransportError?
    private var readState: NativeCodexConnectionReadDisposition = .pending
    init() {
        let pair = AsyncStream<NativeCodexTransportError>.makeStream(bufferingPolicy: .bufferingOldest(1))
        signals = pair.stream; continuation = pair.continuation
    }
    var isOpen: Bool { lock.withLock { failure == nil } }
    var cause: NativeCodexTransportError? { lock.withLock { failure } }
    var readDisposition: NativeCodexConnectionReadDisposition { lock.withLock { readState } }
    func endReading(_ disposition: NativeCodexConnectionReadDisposition) {
        lock.withLock { if readState == .pending { readState = disposition } }
    }
    /// A successful claim owns only this imminent write. Already claimed work
    /// remains retained until return; no lock is held across physical I/O.
    func claimWrite() -> Bool { lock.withLock { failure == nil } }
    func cancel() { seal(.cancelled) }
    func seal(_ error: NativeCodexTransportError) {
        let first = lock.withLock {
            guard failure == nil else { return false }
            failure = error; return true
        }
        if first { continuation.yield(error); continuation.finish() }
    }
}
