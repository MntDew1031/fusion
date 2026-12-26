import Foundation

/// The relay takes 48 messages a minute on a link, both directions together, and refuses more for the
/// rest of that minute. Reply text can wait and grow. Lists, approvals, ends and the phone's Stop cannot,
/// so the text leaves them room.
struct NativeDeviceLinkTraffic {
    static let relayLimit = 48
    /// The phone calls this Mac offline when a list has no answer after 8 seconds.
    static let shortMessageRetry: Duration = .seconds(3)

    private var shortMessages: [Int64] = []
    private var lastQueued: Int64?

    /// A message other than reply text is in the queue. Its number is fixed, so it cannot pass a refused
    /// one. The Mac asks the relay again sooner instead, until the relay's minute has surely ended. After
    /// that the phone is away, and its next request starts this anew.
    func shortMessageWaits(now: Int64) -> Bool {
        lastQueued.map { (0..<70_000).contains(now - $0) } ?? false
    }

    mutating func recordShortMessage(at now: Int64) {
        shortMessages.removeAll { now - $0 >= 60_000 }
        shortMessages.append(now)
    }

    mutating func queuedShortMessage(at now: Int64) {
        recordShortMessage(at: now)
        lastQueued = now
    }

    mutating func queueIsEmpty() { lastQueued = nil }

    /// The shortest time between two pieces of text on this link. Room for what the last minute needed
    /// and 6 more stays free, at least 10. At least 12 pieces a minute still leave.
    func replyPause(now: Int64) -> Duration {
        let used = shortMessages.filter { (0..<60_000).contains(now - $0) }.count
        let pieces = max(12, Self.relayLimit - max(10, used + 6))
        return .milliseconds(60_000 / pieces)
    }
}
