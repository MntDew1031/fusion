import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeGitRepositoryWriterRegistryTests: XCTestCase {
    typealias Registry = NativeGitRepositoryWriterRegistry

    func testPrimaryAndLinkedWritersShareTheCommonMetadataReservation() throws {
        let registry = Registry()
        let common = try identity(inode: 2)
        let primary = try Registry.Key(root: identity(inode: 1), gitDirectory: common)
        let linked = try Registry.Key(root: identity(inode: 3), gitDirectory: identity(inode: 4),
                                      commonDirectory: common)
        let sibling = try Registry.Key(root: identity(inode: 5), gitDirectory: identity(inode: 6),
                                       commonDirectory: common)
        let first = Owner()
        let primaryReservation = try registry.acquire(key: primary, owner: first)
        assertFailure(.busy) { try registry.acquire(key: linked, owner: Owner()) }
        first.settle()
        XCTAssertEqual(registry.release(primaryReservation), .released)
        let second = Owner()
        let linkedReservation = try registry.acquire(key: linked, owner: second)
        assertFailure(.busy) { try registry.acquire(key: primary, owner: Owner()) }
        assertFailure(.busy) { try registry.acquire(key: sibling, owner: Owner()) }
        second.settle()
        XCTAssertEqual(registry.release(linkedReservation), .released)
    }

    func testActualDescriptorAliasesAndRenamedRootRemainBusy() throws {
        let fixture = try DirectoryFixture(); defer { fixture.close() }
        let registry = Registry(), owner = Owner()
        let original = try fixture.key()
        let reservation = try registry.acquire(key: original, owner: owner)
        let alias = openat(fixture.rootFD, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(alias, 0); defer { if alias >= 0 { Darwin.close(alias) } }
        let aliasKey = try Registry.Key(root: .read(alias), gitDirectory: .read(fixture.gitFD))
        XCTAssertEqual(original, aliasKey)
        assertFailure(.busy) { try registry.acquire(key: aliasKey, owner: Owner()) }
        assertFailure(.busy) { try registry.acquire(key: original, owner: owner) }
        let renamed = fixture.parent.appendingPathComponent("renamed")
        try FileManager.default.moveItem(at: fixture.root, to: renamed)
        let reopened = open(renamed.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(reopened, 0); defer { if reopened >= 0 { Darwin.close(reopened) } }
        let renamedKey = try Registry.Key(root: .read(reopened), gitDirectory: .read(fixture.gitFD))
        XCTAssertEqual(original, renamedKey)
        assertFailure(.busy) { try registry.acquire(key: renamedKey, owner: Owner()) }
        XCTAssertEqual(registry.release(reservation), .notSettled)
        owner.settle()
        XCTAssertEqual(registry.release(reservation), .released)
        // The registry borrowed identity values, never descriptor ownership.
        XCTAssertNoThrow(try ProjectDescriptorIdentity.read(fixture.rootFD))
        XCTAssertNoThrow(try ProjectDescriptorIdentity.read(fixture.gitFD))
    }

    func testConcurrentContendersHaveExactlyOneReservationAndOneRelease() throws {
        let registry = Registry(), key = try key(), results = Results()
        DispatchQueue.concurrentPerform(iterations: 32) { _ in
            let owner = Owner()
            do { results.add(try registry.acquire(key: key, owner: owner), owner: owner) }
            catch let error as Registry.Failure { results.failed(error) }
            catch { results.unexpected() }
        }
        XCTAssertEqual(results.winners.count, 1)
        XCTAssertEqual(results.failures, Array(repeating: .busy, count: 31))
        XCTAssertEqual(results.unexpectedCount, 0)
        let winner = try XCTUnwrap(results.winners.first)
        XCTAssertEqual(registry.reservations, [winner.0])
        winner.1.settle()
        DispatchQueue.concurrentPerform(iterations: 32) { _ in
            results.released(registry.release(winner.0))
        }
        XCTAssertEqual(results.releases.filter { $0 == .released }.count, 1)
        XCTAssertEqual(results.releases.filter { $0 == .stale }.count, 31)
        XCTAssertTrue(registry.reservations.isEmpty)
    }

    func testBothDirectoryIdentityComponentsIncludeDeviceInodeAndGeneration() throws {
        let registry = Registry()
        let identities: [(UInt64, UInt32, UInt64, UInt32, Int32)] = [
            (1, 0, 2, 0, 1), (3, 0, 2, 0, 1), (1, 1, 2, 0, 1),
            (1, 0, 3, 0, 1), (1, 0, 2, 1, 1), (1, 0, 2, 0, 2)
        ]
        var owned: [(Registry.Reservation, Owner)] = []
        for (rootInode, rootGeneration, gitInode, gitGeneration, device) in identities {
            let value = try Registry.Key(
                root: identity(inode: rootInode, generation: rootGeneration, device: device),
                gitDirectory: identity(inode: gitInode, generation: gitGeneration, device: device))
            let owner = Owner()
            owned.append((try registry.acquire(key: value, owner: owner), owner))
        }
        XCTAssertEqual(Set(registry.reservations.map(\.key)).count, identities.count)
        for (reservation, owner) in owned { owner.settle(); XCTAssertEqual(registry.release(reservation), .released) }
    }

    func testNonDirectoryAndDifferentDeviceIdentitiesAreRejected() throws {
        for type in [mode_t(S_IFREG), mode_t(S_IFLNK), mode_t(S_IFIFO), mode_t(0)] {
            assertFailure(.invalidIdentity) {
                try Registry.Key(root: identity(inode: 1, type: type), gitDirectory: identity(inode: 2))
            }
            assertFailure(.invalidIdentity) {
                try Registry.Key(root: identity(inode: 1), gitDirectory: identity(inode: 2, type: type))
            }
        }
        assertFailure(.invalidIdentity) {
            try Registry.Key(root: identity(inode: 1, device: 1), gitDirectory: identity(inode: 2, device: 2))
        }
    }

    func testDiscardedTokenAndExternalOwnerRemainRetainedUntilSettledRelease() throws {
        let registry = Registry(), key = try key()
        weak var retained: Owner?
        func reserveWithoutKeepingToken() throws {
            let owner = Owner(); retained = owner
            _ = try registry.acquire(key: key, owner: owner)
        }
        try reserveWithoutKeepingToken()
        XCTAssertNotNil(retained)
        let recovered = try XCTUnwrap(registry.reservations.first)
        XCTAssertEqual(registry.release(recovered), .notSettled)
        XCTAssertNotNil(retained)
        retained?.settle()
        XCTAssertEqual(registry.release(recovered), .released)
        XCTAssertNil(retained)
    }

    func testPendingPhasesCannotReleaseAndTerminalOwnerCannotBeReused() throws {
        // This models the protocol obligation, not actual process/journal work.
        let registry = Registry(), owner = Owner(), key = try key()
        let reservation = try registry.acquire(key: key, owner: owner)
        for phase in ["pending mint", "filesystem", "process and EOF", "journal", "resource cleanup"] {
            XCTAssertEqual(registry.release(reservation), .notSettled, phase)
            XCTAssertEqual(registry.reservations, [reservation])
        }
        assertFailure(.ownerAlreadyReserved) { try registry.acquire(key: self.key(root: 3), owner: owner) }
        owner.settle()
        XCTAssertEqual(registry.release(reservation), .released)
        assertFailure(.ownerSettled) { try registry.acquire(key: key, owner: owner) }
    }

    func testCopiedStaleAndForeignHandlesCannotReleaseReplacement() throws {
        let registry = Registry(), foreign = Registry(), key = try key(), owner = Owner()
        let reservation = try registry.acquire(key: key, owner: owner), copy = reservation
        XCTAssertEqual(registry.release(copy), .notSettled)
        let foreignOwner = Owner(), foreignToken = try foreign.acquire(key: key, owner: foreignOwner)
        XCTAssertEqual(foreign.release(copy), .stale)
        XCTAssertEqual(registry.release(foreignToken), .stale)
        XCTAssertEqual(foreign.reservations, [foreignToken])
        foreignOwner.settle(); XCTAssertEqual(foreign.release(foreignToken), .released)
        owner.settle()
        XCTAssertEqual(registry.release(copy), .released)
        let nextOwner = Owner(), next = try registry.acquire(key: key, owner: nextOwner)
        XCTAssertNotEqual(next, copy)
        XCTAssertEqual(registry.release(reservation), .stale)
        XCTAssertEqual(registry.reservations, [next])
        nextOwner.settle(); XCTAssertEqual(registry.release(next), .released)
    }

    func testLateSettlementCheckCannotRemoveReplacement() throws {
        let registry = Registry(), key = try key(), owner = Owner(), results = Results()
        let original = try registry.acquire(key: key, owner: owner)
        owner.settle()
        let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        defer { resume.signal() }
        owner.checkOnce {
            entered.signal()
            _ = resume.wait(timeout: .now() + 3)
        }
        let complete = expectation(description: "late release returns")
        DispatchQueue.global().async {
            results.released(registry.release(original)); complete.fulfill()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(registry.release(original), .released)
        let replacementOwner = Owner(), replacement = try registry.acquire(key: key, owner: replacementOwner)
        resume.signal()
        wait(for: [complete], timeout: 3)
        XCTAssertEqual(results.releases, [.stale])
        XCTAssertEqual(registry.reservations, [replacement])
        replacementOwner.settle(); XCTAssertEqual(registry.release(replacement), .released)
    }

    func testOwnerCallbacksAndDeinitCanReenterRegistry() throws {
        let registry = Registry(), key = try key(), owner = Owner()
        let acquireCallback = expectation(description: "acquisition settlement outside lock")
        owner.checkOnce { _ = registry.reservations; acquireCallback.fulfill() }
        let result = Results(), acquired = expectation(description: "acquired")
        DispatchQueue.global().async {
            do { result.add(try registry.acquire(key: key, owner: owner), owner: owner) }
            catch { result.unexpected() }
            acquired.fulfill()
        }
        wait(for: [acquireCallback, acquired], timeout: 3)
        let reservation = try XCTUnwrap(result.winners.first?.0)
        owner.settle()
        let releaseCallback = expectation(description: "release settlement outside lock")
        owner.checkOnce { _ = registry.reservations; releaseCallback.fulfill() }
        let released = expectation(description: "released")
        DispatchQueue.global().async { result.released(registry.release(reservation)); released.fulfill() }
        wait(for: [releaseCallback, released], timeout: 3)
        XCTAssertEqual(result.releases, [.released])

        let deinitialized = expectation(description: "deinit outside lock")
        func reserveDeinitializingOwner() throws -> Registry.Reservation {
            let value = Owner(onDeinit: { _ = registry.reservations; deinitialized.fulfill() })
            let token = try registry.acquire(key: key, owner: value)
            value.settle()
            return token
        }
        let deinitToken = try reserveDeinitializingOwner()
        let deinitRelease = expectation(description: "deinit release completes")
        DispatchQueue.global().async {
            _ = registry.release(deinitToken); deinitRelease.fulfill()
        }
        wait(for: [deinitialized, deinitRelease], timeout: 3)
    }

    private func identity(inode: UInt64, generation: UInt32 = 0, device: Int32 = 1,
                          type: mode_t = mode_t(S_IFDIR)) throws -> ProjectDescriptorIdentity {
        var metadata = Darwin.stat()
        metadata.st_ino = ino_t(inode); metadata.st_gen = generation
        metadata.st_dev = device; metadata.st_mode = type | 0o700
        return try ProjectDescriptorIdentity(metadata: metadata)
    }
    private func key(root: UInt64 = 1) throws -> Registry.Key {
        try Registry.Key(root: identity(inode: root), gitDirectory: identity(inode: 2))
    }
    private func assertFailure<T>(_ expected: Registry.Failure, file: StaticString = #filePath,
                                  line: UInt = #line, _ body: () throws -> T) {
        XCTAssertThrowsError(try body(), file: file, line: line) { error in
            XCTAssertEqual(error as? Registry.Failure, expected, file: file, line: line)
        }
    }

    private final class Owner: NativeGitRepositoryWriterOwner, @unchecked Sendable {
        private let lock = NSLock()
        private var settled = false
        private var nextCheck: (@Sendable () -> Void)?
        private let onDeinit: (@Sendable () -> Void)?
        init(onDeinit: (@Sendable () -> Void)? = nil) { self.onDeinit = onDeinit }
        var isSettled: Bool {
            let callback = lock.withLock { let next = nextCheck; nextCheck = nil; return next }
            callback?()
            return lock.withLock { settled }
        }
        func settle() { lock.withLock { settled = true } }
        func checkOnce(_ callback: @escaping @Sendable () -> Void) { lock.withLock { nextCheck = callback } }
        deinit { onDeinit?() }
    }
    private final class Results: @unchecked Sendable {
        private let lock = NSLock()
        private var won: [(Registry.Reservation, Owner)] = []
        private var errors: [Registry.Failure] = []
        private var releaseResults: [Registry.ReleaseResult] = []
        private var unknown = 0
        var winners: [(Registry.Reservation, Owner)] { lock.withLock { won } }
        var failures: [Registry.Failure] { lock.withLock { errors } }
        var releases: [Registry.ReleaseResult] { lock.withLock { releaseResults } }
        var unexpectedCount: Int { lock.withLock { unknown } }
        func add(_ token: Registry.Reservation, owner: Owner) { lock.withLock { won.append((token, owner)) } }
        func failed(_ error: Registry.Failure) { lock.withLock { errors.append(error) } }
        func released(_ result: Registry.ReleaseResult) { lock.withLock { releaseResults.append(result) } }
        func unexpected() { lock.withLock { unknown += 1 } }
    }
    private final class DirectoryFixture {
        let parent: URL, root: URL
        let rootFD: Int32, gitFD: Int32
        init() throws {
            parent = URL(fileURLWithPath: "/private/tmp/fusion-git-writer-registry-" + UUID().uuidString)
            root = parent.appendingPathComponent("repository")
            try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
            rootFD = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            gitFD = open(root.appendingPathComponent(".git").path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            if rootFD < 0 || gitFD < 0 {
                if rootFD >= 0 { Darwin.close(rootFD) }; if gitFD >= 0 { Darwin.close(gitFD) }
                try? FileManager.default.removeItem(at: parent)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
        func key() throws -> Registry.Key { try .init(root: .read(rootFD), gitDirectory: .read(gitFD)) }
        func close() { Darwin.close(gitFD); Darwin.close(rootFD); try? FileManager.default.removeItem(at: parent) }
    }
}
