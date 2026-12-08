import CryptoKit
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeGitIndexJournalTests: XCTestCase {
    typealias J = NativeGitIndexJournal
    typealias R = NativeGitIndexJournalRecord
    enum Injected: Error { case stop }

    func testDurablePreparedCommitRoundTripAndNextAttempt() throws {
        let h = try Harness(); defer { h.remove() }
        let journal = try h.journal(); defer { journal.closeAfterDrain() }
        try journal.allocate(original: nil, candidate: h.bytes) {}
        let lock = try h.lock(); defer { _ = lock.closeAfterDrain() }
        let prepared = try lock.prepare(candidate: h.bytes) {}
        let handle = try journal.prepare(lock: prepared, verifiedBlob: nil) {}
        XCTAssertEqual(try h.graph(journal).state, .preparedUnknown)
        let receipt = try lock.publish(originalAbsent: true)
        try lock.synchronizePublishedNamespace()
        try journal.recordCommitted(handle, publication: receipt, namespaceSynchronized: true) {}
        XCTAssertEqual(try h.graph(journal).state, .committed(namespaceSynchronized: true))
        XCTAssertEqual(try Data(contentsOf: h.attempt(journal).appendingPathComponent("candidate.index")), h.bytes)
        XCTAssertEqual(try Data(contentsOf: h.git.appendingPathComponent("index")), h.bytes)
        journal.closeAfterDrain(); _ = lock.closeAfterDrain()
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
        let next = try h.journal(); defer { next.closeAfterDrain() }
        try next.allocate(original: nil, candidate: h.bytes) {}
        XCTAssertEqual(next.phase, .allocated)
    }

    func testKnownBusyOrCancelledBeforePreparationCanAbortAndRetry() throws {
        for busy in [false, true] {
            let h = try Harness(); defer { h.remove() }
            let first = try h.journal(); defer { first.closeAfterDrain() }
            try first.allocate(original: nil, candidate: h.bytes) {}
            let foreign = h.git.appendingPathComponent("index.lock")
            if busy {
                try Data("other writer".utf8).write(to: foreign)
                XCTAssertThrowsError(try h.lock())
            } else {
                // Simulated caller cancellation before any lock acquisition;
                // cleanup journaling uses its own drain lifetime.
                XCTAssertThrowsError(try { () throws -> Void in throw CancellationError() }())
            }
            try first.recordAbortedBeforePreparation {}
            XCTAssertEqual(try h.graph(first).state, .aborted)
            let encoded = try Data(contentsOf: h.attempt(first).appendingPathComponent("aborted.bin"))
            guard case .aborted(let record) = try NativeGitIndexJournalCodec.decode(encoded) else { return XCTFail("Expected abort") }
            XCTAssertNil(record.preparedSHA256)
            if busy { XCTAssertEqual(try Data(contentsOf: foreign), Data("other writer".utf8)) }
            first.closeAfterDrain()
            let next = try h.journal(); defer { next.closeAfterDrain() }
            try next.allocate(original: nil, candidate: h.bytes) {}
        }
    }

    func testForeignRepositoryLockAndPublicationCannotBindToJournal() throws {
        let h = try Harness(), other = try Harness(); defer { h.remove(); other.remove() }
        let journal = try h.journal(); defer { journal.closeAfterDrain() }
        try journal.allocate(original: nil, candidate: h.bytes) {}
        let foreign = try other.lock(); defer { _ = foreign.closeAfterDrain() }
        let foreignPrepared = try foreign.prepare(candidate: other.bytes) {}
        XCTAssertThrowsError(try journal.prepare(lock: foreignPrepared, verifiedBlob: nil) {}) {
            XCTAssertEqual($0 as? J.Failure, .changed)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.attempt(journal).appendingPathComponent("prepared.bin").path))
        let intendedJournal = try other.journal(); defer { intendedJournal.closeAfterDrain() }
        try intendedJournal.allocate(original: nil, candidate: other.bytes) {}
        let handle = try intendedJournal.prepare(lock: foreignPrepared, verifiedBlob: nil) {}
        let wrongLock = try h.lock(); defer { _ = wrongLock.closeAfterDrain() }
        _ = try wrongLock.prepare(candidate: h.bytes) {}
        let wrongReceipt = try wrongLock.publish(originalAbsent: true)
        XCTAssertThrowsError(try intendedJournal.recordCommitted(handle, publication: wrongReceipt, namespaceSynchronized: false) {})
        XCTAssertEqual(intendedJournal.phase, .failed)
        XCTAssertEqual(try other.graph(intendedJournal).state, .preparedUnknown)
    }

    func testLatePreparedRecordReplacementOrTruncationCannotReturnHandle() throws {
        for replace in [false, true] {
            let h = try Harness(); defer { h.remove() }
            var attempt: URL?
            let journal = try h.journal { boundary in
                guard boundary == .fullSynced("prepared.bin"), let attempt else { return }
                let target = attempt.appendingPathComponent("prepared.bin")
                if replace {
                    try FileManager.default.moveItem(at: target, to: h.base.appendingPathComponent("held-record"))
                    try Data("replacement".utf8).write(to: target)
                    XCTAssertEqual(chmod(target.path, 0o600), 0)
                } else { XCTAssertEqual(truncate(target.path, 0), 0) }
            }
            defer { journal.closeAfterDrain() }
            attempt = h.attempt(journal)
            try journal.allocate(original: nil, candidate: h.bytes) {}
            let lock = try h.lock(); defer { _ = lock.closeAfterDrain() }
            let prepared = try lock.prepare(candidate: h.bytes) {}
            XCTAssertThrowsError(try journal.prepare(lock: prepared, verifiedBlob: nil) {})
            XCTAssertEqual(journal.phase, .failed)
            XCTAssertThrowsError(try journal.recordAbortedBeforePreparation {})
            XCTAssertThrowsError(try h.graph(journal))
        }
    }

    func testSecondProcessCannotTakeGateUntilOwnerCloses() throws {
        let h = try Harness(); defer { h.remove() }
        let journal = try h.journal(); defer { journal.closeAfterDrain() }
        try journal.allocate(original: nil, candidate: h.bytes) {}
        func probe() throws -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.environment = ["PATH": "/usr/bin:/bin"]
            process.arguments = ["-I", "-c", """
                import os, fcntl, sys
                fd = os.open(sys.argv[1], os.O_RDWR | os.O_NOFOLLOW)
                try:
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    sys.exit(23)
                finally:
                    os.close(fd)
                """, h.storage.appendingPathComponent(".writer.lock").path]
            let done = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in done.signal() }
            try process.run()
            guard done.wait(timeout: .now() + 10) == .success else {
                process.terminate(); throw Injected.stop
            }
            return process.terminationStatus
        }
        XCTAssertEqual(try probe(), 23)
        journal.closeAfterDrain()
        XCTAssertEqual(try probe(), 0)
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testRetainedAttemptAndLogicalByteQuotaRefuseWithoutEviction() throws {
        for byteQuota in [false, true] {
            let h = try Harness(); defer { h.remove() }
            try FileManager.default.createDirectory(at: h.storage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let seed = try h.journal().intent
            let file = h.git.appendingPathComponent("index")
            try h.bytes.write(to: file)
            let fd = open(file.path, O_RDONLY); defer { _ = close(fd) }
            let fileIdentity = try ProjectDescriptorIdentity.read(fd).fileIdentity.bytes
            let count = byteQuota ? 4 : J.maximumAttempts
            for _ in 0..<count {
                let id = UUID(), payload = R.Payload(byteCount: byteQuota ? GitIndexValidation.maximumBytes : h.bytes.count,
                    sha256: seed.candidate.sha256)
                let intent = R.Intent(operationID: id, generation: seed.generation, profileID: seed.profileID,
                    projectID: seed.projectID, rootIdentity: seed.rootIdentity, gitIdentity: seed.gitIdentity,
                    action: .unstage, rawPath: seed.rawPath, capturedHead: nil,
                    original: byteQuota ? .init(identity: fileIdentity, payload: payload) : nil,
                    candidate: payload, plannedBlob: nil)
                let directory = h.storage.appendingPathComponent(id.uuidString.lowercased())
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                let wire = try NativeGitIndexJournalCodec.encode(.intent(intent))
                let abort = try NativeGitIndexJournalCodec.encode(.aborted(.init(operationID: id,
                    intentSHA256: NativeGitIndexJournalCodec.digest(wire), preparedSHA256: nil, cleanupCompleted: true)))
                for (name, data) in [("intent.bin", wire), ("aborted.bin", abort)] {
                    let url = directory.appendingPathComponent(name)
                    try data.write(to: url); XCTAssertEqual(chmod(url.path, 0o600), 0)
                }
            }
            let journal = try h.journal(); defer { journal.closeAfterDrain() }
            XCTAssertThrowsError(try journal.allocate(original: nil, candidate: h.bytes) {}) {
                XCTAssertEqual($0 as? J.Failure, .quota)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: h.attempt(journal).path))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: h.storage.path).count, count + 1)
        }
    }

    func testOriginalBackupAndDataSliceAreExactAndPrivate() throws {
        let h = try Harness(); defer { h.remove() }
        let old = h.git.appendingPathComponent("index")
        try h.bytes.write(to: old)
        let fd = open(old.path, O_RDONLY); defer { _ = close(fd) }
        let original = R.Original(identity: try ProjectDescriptorIdentity.read(fd).fileIdentity.bytes,
            payload: .init(byteCount: h.bytes.count, sha256: NativeGitIndexJournalCodec.digest(h.bytes)))
        let journal = try h.journal(original: original); defer { journal.closeAfterDrain() }
        var prefixed = Data([1,2,3]); prefixed.append(h.bytes)
        try journal.allocate(original: prefixed.dropFirst(3), candidate: prefixed.dropFirst(3)) {}
        for name in ["intent.bin", "original.index", "candidate.index"] {
            let url = h.attempt(journal).appendingPathComponent(name)
            var info = stat(); XCTAssertEqual(lstat(url.path, &info), 0)
            XCTAssertEqual(info.st_mode & 0o7777, 0o600)
            if name.hasSuffix(".index") { XCTAssertEqual(try Data(contentsOf: url), h.bytes) }
        }
        var info = stat(); XCTAssertEqual(lstat(h.attempt(journal).path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o7777, 0o700)
    }

    func testWriterGateIsExclusiveUntilActualOwnerCloseAndEvidenceSurvives() throws {
        let h = try Harness(); defer { h.remove() }
        let first = try h.journal(); defer { first.closeAfterDrain() }
        try first.allocate(original: nil, candidate: h.bytes) {}
        let second = try h.journal(); defer { second.closeAfterDrain() }
        XCTAssertThrowsError(try second.allocate(original: nil, candidate: h.bytes) {}) {
            XCTAssertEqual($0 as? J.Failure, .busy)
        }
        second.closeAfterDrain(); first.closeAfterDrain()
        let third = try h.journal(); defer { third.closeAfterDrain() }
        XCTAssertThrowsError(try third.allocate(original: nil, candidate: h.bytes) {}) {
            XCTAssertEqual($0 as? J.Failure, .recoveryRequired)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: h.attempt(first).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: h.storage.appendingPathComponent(".writer.lock").path))
    }

    func testFailureAtEveryAllocationBoundaryRetainsEvidenceAndReleasesDescriptorsOnDrain() throws {
        let boundaries: [J.Boundary] = [.directoryCreated, .fileCreated("intent.bin"), .fileWritten("intent.bin"),
            .fileSynced("intent.bin"), .directorySynced("intent.bin"), .fullSynced("intent.bin"),
            .fileCreated("candidate.index"), .fileWritten("candidate.index"), .fullSynced("candidate.index")]
        for boundary in boundaries {
            let h = try Harness(); defer { h.remove() }
            let journal = try h.journal { if $0 == boundary { throw Injected.stop } }
            XCTAssertThrowsError(try journal.allocate(original: nil, candidate: h.bytes) {})
            XCTAssertEqual(journal.phase, .failed)
            XCTAssertThrowsError(try journal.recordAbortedBeforePreparation {})
            XCTAssertGreaterThan(h.budget.snapshot().reservations, 0)
            XCTAssertTrue(FileManager.default.fileExists(atPath: h.attempt(journal).path))
            journal.closeAfterDrain(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
            let next = try h.journal(); defer { next.closeAfterDrain() }
            XCTAssertThrowsError(try next.allocate(original: nil, candidate: h.bytes) {})
        }
    }

    func testPreparedFailureNeverReturnsPermitAndCannotRetry() throws {
        let h = try Harness(); defer { h.remove() }
        let journal = try h.journal { if $0 == .fullSynced("prepared.bin") { throw Injected.stop } }
        defer { journal.closeAfterDrain() }
        try journal.allocate(original: nil, candidate: h.bytes) {}
        let lock = try h.lock(); defer { _ = lock.closeAfterDrain() }
        let prepared = try lock.prepare(candidate: h.bytes) {}
        XCTAssertThrowsError(try journal.prepare(lock: prepared, verifiedBlob: nil) {})
        XCTAssertEqual(journal.phase, .failed)
        XCTAssertEqual(try h.graph(journal).state, .preparedUnknown)
        XCTAssertThrowsError(try journal.prepare(lock: prepared, verifiedBlob: nil) {})
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.git.appendingPathComponent("index").path))
    }

    func testPostRenameJournalFailurePreservesActualPublishedReceipt() throws {
        let h = try Harness(); defer { h.remove() }
        let journal = try h.journal { if $0 == .fileCreated("committed.bin") { throw Injected.stop } }
        defer { journal.closeAfterDrain() }
        try journal.allocate(original: nil, candidate: h.bytes) {}
        let lock = try h.lock(); defer { _ = lock.closeAfterDrain() }
        let prepared = try lock.prepare(candidate: h.bytes) {}
        let handle = try journal.prepare(lock: prepared, verifiedBlob: nil) {}
        let receipt = try lock.publish(originalAbsent: true)
        XCTAssertThrowsError(try journal.recordCommitted(handle, publication: receipt, namespaceSynchronized: false) {})
        XCTAssertEqual(lock.phase, .committed)
        XCTAssertEqual(receipt.candidate, prepared)
        XCTAssertEqual(try Data(contentsOf: h.git.appendingPathComponent("index")), h.bytes)
        XCTAssertThrowsError(try h.graph(journal))
        XCTAssertThrowsError(try journal.recordAborted(handle) {})
    }

    func testPreparedBackupTamperingAndReplacedAttemptRefuseWithoutFollowingSymlink() throws {
        for replacement in [false, true] {
            let h = try Harness(); defer { h.remove() }
            let journal = try h.journal(); defer { journal.closeAfterDrain() }
            try journal.allocate(original: nil, candidate: h.bytes) {}
            if replacement {
                let owned = h.attempt(journal), retained = h.base.appendingPathComponent("retained")
                try FileManager.default.moveItem(at: owned, to: retained)
                try FileManager.default.createSymbolicLink(at: owned, withDestinationURL: h.git)
            } else {
                let url = h.attempt(journal).appendingPathComponent("candidate.index")
                try Data(repeating: 1, count: h.bytes.count).write(to: url)
            }
            let lock = try h.lock(); defer { _ = lock.closeAfterDrain() }
            let prepared = try lock.prepare(candidate: h.bytes) {}
            XCTAssertThrowsError(try journal.prepare(lock: prepared, verifiedBlob: nil) {})
            XCTAssertFalse(FileManager.default.fileExists(atPath: h.git.appendingPathComponent("prepared.bin").path))
        }
    }

    func testUnsafeGateEntriesAreUntouched() throws {
        for kind in 0..<3 {
            let h = try Harness(); defer { h.remove() }
            try FileManager.default.createDirectory(at: h.storage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let gate = h.storage.appendingPathComponent(".writer.lock")
            if kind == 0 { try FileManager.default.createSymbolicLink(at: gate, withDestinationURL: h.git) }
            if kind == 1 { XCTAssertEqual(mkfifo(gate.path, 0o600), 0) }
            if kind == 2 { try Data("foreign".utf8).write(to: gate); XCTAssertEqual(chmod(gate.path, 0o600), 0) }
            let journal = try h.journal(); defer { journal.closeAfterDrain() }
            XCTAssertThrowsError(try journal.allocate(original: nil, candidate: h.bytes) {})
            var info = stat(); XCTAssertEqual(lstat(gate.path, &info), 0)
            if kind == 2 { XCTAssertEqual(try Data(contentsOf: gate), Data("foreign".utf8)) }
        }
    }

    func testMismatchedPayloadFailsBeforeCreatingStorage() throws {
        let h = try Harness(); defer { h.remove() }
        let journal = try h.journal(); defer { journal.closeAfterDrain() }
        XCTAssertThrowsError(try journal.allocate(original: nil, candidate: Data(repeating: 8, count: 32)) {})
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.storage.path))
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testAbortedPreparedAttemptPermitsNextOperationButCorruptBackupBlocksIt() throws {
        for corrupt in [false, true] {
            let h = try Harness(); defer { h.remove() }
            let first = try h.journal(); defer { first.closeAfterDrain() }
            try first.allocate(original: nil, candidate: h.bytes) {}
            let lock = try h.lock(); defer { _ = lock.closeAfterDrain() }
            let prepared = try lock.prepare(candidate: h.bytes) {}
            let handle = try first.prepare(lock: prepared, verifiedBlob: nil) {}
            XCTAssertEqual(lock.closeAfterDrain(), .removedOwnedLock)
            try first.recordAborted(handle) {}
            XCTAssertEqual(try h.graph(first).state, .aborted)
            first.closeAfterDrain()
            if corrupt { try Data(repeating: 7, count: 32).write(to: h.attempt(first).appendingPathComponent("candidate.index")) }
            let next = try h.journal(); defer { next.closeAfterDrain() }
            if corrupt { XCTAssertThrowsError(try next.allocate(original: nil, candidate: h.bytes) {}) }
            else { try next.allocate(original: nil, candidate: h.bytes) {} }
        }
    }

    private struct Harness {
        let base: URL, git: URL, storage: URL
        let rootFD: Int32, gitFD: Int32
        let budget = ProjectResourceBudget()
        let bytes: Data
        init() throws {
            base = URL(fileURLWithPath: "/private/tmp/fusion-index-journal-" + UUID().uuidString)
            git = base.appendingPathComponent(".git"); storage = base.appendingPathComponent("recovery")
            try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
            rootFD = open(base.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            gitFD = open(git.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard rootFD >= 0, gitFD >= 0 else { throw Injected.stop }
            var candidate = Data([68,73,82,67,0,0,0,2,0,0,0,0])
            candidate.append(Data(Insecure.SHA1.hash(data: candidate))); bytes = candidate
        }
        func journal(original: R.Original? = nil, checkpoint: @escaping (J.Boundary) throws -> Void = { _ in }) throws -> J {
            let intent = R.Intent(operationID: UUID(), generation: UUID(), profileID: UUID(), projectID: UUID(),
                rootIdentity: try ProjectDescriptorIdentity.read(rootFD).fileIdentity.bytes,
                gitIdentity: try ProjectDescriptorIdentity.read(gitFD).fileIdentity.bytes,
                action: .unstage, rawPath: Data("file.txt".utf8), capturedHead: nil, original: original,
                candidate: .init(byteCount: bytes.count, sha256: NativeGitIndexJournalCodec.digest(bytes)), plannedBlob: nil)
            return try J(intent: intent, rootURL: storage, budget: budget, checkpoint: checkpoint)
        }
        func lock() throws -> NativeGitIndexLock { try .acquire(parent: gitFD, expectedParent: .read(gitFD), budget: budget) }
        func attempt(_ journal: J) -> URL { storage.appendingPathComponent(journal.intent.operationID.uuidString.lowercased()) }
        func graph(_ journal: J) throws -> NativeGitIndexJournalGraph.Inspection {
            var records: [String: Data] = [:]
            for name in try FileManager.default.contentsOfDirectory(atPath: attempt(journal).path) where name.hasSuffix(".bin") {
                records[name] = try Data(contentsOf: attempt(journal).appendingPathComponent(name))
            }
            return try NativeGitIndexJournalGraph.inspect(records: records)
        }
        func remove() { _ = close(gitFD); _ = close(rootFD); try? FileManager.default.removeItem(at: base) }
    }
}
