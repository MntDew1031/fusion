import Foundation

/// Bounded, jittered retry schedule for device-link stream reconnects and transient sends.
///
/// Starts with a sub-second retry (`0.5–1.0 s`) after a connection drop, ramps through
/// `1.0–1.5 s` and `2.0–2.6 s`, and caps at `4.0–5.0 s` — well below the relay's 15-second
/// heartbeat and 65-second stream lease while avoiding thundering-herd retries when offline.
struct NativeDeviceLinkReconnectBackoff: Sendable {
    static let baseSeconds: [Double] = [0.5, 1.0, 2.0, 4.0]
    static let jitterSpanSeconds: [Double] = [0.5, 0.5, 0.6, 1.0]
    static let cleanRolloverBaseSeconds: Double = 0.1
    static let cleanRolloverJitterSeconds: Double = 0.15

    private(set) var attempt: Int = 0
    private let unitRandom: @Sendable () -> Double

    init(unitRandom: @escaping @Sendable () -> Double = { Double.random(in: 0...1) }) {
        self.unitRandom = unitRandom
    }

    mutating func nextDelay() -> Duration {
        let index = min(max(attempt, 0), Self.baseSeconds.count - 1)
        let sample = Self.clampedSample(unitRandom())
        let seconds = Self.baseSeconds[index] + Self.jitterSpanSeconds[index] * sample
        attempt = min(attempt + 1, Self.baseSeconds.count)
        return .milliseconds(Int64((seconds * 1_000).rounded()))
    }

    func cleanRolloverDelay() -> Duration {
        let sample = Self.clampedSample(unitRandom())
        let seconds = Self.cleanRolloverBaseSeconds + Self.cleanRolloverJitterSeconds * sample
        return .milliseconds(Int64((seconds * 1_000).rounded()))
    }

    mutating func reset() {
        attempt = 0
    }

    private static func clampedSample(_ raw: Double) -> Double {
        guard raw.isFinite else { return 0.5 }
        return min(1.0, max(0.0, raw))
    }
}
