import CryptoKit
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeGitIndexCommitAdmissionTests: XCTestCase {
    typealias Gate = NativeGitIndexCommitAdmission

    func testSuccessfulGateBindsExactPreparedJournalAndRetainsReceiptAfterCancel() throws {
        let h = try Harness(); defer { h.remove() }
        let receipt = try h.publish()
        XCTAssertEqual(h.gate.state, .committed(receipt))
        XCTAssertEqual(try Data(contentsOf: h.index), h.bytes)
        h.gate.cancel()
        XCTAssertEqual(h.gate.state, .committed(receipt))
        XCTAssertThrowsError(try h.publish())
        XCTAssertEqual(h.fs.publishes, 1)
        try h.lock.synchronizePublishedNamespace()
        try h.journal.recordCommitted(h.handle, publication: receipt, namespaceSynchronized: true) {}
        XCTAssertEqual(h.journal.phase, .committed)
    }

    func testJournalAbsenceSelectsExclusivePublicationAndPreservesExternalIndex() throws {
        let h = try Harness(); defer { h.remove() }
        let external = Data("external index appeared".utf8)
        try external.write(to: h.index)
        XCTAssertThrowsError(try h.publish())
        XCTAssertEqual(h.gate.state, .publicationUnknown)
        XCTAssertEqual(try Data(contentsOf: h.index), external)
        XCTAssertEqual(h.lock.closeAfterDrain(), .retainedForInspection)
    }

    func testCancellationAndExpiredDeadlineNeverEnterRename() throws {
        for expired in [false, true] {
            let h = try Harness(deadline: expired ? .now.advanced(by: .seconds(-1)) : .now.advanced(by: .seconds(20)))
            defer { h.remove() }
            if !expired { h.gate.cancel() }
            XCTAssertThrowsError(try h.publish()) {
                XCTAssertEqual($0 as? Gate.Failure, expired ? .timedOut : .cancelled)
            }
            XCTAssertEqual(h.fs.publishes, 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: h.index.path))
            XCTAssertEqual(h.lock.closeAfterDrain(), .removedOwnedLock)
            try h.journal.recordAborted(h.handle) {}
            XCTAssertEqual(h.journal.phase, .aborted)
        }
    }

    func testEitherRevokedLeafRejectsAndDecisionCannotBeRetried() throws {
        for action in [true, false] {
            let h = try Harness(); defer { h.remove() }
            (action ? h.action : h.service).invalidateAndWait()
            XCTAssertThrowsError(try h.publish())
            XCTAssertEqual(h.gate.state, .refused)
            h.gate.cancel(); XCTAssertEqual(h.gate.state, .refused)
            XCTAssertThrowsError(try h.publish())
            XCTAssertEqual(h.fs.publishes, 0)
        }
    }

    func testForeignHandleAndUnpreparedLockCannotPublish() throws {
        let h = try Harness(), other = try Harness(); defer { h.remove(); other.remove() }
        XCTAssertThrowsError(try h.gate.publish(lock: h.lock, journal: h.journal, handle: other.handle))
        XCTAssertEqual(h.fs.publishes, 0); XCTAssertEqual(h.gate.state, .refused)
        _ = other.lock.closeAfterDrain()
        let replacement = try NativeGitIndexLock.acquire(parent: other.gitFD, expectedParent: .read(other.gitFD), budget: other.budget)
        defer { _ = replacement.closeAfterDrain() }
        XCTAssertThrowsError(try other.gate.publish(lock: replacement, journal: other.journal, handle: other.handle)) {
            XCTAssertEqual($0 as? Gate.Failure, .unprepared)
        }
        XCTAssertEqual(other.gate.state, .refused)
        XCTAssertFalse(FileManager.default.fileExists(atPath: other.index.path))
    }

    func testUnknownRenameBeforeOrAfterPhysicalPublicationStaysUnknown() throws {
        for after in [false, true] {
            let fs = FS(); fs.renameFailure = after ? .after : .before
            let h = try Harness(fs: fs); defer { h.remove() }
            XCTAssertThrowsError(try h.publish())
            XCTAssertEqual(h.gate.state, .publicationUnknown)
            h.gate.cancel(); XCTAssertEqual(h.gate.state, .publicationUnknown)
            XCTAssertThrowsError(try h.publish()); XCTAssertEqual(fs.publishes, 1)
            XCTAssertEqual(h.lock.closeAfterDrain(), .retainedForInspection)
            let retained = after ? h.index : h.git.appendingPathComponent("index.lock")
            XCTAssertEqual(try Data(contentsOf: retained), h.bytes)
        }
    }

    func testObservedReplacedLockRefusesBeforeRenameAndPreservesForeignEntry() throws {
        let h = try Harness(); defer { h.remove() }
        let name = h.git.appendingPathComponent("index.lock")
        try FileManager.default.moveItem(at: name, to: h.git.appendingPathComponent("held-lock"))
        let foreign = Data("foreign".utf8); try foreign.write(to: name)
        XCTAssertThrowsError(try h.publish())
        XCTAssertEqual(h.gate.state, .refused); XCTAssertEqual(h.fs.publishes, 0)
        XCTAssertEqual(h.lock.closeAfterDrain(), .retainedForInspection)
        XCTAssertEqual(try Data(contentsOf: name), foreign)
    }

    func testCancelAndLeafRevocationJoinAlreadyAdmittedRenameWithoutRewritingCommit() throws {
        for revoke in [false, true] {
            let fs = FS(); fs.blockPublication = true
            let h = try Harness(fs: fs); defer { h.remove() }
            let outcome = Outcome(), published = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                do { outcome.set(.success(try h.publish())) } catch { outcome.set(.failure(error)) }
                published.signal()
            }
            guard fs.entered.wait(timeout: .now() + 5) == .success else {
                fs.release.signal(); XCTFail("Publication did not enter"); return
            }
            let started = DispatchSemaphore(value: 0), drained = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                started.signal()
                if revoke { h.action.invalidateAndWait() } else { h.gate.cancel() }
                drained.signal()
            }
            XCTAssertEqual(started.wait(timeout: .now() + 5), .success)
            XCTAssertEqual(drained.wait(timeout: .now() + .milliseconds(30)), .timedOut)
            fs.release.signal()
            XCTAssertEqual(published.wait(timeout: .now() + 5), .success)
            XCTAssertEqual(drained.wait(timeout: .now() + 5), .success)
            let receipt = try XCTUnwrap(outcome.get()).get()
            XCTAssertEqual(h.gate.state, .committed(receipt))
            XCTAssertEqual(try Data(contentsOf: h.index), h.bytes)
            XCTAssertEqual(fs.publishes, 1)
        }
    }

    private final class Outcome: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<NativeGitIndexLock.Published, Error>?
        func set(_ value: Result<NativeGitIndexLock.Published, Error>) { lock.withLock { result = value } }
        func get() -> Result<NativeGitIndexLock.Published, Error>? { lock.withLock { result } }
    }

    /// Test fixture is accessed serially except through the explicitly gated
    /// publication/leaf race. Cleanup follows joined workers in the normal path.
    private final class Harness: @unchecked Sendable {
        let root: URL, git: URL, index: URL
        let rootFD: Int32, gitFD: Int32
        let budget = ProjectResourceBudget()
        let action = ProjectRepositoryIndexLiveness(), service = ProjectRepositoryIndexLiveness()
        let bytes: Data
        let journal: NativeGitIndexJournal, lock: NativeGitIndexLock
        let handle: NativeGitIndexJournal.PreparedHandle
        let gate: Gate, fs: FS
        init(deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(20)), fs: FS = FS()) throws {
            self.fs = fs
            root = URL(fileURLWithPath: "/private/tmp/fusion-index-admission-" + UUID().uuidString)
            git = root.appendingPathComponent(".git"); index = git.appendingPathComponent("index")
            try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
            rootFD = open(root.path, O_RDONLY | O_DIRECTORY); gitFD = open(git.path, O_RDONLY | O_DIRECTORY)
            guard rootFD >= 0, gitFD >= 0 else { throw NativeGitIndexLockError.io }
            var candidate = Data([68,73,82,67,0,0,0,2,0,0,0,0])
            candidate.append(Data(Insecure.SHA1.hash(data: candidate))); bytes = candidate
            let intent = NativeGitIndexJournalRecord.Intent(operationID: UUID(), generation: UUID(), profileID: UUID(), projectID: UUID(),
                rootIdentity: try ProjectDescriptorIdentity.read(rootFD).fileIdentity.bytes,
                gitIdentity: try ProjectDescriptorIdentity.read(gitFD).fileIdentity.bytes,
                action: .unstage, rawPath: Data("file".utf8), capturedHead: nil, original: nil,
                candidate: .init(byteCount: candidate.count, sha256: Data(SHA256.hash(data: candidate))), plannedBlob: nil)
            journal = try NativeGitIndexJournal(intent: intent, rootURL: root.appendingPathComponent("recovery"), budget: budget)
            try journal.allocate(original: nil, candidate: candidate) {}
            lock = try .acquire(parent: gitFD, expectedParent: .read(gitFD), budget: budget, fileSystem: fs)
            let prepared = try lock.prepare(candidate: candidate) {}
            handle = try journal.prepare(lock: prepared, verifiedBlob: nil) {}
            gate = Gate(action: action, service: service, deadline: deadline)
        }
        func publish() throws -> NativeGitIndexLock.Published {
            try gate.publish(lock: lock, journal: journal, handle: handle)
        }
        func remove() {
            _ = lock.closeAfterDrain(); journal.closeAfterDrain()
            XCTAssertEqual(budget.snapshot().reservations, 0)
            _ = close(gitFD); _ = close(rootFD); try? FileManager.default.removeItem(at: root)
        }
    }

    private final class FS: NativeGitIndexLockFileSystem, @unchecked Sendable {
        enum RenameFailure { case before, after }
        let base = NativeGitIndexLockPOSIXFileSystem()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        var renameFailure: RenameFailure?, blockPublication = false, publishes = 0
        func create(parent: Int32) throws -> Int32 { try base.create(parent: parent) }
        func status(_ fd: Int32) throws -> ProjectContentMetadata { try base.status(fd) }
        func lockStatus(parent: Int32) throws -> ProjectContentMetadata? { try base.lockStatus(parent: parent) }
        func isLocalAPFS(_ fd: Int32) throws -> Bool { try base.isLocalAPFS(fd) }
        func write(_ fd: Int32, bytes: Data, offset: Int) throws -> Int { try base.write(fd, bytes: bytes, offset: offset) }
        func read(_ fd: Int32, count: Int, offset: Int) throws -> Data { try base.read(fd, count: count, offset: offset) }
        func syncFile(_ fd: Int32) throws { try base.syncFile(fd) }
        func syncDirectory(_ fd: Int32) throws { try base.syncDirectory(fd) }
        func fullSync(_ fd: Int32) throws { try base.fullSync(fd) }
        func publish(parent: Int32, originalAbsent: Bool) throws {
            publishes += 1
            if blockPublication {
                entered.signal()
                guard release.wait(timeout: .now() + 10) == .success else { throw NativeGitIndexLockError.io }
            }
            if renameFailure == .before { throw NativeGitIndexLockError.io }
            try base.publish(parent: parent, originalAbsent: originalAbsent)
            if renameFailure == .after { throw NativeGitIndexLockError.io }
        }
        func removeLock(parent: Int32) throws { try base.removeLock(parent: parent) }
        func close(_ fd: Int32) { base.close(fd) }
    }
}
