import Foundation

/// One native commit decision, shared with cancellation. This owns no grant or
/// worker; the surrounding operation retains its claimed lease, journal, lock,
/// registry and workers through actual drain. Lock order is action -> service ->
/// decision. No actor hops, callbacks, hashing, flushes or cleanup run inside it.
final class NativeGitIndexCommitAdmission: @unchecked Sendable {
    enum Failure: Error, Equatable { case cancelled, timedOut, alreadyDecided, unprepared }
    enum State: Equatable, Sendable {
        case ready, cancelled, refused, publicationUnknown
        case committed(NativeGitIndexLock.Published)
    }
    private let action: ProjectRepositoryIndexLiveness
    private let service: ProjectRepositoryIndexLiveness
    private let deadline: ContinuousClock.Instant
    private let decision = NSLock()
    private var value: State = .ready

    init(action: ProjectRepositoryIndexLiveness, service: ProjectRepositoryIndexLiveness,
         deadline: ContinuousClock.Instant) {
        self.action = action; self.service = service; self.deadline = deadline
    }

    var state: State { decision.withLock { value } }

    /// Waits for any already-admitted publication. It never rewrites a committed
    /// or uncertain outcome as cancelled and cannot authorize a retry.
    func cancel() { decision.withLock { if value == .ready { value = .cancelled } } }

    /// Caller completes fresh repository/status/source observations before this
    /// section. NativeGitIndexLock performs bounded parent/lock metadata checks
    /// and one rename here. Namespace sync and terminal journaling happen later;
    /// failure there cannot erase this immediately captured syscall receipt.
    func publish(lock: NativeGitIndexLock, journal: NativeGitIndexJournal,
                 handle: NativeGitIndexJournal.PreparedHandle) throws -> NativeGitIndexLock.Published {
        do {
            return try action.withAdmission {
                try service.withAdmission {
                    try decision.withLock {
                        if value == .cancelled { throw Failure.cancelled }
                        guard value == .ready else { throw Failure.alreadyDecided }
                        guard ContinuousClock.now < deadline else {
                            value = .refused; throw Failure.timedOut
                        }
                        guard let prepared = lock.preparedReceipt else {
                            value = .refused; throw Failure.unprepared
                        }
                        do {
                            try journal.validatePublication(handle, lock: prepared)
                            let published = try lock.publish(originalAbsent: journal.intent.original == nil)
                            value = .committed(published)
                            return published
                        } catch {
                            value = lock.phase == .publicationUnknown ? .publicationUnknown : .refused
                            throw error
                        }
                    }
                }
            }
        } catch {
            // A leaf may reject before the decision lock. Failure is terminal,
            // including if the leaf becomes available again later.
            decision.withLock { if value == .ready { value = .refused } }
            throw error
        }
    }
}
