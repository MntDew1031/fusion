/// A single disconnection budget shared by timed retries and immediate wake/path retries.
struct NativeReconnectSchedule {
    let deadline: ContinuousClock.Instant
    private var failures = 0

    init(disconnectedAt: ContinuousClock.Instant) { deadline = disconnectedAt.advanced(by: .seconds(300)) }

    func canAttempt(at now: ContinuousClock.Instant) -> Bool { now < deadline }

    mutating func delayAfterFailure(at now: ContinuousClock.Instant) -> Duration? {
        guard canAttempt(at: now) else { return nil }
        let delay = [Duration.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15)][min(failures, 4)]
        failures += 1
        return min(delay, now.duration(to: deadline))
    }

    /// Caller cancels its pending sleep, then checks canAttempt before connecting.
    func immediateDelay(at now: ContinuousClock.Instant) -> Duration? { canAttempt(at: now) ? .zero : nil }
}
