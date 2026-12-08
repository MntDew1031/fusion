import CryptoKit
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeGitIndexLockTests: XCTestCase {
    func testExistingFileSymlinkAndDirectoryLocksRemainUntouched() throws {
        for kind in 0..<3 {
            let h = try Harness(); defer { h.remove() }
            if kind == 0 { try Data("foreign".utf8).write(to: h.lockURL) }
            if kind == 1 { try FileManager.default.createSymbolicLink(at: h.lockURL, withDestinationURL: h.root) }
            if kind == 2 { try FileManager.default.createDirectory(at: h.lockURL, withIntermediateDirectories: false) }
            let before = try h.fs.lockStatus(parent: h.fd)
            XCTAssertThrowsError(try h.acquire()) { XCTAssertEqual($0 as? NativeGitIndexLockError, .busy) }
            XCTAssertEqual(try h.fs.lockStatus(parent: h.fd), before)
            XCTAssertEqual(h.budget.snapshot().reservations, 0)
        }
    }
    func testPublishAbsentIndexAndPhysicalSyncWithExactIdentityAndPrivateMode() throws {
        let h = try Harness(); defer { h.remove() }
        let lock = try h.acquire(), bytes = candidate(version: 2)
        let prepared = try lock.prepare(candidate: bytes) {}
        XCTAssertEqual(prepared.sha256, Data(SHA256.hash(data: bytes)))
        var info = Darwin.stat(); XCTAssertEqual(lstat(h.lockURL.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
        XCTAssertEqual(try lock.publish(originalAbsent: true).candidate, prepared)
        XCTAssertEqual(lock.phase, .committed)
        try lock.synchronizePublishedNamespace()
        XCTAssertEqual(try Data(contentsOf: h.indexURL), bytes)
        let fd = open(h.indexURL.path, O_RDONLY); defer { _ = close(fd) }
        XCTAssertEqual(try ProjectDescriptorIdentity.read(fd), prepared.identity)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.lockURL.path))
        XCTAssertEqual(lock.closeAfterDrain(), .publicationConsumedLock)
        XCTAssertEqual(lock.closeAfterDrain(), .publicationConsumedLock)
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }
    func testNonzeroIndexDataSlicePreservesExactCandidateBytes() throws {
        let h = try Harness(); defer { h.remove() }
        let expected = candidate(version: 2)
        var prefixed = Data([9, 8, 7]); prefixed.append(expected)
        let sliced = prefixed.dropFirst(3)
        XCTAssertEqual(sliced.startIndex, 3)
        let lock = try h.acquire()
        let prepared = try lock.prepare(candidate: sliced) {}
        XCTAssertEqual(prepared.sha256, Data(SHA256.hash(data: expected)))
        _ = try lock.publish(originalAbsent: true)
        XCTAssertEqual(try Data(contentsOf: h.indexURL), expected)
        XCTAssertEqual(lock.closeAfterDrain(), .publicationConsumedLock)
    }

    func testReplaceExistingIndexAndLaterExternalChangeDoNotEraseCommittedReceipt() throws {
        let h = try Harness(); defer { h.remove() }
        try candidate(version: 2).write(to: h.indexURL)
        let lock = try h.acquire(), bytes = candidate(version: 3)
        _ = try lock.prepare(candidate: bytes) {}; _ = try lock.publish(originalAbsent: false)
        XCTAssertEqual(try Data(contentsOf: h.indexURL), bytes)
        let later = Data("later external state".utf8)
        try later.write(to: h.indexURL, options: .atomic)
        try lock.synchronizePublishedNamespace()
        XCTAssertEqual(lock.phase, .committed)
        XCTAssertEqual(lock.closeAfterDrain(), .publicationConsumedLock)
        XCTAssertEqual(try Data(contentsOf: h.indexURL), later)
    }
    func testAbsentDestinationConflictRefusesOverwriteAndRetainsUncertainty() throws {
        let h = try Harness(); defer { h.remove() }
        let lock = try h.acquire(), bytes = candidate(version: 2)
        _ = try lock.prepare(candidate: bytes) {}
        let external = Data("external".utf8); try external.write(to: h.indexURL)
        XCTAssertThrowsError(try lock.publish(originalAbsent: true))
        XCTAssertEqual(lock.phase, .publicationUnknown)
        XCTAssertEqual(lock.closeAfterDrain(), .retainedForInspection)
        XCTAssertEqual(try Data(contentsOf: h.indexURL), external)
        XCTAssertEqual(try Data(contentsOf: h.lockURL), bytes)
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }
    func testRenameFailureBeforeOrAfterPhysicalRenameIsNeverRetriedOrUndone() throws {
        for after in [false, true] {
            let h = try Harness(); defer { h.remove() }
            h.fs.renameFailure = after ? .after : .before
            let lock = try h.acquire(), bytes = candidate(version: 2)
            _ = try lock.prepare(candidate: bytes) {}
            XCTAssertThrowsError(try lock.publish(originalAbsent: true))
            XCTAssertEqual(lock.phase, .publicationUnknown)
            XCTAssertThrowsError(try lock.publish(originalAbsent: true))
            XCTAssertEqual(h.fs.renames, 1)
            XCTAssertEqual(lock.closeAfterDrain(), .retainedForInspection)
            XCTAssertEqual(try Data(contentsOf: after ? h.indexURL : h.lockURL), bytes)
        }
    }
    func testReplacedLockCannotBePublishedOrRemovedEvenAfterRestoration() throws {
        let h = try Harness(); defer { h.remove() }
        let lock = try h.acquire(), bytes = candidate(version: 2)
        _ = try lock.prepare(candidate: bytes) {}
        let old = h.root.appendingPathComponent("owned-retained")
        try FileManager.default.moveItem(at: h.lockURL, to: old)
        let foreign = Data("foreign".utf8); try foreign.write(to: h.lockURL)
        XCTAssertThrowsError(try lock.publish(originalAbsent: true))
        XCTAssertEqual(lock.phase, .failed)
        XCTAssertEqual(lock.closeAfterDrain(), .retainedForInspection)
        XCTAssertEqual(try Data(contentsOf: h.lockURL), foreign)
        XCTAssertEqual(try Data(contentsOf: old), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.indexURL.path))
    }
    func testRestoredOriginalLockCannotReviveFailedPublicationAdmission() throws {
        let h = try Harness(); defer { h.remove() }
        let lock = try h.acquire(); _ = try lock.prepare(candidate: candidate(version: 2)) {}
        let old = h.root.appendingPathComponent("owned-retained")
        try FileManager.default.moveItem(at: h.lockURL, to: old)
        XCTAssertThrowsError(try lock.publish(originalAbsent: true))
        try FileManager.default.moveItem(at: old, to: h.lockURL)
        XCTAssertThrowsError(try lock.publish(originalAbsent: true))
        XCTAssertEqual(h.fs.renames, 0)
        XCTAssertEqual(lock.closeAfterDrain(), .removedOwnedLock)
    }
    func testShortWritesProgressButZeroWriteFailsAndLeavesOriginalIndexUnchanged() throws {
        for zero in [false, true] {
            let h = try Harness(); defer { h.remove() }
            let original = Data("original index sentinel".utf8); try original.write(to: h.indexURL)
            h.fs.shortWrites = true; h.fs.zeroWrite = zero
            let lock = try h.acquire(), bytes = candidate(version: 2)
            if zero {
                XCTAssertThrowsError(try lock.prepare(candidate: bytes) {})
                XCTAssertThrowsError(try lock.prepare(candidate: bytes) {})
            } else {
                _ = try lock.prepare(candidate: bytes) {}
                XCTAssertGreaterThan(h.fs.writes, 1)
                XCTAssertEqual(try Data(contentsOf: h.lockURL), bytes)
            }
            XCTAssertEqual(lock.closeAfterDrain(), .removedOwnedLock)
            XCTAssertEqual(try Data(contentsOf: h.indexURL), original)
        }
    }
    func testCorruptReadbackAndSyncFailurePreventPublication() throws {
        for corrupt in [false, true] {
            let h = try Harness(); defer { h.remove() }
            h.fs.corruptRead = corrupt; h.fs.failSync = !corrupt
            let lock = try h.acquire()
            XCTAssertThrowsError(try lock.prepare(candidate: candidate(version: 2)) {})
            XCTAssertThrowsError(try lock.publish(originalAbsent: true))
            XCTAssertEqual(h.fs.renames, 0)
            XCTAssertEqual(lock.closeAfterDrain(), .removedOwnedLock)
        }
    }
    func testPostRenameSyncFailureKeepsCommittedStateAndIndex() throws {
        let h = try Harness(); defer { h.remove() }
        let lock = try h.acquire(), bytes = candidate(version: 2)
        _ = try lock.prepare(candidate: bytes) {}; _ = try lock.publish(originalAbsent: true)
        h.fs.failSync = true
        XCTAssertThrowsError(try lock.synchronizePublishedNamespace())
        XCTAssertEqual(lock.phase, .committed)
        XCTAssertEqual(lock.closeAfterDrain(), .publicationConsumedLock)
        XCTAssertEqual(try Data(contentsOf: h.indexURL), bytes)
    }
    func testCancellationAndMalformedCandidateCannotRetryOrPublish() throws {
        for malformed in [false, true] {
            let h = try Harness(); defer { h.remove() }
            let lock = try h.acquire()
            var checks = 0
            XCTAssertThrowsError(try lock.prepare(candidate: malformed ? Data([1]) : candidate(version: 2)) {
                checks += 1; if checks >= 4 { throw CancellationError() }
            })
            XCTAssertThrowsError(try lock.publish(originalAbsent: true))
            XCTAssertThrowsError(try lock.prepare(candidate: candidate(version: 2)) {})
            XCTAssertEqual(lock.closeAfterDrain(), .removedOwnedLock)
            XCTAssertFalse(FileManager.default.fileExists(atPath: h.indexURL.path))
        }
    }
    func testPostCreateMetadataFailureRetainsOwnedResourcesUntilExplicitClose() throws {
        let h = try Harness(); defer { h.remove() }
        let lock = try h.acquire()
        h.fs.denyChildStatus = true
        XCTAssertEqual(h.budget.snapshot().reservations, 1)
        XCTAssertThrowsError(try lock.prepare(candidate: candidate(version: 2)) {})
        XCTAssertEqual(lock.phase, .failed)
        XCTAssertEqual(h.budget.snapshot().reservations, 1)
        XCTAssertGreaterThanOrEqual(fcntl(h.fs.createdFD, F_GETFD), 0)
        XCTAssertEqual(lock.closeAfterDrain(), .retainedForInspection)
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
        XCTAssertEqual(fcntl(h.fs.createdFD, F_GETFD), -1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: h.lockURL.path))
    }
    func testFailedFinalFullFlushDoesNotAdmitPublication() throws {
        let h = try Harness(); defer { h.remove() }
        h.fs.failFullSync = true
        let lock = try h.acquire()
        XCTAssertThrowsError(try lock.prepare(candidate: candidate(version: 2)) {})
        XCTAssertEqual(h.fs.fullSyncs, 1)
        XCTAssertEqual(lock.phase, .failed)
        XCTAssertThrowsError(try lock.publish(originalAbsent: true))
        XCTAssertEqual(h.fs.renames, 0)
        XCTAssertEqual(lock.closeAfterDrain(), .removedOwnedLock)
    }
    func testUnsupportedFilesystemAndWrongParentRefuseBeforeExclusiveCreate() throws {
        let h = try Harness(), other = try Harness(); defer { h.remove(); other.remove() }
        h.fs.unsupportedVolume = true
        XCTAssertThrowsError(try h.acquire())
        h.fs.unsupportedVolume = false
        XCTAssertThrowsError(try NativeGitIndexLock.acquire(parent: h.fd,
            expectedParent: .read(other.fd), budget: h.budget, fileSystem: h.fs))
        XCTAssertEqual(h.fs.creates, 0)
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.lockURL.path))
    }

    func testDroppedOwnerClosesDescriptorButNeverUnlinksWithoutExplicitDrain() throws {
        let h = try Harness(); defer { h.remove() }
        var lock: NativeGitIndexLock? = try h.acquire()
        XCTAssertNotNil(lock); XCTAssertEqual(h.budget.snapshot().reservations, 1)
        lock = nil
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: h.lockURL.path))
    }
    private func candidate(version: UInt8) -> Data {
        var bytes = Data([68,73,82,67,0,0,0,version,0,0,0,0])
        bytes.append(Data(Insecure.SHA1.hash(data: bytes)))
        return bytes
    }
    private struct Harness {
        let root: URL, fd: Int32
        let fs = FS(), budget = ProjectResourceBudget()
        var lockURL: URL { root.appendingPathComponent("index.lock") }
        var indexURL: URL { root.appendingPathComponent("index") }
        init() throws {
            root = URL(fileURLWithPath: "/private/tmp/fusion-native-index-lock-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw NativeGitIndexLockError.io }
        }
        func acquire() throws -> NativeGitIndexLock {
            try .acquire(parent: fd, expectedParent: .read(fd), budget: budget, fileSystem: fs)
        }
        func remove() { _ = close(fd); try? FileManager.default.removeItem(at: root) }
    }
    /// Serial fault seam delegates all non-faulting calls to real APFS syscalls.
    private final class FS: NativeGitIndexLockFileSystem, @unchecked Sendable {
        enum RenameFailure { case before, after }
        let base = NativeGitIndexLockPOSIXFileSystem()
        var renameFailure: RenameFailure?, renames = 0, writes = 0, creates = 0, fullSyncs = 0
        var createdFD: Int32 = -1
        var denyChildStatus = false, failFullSync = false, unsupportedVolume = false
        var shortWrites = false, zeroWrite = false, corruptRead = false, failSync = false
        func create(parent: Int32) throws -> Int32 {
            creates += 1; createdFD = try base.create(parent: parent); return createdFD
        }
        func status(_ fd: Int32) throws -> ProjectContentMetadata {
            if denyChildStatus, fd == createdFD { throw NativeGitIndexLockError.io }
            return try base.status(fd)
        }
        func lockStatus(parent: Int32) throws -> ProjectContentMetadata? { try base.lockStatus(parent: parent) }
        func isLocalAPFS(_ fd: Int32) throws -> Bool { try !unsupportedVolume && base.isLocalAPFS(fd) }
        func write(_ fd: Int32, bytes: Data, offset: Int) throws -> Int {
            writes += 1
            if zeroWrite { return 0 }
            return try base.write(fd, bytes: shortWrites ? Data(bytes.prefix(7)) : bytes, offset: offset)
        }
        func read(_ fd: Int32, count: Int, offset: Int) throws -> Data {
            var bytes = try base.read(fd, count: count, offset: offset)
            if corruptRead, !bytes.isEmpty { bytes[0] ^= 1 }; return bytes
        }
        func syncFile(_ fd: Int32) throws { if failSync { throw NativeGitIndexLockError.io }; try base.syncFile(fd) }
        func syncDirectory(_ fd: Int32) throws { if failSync { throw NativeGitIndexLockError.io }; try base.syncDirectory(fd) }
        func fullSync(_ fd: Int32) throws {
            fullSyncs += 1
            if failSync || failFullSync { throw NativeGitIndexLockError.io }; try base.fullSync(fd)
        }
        func publish(parent: Int32, originalAbsent: Bool) throws {
            renames += 1
            if renameFailure == .before { throw NativeGitIndexLockError.io }
            try base.publish(parent: parent, originalAbsent: originalAbsent)
            if renameFailure == .after { throw NativeGitIndexLockError.io }
        }
        func removeLock(parent: Int32) throws { try base.removeLock(parent: parent) }
        func close(_ fd: Int32) { base.close(fd) }
    }
}
