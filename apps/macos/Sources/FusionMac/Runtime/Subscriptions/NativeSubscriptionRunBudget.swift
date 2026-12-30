import Foundation

/// One native timing authority shared by the vendor timeout monitor, native
/// review/execution callbacks, and physical publication admission. Vendor events
/// never enter or extend native review or execution phases.
final class NativeSubscriptionRunBudget: @unchecked Sendable {
    enum End: Equatable, Sendable { case expired, cancelled, finished }

    struct Clock: Sendable {
        let now: @Sendable () -> Duration
        let sleepUntil: @Sendable (Duration) async throws -> Void
        static var continuous: Self {
            let origin = ContinuousClock.now
            return .init(now: { origin.duration(to: ContinuousClock.now) },
                         sleepUntil: { try await ContinuousClock().sleep(until: origin.advanced(by: $0)) })
        }
    }

    private struct Call {
        let id: String
        let token: UUID
        let mutation: Bool
        let command: Bool
        let browser: Bool
        var browserReviewCount = 0
        var browserReviewCeiling: Duration?
        var reviewed = false
        var approvalCompleted = false
        var executed = false
    }
    private enum Phase { case generation, approval, execution, ended(End) }
    private static let reads: Set<String> = ["listDirectory", "readFile", "readFileRange", "searchFiles"]
    private static let mutations: Set<String> = ["createFile", "replaceFile", "editFile", "createDirectory", "movePath", "trashPath"]
    private let lock = NSLock()
    private let clock: Clock
    private let onExpiry: @Sendable () -> Void
    private var phase = Phase.generation
    private var deadline: Duration
    private var remaining: Duration
    private var lastNow: Duration
    private var active: Call?
    private var usedIDs = Set<String>()
    private var usedTokens = Set<UUID>()
    private var timer: Task<Void, Never>?
    private var timerEpoch: UInt64 = 0
    private var endNotified = false
    private var waiters: [UUID: AsyncStream<End>.Continuation] = [:]

    init(remaining: Duration, clock: Clock = .continuous, onExpiry: @escaping @Sendable () -> Void = {}) throws {
        guard remaining > .zero, remaining <= .seconds(120) else { throw NativeSubscriptionToolError.limit }
        self.clock = clock; self.onExpiry = onExpiry
        let now = clock.now()
        self.remaining = remaining; lastNow = now; deadline = now + remaining
        lock.withLock { armTimerLocked() }
    }
    deinit {
        timer?.cancel()
        for waiter in waiters.values { waiter.yield(.cancelled); waiter.finish() }
    }

    func check() throws { try withActiveState { _ in () } }
    func remainingGeneration() throws -> Duration {
        try withActiveState { now in
            switch phase {
            case .approval, .execution: return remaining
            default: return deadline - now
            }
        }
    }

    func beginCall(callID: String, token: UUID, toolName: String) throws {
        try withActiveState { _ in
            guard case .generation = phase, active == nil,
                  !callID.isEmpty, callID.utf8.count <= 128,
                  Self.reads.contains(toolName) || Self.mutations.contains(toolName) || toolName == "runCommand" || NativeBrowserToolLimits.names.contains(toolName) else {
                throw NativeSubscriptionToolError.invalidPhase
            }
            guard !usedIDs.contains(callID), !usedTokens.contains(token) else { throw NativeSubscriptionToolError.replay }
            guard usedTokens.count < 24 else { throw NativeSubscriptionToolError.limit }
            usedIDs.insert(callID); usedTokens.insert(token)
            active = Call(id: callID, token: token, mutation: Self.mutations.contains(toolName), command: toolName == "runCommand",
                browser: NativeBrowserToolLimits.names.contains(toolName))
        }
    }
    func beginApproval(callID: String, token: UUID, maximumDuration: Duration = .seconds(600)) throws {
        try withActiveState { now in
            guard case .generation = phase, var call = active,
                  call.id == callID, call.token == token,
                  (call.mutation || call.command || call.browser),
                  (!call.reviewed || call.browser), maximumDuration > .zero, maximumDuration <= .seconds(600) else {
                throw NativeSubscriptionToolError.invalidPhase
            }
            var reviewDeadline = now + maximumDuration
            if call.browser {
                guard call.browserReviewCount < 16 else { throw NativeSubscriptionToolError.limit }
                // Sequential upload sheets cannot extend their original transfer's ceiling.
                reviewDeadline = min(reviewDeadline, call.browserReviewCeiling ?? reviewDeadline)
                guard now < reviewDeadline else { throw NativeSubscriptionToolError.limit }
                call.browserReviewCeiling = reviewDeadline
                call.browserReviewCount += 1
            }
            remaining = deadline - now
            call.reviewed = true; active = call; phase = .approval
            deadline = reviewDeadline
            armTimerLocked()
        }
    }
    func endApproval(callID: String, token: UUID) throws {
        try withActiveState { now in
            guard case .approval = phase, var call = active,
                  call.id == callID, call.token == token else { throw NativeSubscriptionToolError.invalidPhase }
            call.approvalCompleted = true; active = call
            phase = .generation; deadline = now + remaining
            armTimerLocked()
        }
    }
    /// Only the native command handler may enter this phase, after its exact
    /// review and editor admission. The worker owns its <=120s command timeout;
    /// this 125s outer ceiling also includes bounded process cleanup.
    func beginExecution(callID: String, token: UUID) throws {
        try withActiveState { now in
            guard case .generation = phase, var call = active,
                  call.id == callID, call.token == token, call.command,
                  call.approvalCompleted, !call.executed else { throw NativeSubscriptionToolError.invalidPhase }
            remaining = deadline - now
            call.executed = true; active = call; phase = .execution
            deadline = now + .seconds(125)
            armTimerLocked()
        }
    }
    func endExecution(callID: String, token: UUID) throws {
        try withActiveState { now in
            guard case .execution = phase, let call = active,
                  call.id == callID, call.token == token else { throw NativeSubscriptionToolError.invalidPhase }
            phase = .generation; deadline = now + remaining
            armTimerLocked()
        }
    }
    func endCall(callID: String, token: UUID) throws {
        try withActiveState { _ in
            guard case .generation = phase, let call = active,
                  call.id == callID, call.token == token else { throw NativeSubscriptionToolError.invalidPhase }
            active = nil
        }
    }

    func cancel() { notify(lock.withLock { endLocked(.cancelled) }) }
    /// Normal settlement closes timer/publication admission without revoking the
    /// original fence, which the outer owner still needs for final delivery.
    func finish() throws {
        var delivery: End?
        try withActiveState { _ in
            guard active == nil else { throw NativeSubscriptionToolError.invalidPhase }
            delivery = endLocked(.finished)
        }
        notify(delivery)
    }

    /// Each observer receives the same terminal reason. Cancelling an observer
    /// removes only that waiter; it never cancels the shared run budget.
    func waitForEnd() async -> End {
        let id = UUID(), pair = AsyncStream<End>.makeStream(bufferingPolicy: .bufferingOldest(1))
        pair.continuation.onTermination = { [weak self] _ in
            _ = self?.lock.withLock { self?.waiters.removeValue(forKey: id) }
        }
        let ended: End? = lock.withLock {
            if case .ended(let end) = phase, endNotified { return end }
            waiters[id] = pair.continuation
            return nil
        }
        if let ended { pair.continuation.yield(ended); pair.continuation.finish() }
        for await end in pair.stream { return end }
        return .cancelled
    }

    private func withActiveState<T>(_ action: (Duration) throws -> T) throws -> T {
        var delivery: End?
        let result: Result<T, Error> = lock.withLock {
            if case .ended(let end) = phase {
                return .failure(end == .expired ? NativeSubscriptionToolError.limit : NativeSubscriptionToolError.stale)
            }
            let now = clock.now()
            guard now >= lastNow, now < deadline else {
                delivery = endLocked(.expired)
                return .failure(NativeSubscriptionToolError.limit)
            }
            lastNow = now
            return Result { try action(now) }
        }
        notify(delivery)
        return try result.get()
    }
    private func armTimerLocked() {
        timer?.cancel(); timerEpoch += 1
        let epoch = timerEpoch, until = deadline, clock = clock
        timer = Task { [weak self] in
            do { try await clock.sleepUntil(until) } catch { return }
            self?.timerFired(epoch: epoch)
        }
    }
    private func timerFired(epoch: UInt64) {
        let delivery: End? = lock.withLock {
            guard epoch == timerEpoch else { return nil }
            if case .ended = phase { return nil }
            let now = clock.now()
            guard now >= lastNow, now < deadline else { return endLocked(.expired) }
            // An injected/spurious early wake is rearmed, never treated as expiry.
            lastNow = now; armTimerLocked()
            return nil
        }
        notify(delivery)
    }
    private func endLocked(_ end: End) -> End? {
        if case .ended = phase { return nil }
        phase = .ended(end); active = nil; timerEpoch += 1
        timer?.cancel(); timer = nil
        return end
    }
    private func notify(_ end: End?) {
        guard let end else { return }
        // Revocation is outside our mutex and precedes all observers, including
        // those that subscribe while the revocation callback is running.
        if end == .expired { onExpiry() }
        let observers = lock.withLock {
            endNotified = true
            let observers = Array(waiters.values)
            waiters.removeAll()
            return observers
        }
        for observer in observers { observer.yield(end); observer.finish() }
    }
}
