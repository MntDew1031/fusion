import Foundation

/// Response-direction routing for one shared connection. The enclosing transport
/// must pass frames only from its exact original reader/process, and separately
/// validate/dispatch notifications and server-originated native requests.
final class NativeCodexMultiplexedResponseRouter: @unchecked Sendable {
    typealias Ticket = NativeCodexMultiplexedRPCBudget.Ticket
    typealias Completion = @Sendable (Result<Data, NativeCodexTransportError>) -> Void
    enum Disposition: Equatable { case delivered, ignoredCancelled }
    private struct Pending {
        let ticket: Ticket
        let completion: Completion
    }
    private enum Retired { case answered, cancelled }
    private let lock = NSLock()
    private let budget: NativeCodexMultiplexedRPCBudget
    private let writer: NativeCodexMultiplexedWriter
    private let failureBoundary: @Sendable () -> Void
    private var pending: [Int: Pending] = [:]
    private var retired: [Int: Retired] = [:]
    private var failure: NativeCodexTransportError?
    private var receivedBytes = 0
    private var ignoredResponses = 0
    // Response frames only; per-run generation/native receive budgets remain
    // separate. Even ignored late replies consume this connection's finite cap.
    static let maximumResponseBytes = 4 * NativeCodexProtocol.maximumSessionOutputBytes
    static let maximumIgnoredResponses = NativeCodexProtocol.maximumRequests

    init(budget: NativeCodexMultiplexedRPCBudget, writer: NativeCodexMultiplexedWriter,
         failureBoundary: @escaping @Sendable () -> Void = {}) {
        self.budget = budget; self.writer = writer; self.failureBoundary = failureBoundary
    }
    var pendingCount: Int { lock.withLock { pending.count } }
    var terminalError: NativeCodexTransportError? { lock.withLock { failure } }

    /// Call before enqueueing its writer job. Issued IDs from another budget,
    /// reused routes and requests whose write already began cannot be registered.
    func register(_ ticket: Ticket, completion: @escaping Completion) throws {
        try lock.withLock {
            guard failure == nil else { throw failure! }
            guard pending.count < 8 else { throw NativeCodexTransportError.busy }
            guard pending[ticket.id] == nil, retired[ticket.id] == nil,
                  budget.canRegisterResponse(ticket) else { throw NativeCodexTransportError.invalidRequest }
            pending[ticket.id] = Pending(ticket: ticket, completion: completion)
        }
    }

    /// Route only a complete response line from the original connection reader.
    /// Resuming a completion never runs under the router or budget mutex.
    @discardableResult func consumeResponse(_ line: Data) throws -> Disposition {
        switch lock.withLock({ consumeLocked(line) }) {
        case .delivered(let completion, let result): completion(result); return .delivered
        case .ignored: return .ignoredCancelled
        case .failed(let error, let completions):
            completions.forEach { $0(.failure(error)) }
            throw error
        }
    }

    private enum Delivery {
        case delivered(Completion, Result<Data, NativeCodexTransportError>)
        case ignored
        case failed(NativeCodexTransportError, [Completion])
    }
    /// Detection, first-failure latching, admission closure and callback removal
    /// are one locked transition. A second receiver cannot slip through a gap
    /// between detecting fatal protocol state and the later callback delivery.
    private func consumeLocked(_ line: Data) -> Delivery {
        do {
            guard failure == nil else { throw failure! }
            guard line.count <= Self.maximumResponseBytes - receivedBytes else { throw NativeCodexTransportError.outputLimit }
            receivedBytes += line.count
            guard case .response(let id, let value, let failed) = try NativeCodexProtocol.decode(line) else {
                throw NativeCodexTransportError.unexpectedResponse
            }
            if let current = pending[id] {
                guard budget.writeWasClaimed(current.ticket) == true,
                      budget.responseResolved(current.ticket) else { throw NativeCodexTransportError.unexpectedResponse }
                pending.removeValue(forKey: id); retired[id] = .answered
                return .delivered(current.completion, failed ? .failure(.remoteFailure) : .success(value))
            }
            if retired[id] == .cancelled {
                guard ignoredResponses < Self.maximumIgnoredResponses else { throw NativeCodexTransportError.outputLimit }
                ignoredResponses += 1
                return .ignored
            }
            // A duplicate answered response and an unknown ID both represent
            // broken shared protocol state. Neither may resume another run.
            throw NativeCodexTransportError.unexpectedResponse
        } catch {
            let cause = failure ?? (error as? NativeCodexTransportError ?? .malformedFrame)
            let firstFailure = failure == nil
            let completions = sealLocked(cause)
            if firstFailure { failureBoundary() } // Internal deterministic test seam; no I/O in production.
            return .failed(cause, completions)
        }
    }

    /// Cancels this exact response only. The writer's task still requires its own
    /// outside join; resolving this continuation cannot manufacture writer proof.
    @discardableResult func cancel(_ ticket: Ticket) -> Bool {
        let completion: Completion? = lock.withLock {
            guard let original = pending[ticket.id], original.ticket === ticket else { return nil }
            pending.removeValue(forKey: ticket.id); retired[ticket.id] = .cancelled
            budget.responseResolved(ticket)
            return original.completion
        }
        completion?(.failure(.cancelled))
        return completion != nil
    }

    /// First failure wins. The caller must seal native/run admission and initiate
    /// original-child shutdown; this closes RPC/write admission and resolves only
    /// its own callbacks. It never kills a process or releases an account lease.
    func seal(_ error: NativeCodexTransportError = .cancelled) {
        let completions = lock.withLock { sealLocked(error) }
        completions.forEach { $0(.failure(error)) }
    }

    /// Router lock must already be held. Budget/writer have no callbacks into
    /// this object while locked; completions are returned for outside delivery.
    private func sealLocked(_ error: NativeCodexTransportError) -> [Completion] {
        guard failure == nil else { return [] }
        failure = error
        budget.sealAccount(); writer.sealAccount()
        let values = Array(pending.values); pending.removeAll()
        for value in values {
            retired[value.ticket.id] = .cancelled
            budget.responseResolved(value.ticket)
        }
        return values.map(\.completion)
    }
}
