import Foundation
import FusionCore

/// One immutable native mutation attempt, created before reservation/async work.
/// `isSettled` must be thread-safe and terminal/monotonic: true means pending
/// mint, filesystem workers, original processes and EOF, journal work, and all
/// retained resource cleanup have ended. A task result or process=nil is not
/// settlement. No work may start after true. This protocol grants no authority.
protocol NativeGitRepositoryWriterOwner: AnyObject, Sendable {
    var isSettled: Bool { get }
}

/// In-process coordination only. The caller retains original descriptors and
/// validates repository relationships/authority independently; external writers
/// still require the cooperative Git index.lock protocol. No automatic retries,
/// owner replacement, deinit release, or process/filesystem actions occur here.
final class NativeGitRepositoryWriterRegistry: @unchecked Sendable {
    static let shared = NativeGitRepositoryWriterRegistry()

    enum Failure: Error, Equatable {
        case invalidIdentity, busy, ownerAlreadyReserved, ownerSettled
    }
    enum ReleaseResult: Equatable, Sendable { case released, notSettled, stale }

    struct Key: Hashable, Sendable {
        private let rootIdentity: ProjectFileIdentity
        private let gitIdentity: ProjectFileIdentity
        private let commonIdentity: ProjectFileIdentity?

        init(root: ProjectDescriptorIdentity, gitDirectory: ProjectDescriptorIdentity,
             commonDirectory: ProjectDescriptorIdentity? = nil) throws {
            guard root.isDirectory, gitDirectory.isDirectory,
                  commonDirectory.map({ $0.isDirectory && $0.device == root.device }) ?? true,
                  root.device == gitDirectory.device else { throw Failure.invalidIdentity }
            // These values encode device/inode/generation/type. No path spelling,
            // timestamps, permissions or window identifier enter the key.
            rootIdentity = root.fileIdentity
            gitIdentity = gitDirectory.fileIdentity
            commonIdentity = commonDirectory?.fileIdentity
        }

        fileprivate func conflicts(with other: Self) -> Bool {
            if self == other { return true }
            guard commonIdentity != nil || other.commonIdentity != nil else { return false }
            return (commonIdentity ?? gitIdentity) == (other.commonIdentity ?? other.gitIdentity)
        }
    }

    /// Native-only coordination handle, not Codable or mutation permission.
    /// Copies refer to the same exact entry. Dropping all copies releases nothing.
    struct Reservation: Equatable, Sendable {
        let key: Key
        fileprivate let registryID: UUID
        fileprivate let entryID: UUID
    }

    private struct Entry {
        let reservation: Reservation
        let owner: any NativeGitRepositoryWriterOwner
    }
    private let registryID = UUID()
    private let lock = NSLock()
    private var entries: [Key: Entry] = [:]

    /// Separate instances are for isolated composition/tests. Production native
    /// callers share `shared`; a view/window must not create its own registry.
    init() {}

    /// Snapshot has one handle per actually retained entry, including settled
    /// owners awaiting explicit removal. No callback or owner state is read.
    var reservations: [Reservation] {
        lock.withLock { entries.values.map(\.reservation) }
    }

    func acquire(key: Key, owner: any NativeGitRepositoryWriterOwner) throws -> Reservation {
        // Owner code must never run under the registry lock. If it settles after
        // this check, the retained entry still requires explicit safe release.
        guard !owner.isSettled else { throw Failure.ownerSettled }
        return try lock.withLock {
            guard !entries.keys.contains(where: { key.conflicts(with: $0) }) else { throw Failure.busy }
            guard !entries.values.contains(where: { $0.owner === owner }) else {
                throw Failure.ownerAlreadyReserved
            }
            let reservation = Reservation(key: key, registryID: registryID, entryID: UUID())
            entries[key] = Entry(reservation: reservation, owner: owner)
            return reservation
        }
    }

    @discardableResult
    func release(_ reservation: Reservation) -> ReleaseResult {
        guard reservation.registryID == registryID else { return .stale }
        let captured: Entry? = lock.withLock {
            guard let entry = entries[reservation.key], entry.reservation == reservation else { return nil }
            return entry
        }
        guard let captured else { return .stale }
        // This strong capture also ensures removing the dictionary entry cannot
        // run owner deinit under lock (deinit may reenter native coordination).
        return withExtendedLifetime(captured) {
            guard captured.owner.isSettled else { return .notSettled }
            return lock.withLock {
                guard entries[reservation.key]?.reservation == reservation else { return .stale }
                entries.removeValue(forKey: reservation.key)
                return .released
            }
        }
    }
}
