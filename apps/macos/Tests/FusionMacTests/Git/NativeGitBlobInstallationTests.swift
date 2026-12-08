import CryptoKit
import Darwin
import Foundation
import FusionCore
import XCTest
import zlib
@testable import FusionMac

final class NativeGitBlobInstallationTests: XCTestCase {
    typealias Installer = NativeGitBlobInstallation

    func testInstallsExactEmptyAndBinaryBlobsAndLeavesIndexUntouched() throws {
        for content in [Data(), Data([0, 255, 13, 10, 27, 128])] {
            let h = try Harness(content: content); defer { h.remove() }
            let owner = try h.owner(), result = try h.install(owner)
            XCTAssertEqual(result.disposition, .installedNew)
            XCTAssertEqual(result.verification.gitSHA1, h.oid)
            XCTAssertEqual(try Data(contentsOf: h.objectURL), h.compressed)
            XCTAssertEqual(try Data(contentsOf: h.indexURL), h.indexSentinel)
            XCTAssertEqual(try h.fs.metadata(at: h.objectName, in: h.fanoutFD()).identity, result.identity)
            var info = stat(); XCTAssertEqual(lstat(h.objectURL.path, &info), 0)
            XCTAssertEqual(info.st_mode & 0o777, 0o444)
            XCTAssertTrue(owner.createdFanout); XCTAssertTrue(owner.namespaceSynchronized)
        try owner.revalidateInstalledObject(capturedBytes: h.content)
            XCTAssertEqual(owner.phase, .installed)
            try owner.revalidateInstalledObject(capturedBytes: h.content)
            XCTAssertEqual(owner.closeAfterDrain(), .noTemporary)
            XCTAssertEqual(owner.receipt, result)
            XCTAssertEqual(h.budget.snapshot().reservations, 0)
            XCTAssertEqual(fcntl(h.objectsFD, F_GETFD), FD_CLOEXEC)
        }
    }

    func testExistingValidBlobWithDifferentCompressionIsReusedWithoutReplacement() throws {
        let h = try Harness(content: Data(repeating: 65, count: 10_000)); defer { h.remove() }
        let alternative = try Self.compress(h.content, level: Z_NO_COMPRESSION)
        XCTAssertNotEqual(alternative, h.compressed)
        try h.putObject(alternative)
        let before = try h.objectMetadata()
        let owner = try h.owner(), result = try h.install(owner)
        XCTAssertEqual(result.disposition, .reusedExisting)
        XCTAssertEqual(result.identity, before.identity)
        XCTAssertEqual(result.verification.compressedSHA256, Data(SHA256.hash(data: alternative)))
        XCTAssertEqual(try Data(contentsOf: h.objectURL), alternative)
        XCTAssertEqual(h.fs.tempCreates, 0); XCTAssertEqual(h.fs.publishes, 0)
        XCTAssertTrue(owner.namespaceSynchronized)
        XCTAssertEqual(owner.closeAfterDrain(), .noTemporary)
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testCorruptWrongTypeTrailingAndOversizedExistingObjectsAreNeverOverwritten() throws {
        let h = try Harness(); defer { h.remove() }
        let badObjects = [Data([1, 2]), try Self.compressRaw(Data("tree 3\0abc".utf8)),
                          h.compressed + Data([0]), Data(repeating: 0, count: NativeGitLooseBlobVerification.maximumCompressedBytes + 1)]
        for bytes in badObjects {
            try h.putObject(bytes)
            let owner = try h.owner()
            XCTAssertThrowsError(try h.install(owner))
            XCTAssertEqual(owner.phase, .failed); XCTAssertNil(owner.receipt)
            XCTAssertEqual(try Data(contentsOf: h.objectURL), bytes)
            XCTAssertEqual(owner.closeAfterDrain(), .noTemporary)
        }
        XCTAssertEqual(h.fs.publishes, 0); XCTAssertEqual(h.fs.tempCreates, 0)
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testFanoutSymlinkAndNonregularObjectLeavesRefuse() throws {
        for kind in 0..<4 {
            let h = try Harness(); defer { h.remove() }
            if kind == 0 {
                try FileManager.default.createSymbolicLink(at: h.fanoutURL, withDestinationURL: h.outside)
            } else {
                try FileManager.default.createDirectory(at: h.fanoutURL, withIntermediateDirectories: false)
                if kind == 1 { try FileManager.default.createSymbolicLink(at: h.objectURL, withDestinationURL: h.outside) }
                if kind == 2 { XCTAssertEqual(mkfifo(h.objectURL.path, 0o600), 0) }
                if kind == 3 { try FileManager.default.createDirectory(at: h.objectURL, withIntermediateDirectories: false) }
            }
            let owner = try h.owner()
            XCTAssertThrowsError(try h.install(owner))
            XCTAssertNil(owner.receipt)
            _ = owner.closeAfterDrain()
            XCTAssertEqual(h.fs.tempCreates, 0); XCTAssertEqual(h.fs.publishes, 0)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: h.outside.path), [])
            XCTAssertEqual(h.budget.snapshot().reservations, 0)
        }
    }

    func testNoReplaceCollisionValidatesWinnerAndRemovesOnlyOwnTemporary() throws {
        for valid in [true, false] {
            let h = try Harness(); defer { h.remove() }
            let winner = valid ? try Self.compress(h.content, level: Z_NO_COMPRESSION) : Data("foreign corrupt object".utf8)
            h.fs.beforePublish = { try h.putObject(winner) }
            let owner = try h.owner()
            if valid { XCTAssertEqual(try h.install(owner).disposition, .reusedExisting) }
            else { XCTAssertThrowsError(try h.install(owner)); XCTAssertNil(owner.receipt) }
            XCTAssertEqual(try Data(contentsOf: h.objectURL), winner)
            XCTAssertEqual(h.fs.publishes, 1)
            XCTAssertEqual(owner.closeAfterDrain(), .removedOwnedTemporary)
            XCTAssertEqual(try Data(contentsOf: h.objectURL), winner)
            XCTAssertEqual(h.budget.snapshot().reservations, 0)
        }
    }

    func testUnknownRenameBeforeAndAfterPhysicalPublicationNeverRetriesOrPrunes() throws {
        for after in [false, true] {
            let h = try Harness(); defer { h.remove() }
            h.fs.renameFailure = after ? .after : .before
            let owner = try h.owner()
            XCTAssertThrowsError(try h.install(owner))
            XCTAssertEqual(owner.phase, .publicationUnknown); XCTAssertNil(owner.receipt)
            XCTAssertThrowsError(try h.install(owner))
            XCTAssertEqual(h.fs.publishes, 1)
            XCTAssertEqual(owner.closeAfterDrain(), .retainedForInspection)
            let retained = after ? h.objectURL : h.temporaryURL(owner)
            XCTAssertEqual(try Data(contentsOf: retained), h.compressed)
            XCTAssertEqual(h.budget.snapshot().reservations, 0)
        }
    }

    func testPostPublicationSyncFailureAndCancellationKeepInstalledReceipt() throws {
        for cancel in [false, true] {
            let h = try Harness(); defer { h.remove() }
            h.fs.failSyncAfterPublication = !cancel
            let owner = try h.owner()
            XCTAssertThrowsError(try h.install(owner) {
                if cancel && h.fs.didPublish { throw CancellationError() }
            })
            XCTAssertEqual(owner.phase, .installed)
            XCTAssertEqual(owner.receipt?.disposition, .installedNew)
            XCTAssertFalse(owner.namespaceSynchronized)
            XCTAssertEqual(owner.closeAfterDrain(), .noTemporary)
            XCTAssertEqual(try Data(contentsOf: h.objectURL), h.compressed)
        }
    }

    func testSameInodeChangeAfterReuseVerificationCannotBecomeSynchronized() throws {
        let h = try Harness(); defer { h.remove() }
        try h.putObject(h.compressed)
        let owner = try h.owner()
        var changed = false
        XCTAssertThrowsError(try h.install(owner) {
            if !changed && owner.phase == .reused {
                changed = true
                let fd = open(h.objectURL.path, O_RDWR); defer { _ = close(fd) }
                XCTAssertGreaterThanOrEqual(fd, 0)
                let zero: [UInt8] = [0]
                XCTAssertEqual(zero.withUnsafeBytes { pwrite(fd, $0.baseAddress, 1, 0) }, 1)
            }
        })
        XCTAssertTrue(changed); XCTAssertFalse(owner.namespaceSynchronized)
        XCTAssertEqual(owner.receipt?.disposition, .reusedExisting)
        XCTAssertEqual(owner.closeAfterDrain(), .noTemporary)
        XCTAssertEqual(try Data(contentsOf: h.objectURL).first, 0)
    }

    func testReplacedFanoutCannotPublishIntoDetachedDirectoryOrDeleteForeignTemp() throws {
        let h = try Harness(); defer { h.remove() }
        let detached = h.root.appendingPathComponent("detached")
        let owner = try h.owner()
        var moved = false
        XCTAssertThrowsError(try h.install(owner) {
            if !moved && h.fs.writes > 0 {
                moved = true
                try FileManager.default.moveItem(at: h.fanoutURL, to: detached)
                try FileManager.default.createDirectory(at: h.fanoutURL, withIntermediateDirectories: false)
                try Data("foreign".utf8).write(to: h.temporaryURL(owner))
            }
        })
        XCTAssertTrue(moved); XCTAssertEqual(h.fs.publishes, 0)
        XCTAssertEqual(owner.closeAfterDrain(), .retainedForInspection)
        XCTAssertEqual(try Data(contentsOf: h.temporaryURL(owner)), Data("foreign".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.objectURL.path))
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testReplacedTemporaryAndReadGrowthRefuseWithoutTouchingReplacement() throws {
        for replace in [true, false] {
            let h = try Harness(); defer { h.remove() }
            let owner = try h.owner()
            var changed = false
            h.fs.beforeRead = { fd in
                guard !changed else { return }; changed = true
                if replace {
                    try FileManager.default.moveItem(at: h.temporaryURL(owner), to: h.root.appendingPathComponent("held-original"))
                    try Data("foreign".utf8).write(to: h.temporaryURL(owner))
                } else {
                    // Test seam mutates only its disposable already-owned file.
                    XCTAssertEqual(fchmod(fd, 0o600), 0)
                    let byte: [UInt8] = [0]
                    XCTAssertEqual(byte.withUnsafeBytes { pwrite(fd, $0.baseAddress, 1, off_t(h.compressed.count)) }, 1)
                }
            }
            XCTAssertThrowsError(try h.install(owner))
            XCTAssertTrue(changed); XCTAssertEqual(h.fs.publishes, 0)
            let cleanup = owner.closeAfterDrain()
            if replace {
                XCTAssertEqual(cleanup, .retainedForInspection)
                XCTAssertEqual(try Data(contentsOf: h.temporaryURL(owner)), Data("foreign".utf8))
            } else { XCTAssertEqual(cleanup, .removedOwnedTemporary) }
            XCTAssertEqual(h.budget.snapshot().reservations, 0)
        }
    }

    func testShortWritesSlicedInputAndZeroWriteFailure() throws {
        for zero in [false, true] {
            let h = try Harness(content: Data((0..<70_000).map { UInt8(truncatingIfNeeded: $0) })); defer { h.remove() }
            h.fs.shortWrites = true; h.fs.zeroWrite = zero
            let owner = try h.owner()
            let sliced = (Data([9, 8, 7]) + h.compressed).dropFirst(3)
            XCTAssertEqual(sliced.startIndex, 3)
            if zero { XCTAssertThrowsError(try h.install(owner, compressed: sliced)) }
            else {
                XCTAssertEqual(try h.install(owner, compressed: sliced).disposition, .installedNew)
                XCTAssertGreaterThan(h.fs.writes, 1)
                XCTAssertEqual(try Data(contentsOf: h.objectURL), h.compressed)
            }
            _ = owner.closeAfterDrain(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
        }
    }

    func testPostCreateMetadataFailureKeepsOwnerAndPrepublishFullFlushFailureRefuses() throws {
        for metadataFailure in [true, false] {
            let h = try Harness(); defer { h.remove() }
            h.fs.denyTemporaryStatus = metadataFailure; h.fs.failFullSync = !metadataFailure
            let owner = try h.owner()
            XCTAssertThrowsError(try h.install(owner))
            XCTAssertEqual(h.fs.tempCreates, 1); XCTAssertEqual(h.fs.publishes, 0)
            XCTAssertEqual(h.budget.snapshot().reservations, 2)
            XCTAssertGreaterThanOrEqual(fcntl(h.fs.temporaryFD, F_GETFD), 0)
            XCTAssertEqual(owner.closeAfterDrain(), metadataFailure ? .retainedForInspection : .removedOwnedTemporary)
            XCTAssertEqual(fcntl(h.fs.temporaryFD, F_GETFD), -1)
            XCTAssertEqual(h.budget.snapshot().reservations, 0)
        }
    }

    func testBadInputWrongParentUnsupportedVolumeAndBudgetRefuseBeforeMutation() throws {
        let h = try Harness(), other = try Harness(); defer { h.remove(); other.remove() }
        let bad = try h.owner()
        XCTAssertThrowsError(try h.install(bad, compressed: Data([0])))
        _ = bad.closeAfterDrain()
        let foreign = Installer(objects: h.objectsFD, expectedObjects: try .read(other.objectsFD), budget: h.budget, fileSystem: h.fs)
        XCTAssertThrowsError(try h.install(foreign)); _ = foreign.closeAfterDrain()
        h.fs.unsupported = true
        let unsupported = try h.owner()
        XCTAssertThrowsError(try h.install(unsupported)); _ = unsupported.closeAfterDrain()
        h.fs.unsupported = false
        let quota = try h.budget.reserve([.init(.fileDescriptor, ProjectResourceBudget.Resource.fileDescriptor.globalLimit)])
        let exhausted = try h.owner()
        XCTAssertThrowsError(try h.install(exhausted)); _ = exhausted.closeAfterDrain()
        quota.release()
        XCTAssertEqual(h.fs.fanoutCreates, 0)
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testCancelledBeforeWorkAndDroppedOwnerNeverPruneNamespaces() throws {
        let h = try Harness(); defer { h.remove() }
        let cancelled = try h.owner()
        XCTAssertThrowsError(try h.install(cancelled) { throw CancellationError() })
        XCTAssertEqual(h.fs.fanoutCreates, 0)
        _ = cancelled.closeAfterDrain()
        var owner: Installer? = try h.owner()
        h.fs.zeroWrite = true
        XCTAssertThrowsError(try h.install(owner!))
        let retained = h.temporaryURL(owner!)
        XCTAssertEqual(h.budget.snapshot().reservations, 2)
        owner = nil
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: retained.path))
    }

    private static func compress(_ bytes: Data, level: Int32 = Z_DEFAULT_COMPRESSION) throws -> Data {
        try compressRaw(Data("blob \(bytes.count)\0".utf8) + bytes, level: level)
    }
    private static func compressRaw(_ bytes: Data, level: Int32 = Z_DEFAULT_COMPRESSION) throws -> Data {
        var count = compressBound(uLong(bytes.count)), output = Data(count: Int(compressBound(uLong(bytes.count))))
        let status = bytes.withUnsafeBytes { input in output.withUnsafeMutableBytes { destination in
            compress2(destination.bindMemory(to: UInt8.self).baseAddress, &count,
                      input.bindMemory(to: UInt8.self).baseAddress, uLong(bytes.count), level)
        } }
        guard status == Z_OK else { throw Installer.Failure.io }
        return Data(output.prefix(Int(count)))
    }

    private final class Harness {
        let root: URL, outside: URL, indexURL: URL, objectsFD: Int32
        let content: Data, compressed: Data, oid: Data, sha: Data
        let fs = FS(), budget = ProjectResourceBudget()
        let indexSentinel = Data("unchanged-index".utf8)
        private var borrowedFixtureFDs: [Int32] = []
        var hex: String { oid.map { String(format: "%02x", $0) }.joined() }
        var fanoutName: Data { Data(hex.prefix(2).utf8) }
        var objectName: Data { Data(hex.dropFirst(2).utf8) }
        var fanoutURL: URL { root.appendingPathComponent("objects").appendingPathComponent(String(hex.prefix(2))) }
        var objectURL: URL { fanoutURL.appendingPathComponent(String(hex.dropFirst(2))) }
        init(content: Data = Data("captured bytes".utf8)) throws {
            root = URL(fileURLWithPath: "/private/tmp/fusion-blob-install-" + UUID().uuidString)
            outside = root.appendingPathComponent("outside"); indexURL = root.appendingPathComponent("index")
            let objects = root.appendingPathComponent("objects")
            try FileManager.default.createDirectory(at: objects, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
            try indexSentinel.write(to: indexURL)
            objectsFD = open(objects.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard objectsFD >= 0 else { throw Installer.Failure.io }
            self.content = content; compressed = try NativeGitBlobInstallationTests.compress(content)
            oid = Data(Insecure.SHA1.hash(data: Data("blob \(content.count)\0".utf8) + content))
            sha = Data(SHA256.hash(data: content))
        }
        func owner() throws -> Installer { Installer(objects: objectsFD, expectedObjects: try .read(objectsFD), budget: budget, fileSystem: fs) }
        func install(_ owner: Installer, compressed input: Data? = nil, check: () throws -> Void = {}) throws -> Installer.Receipt {
            try owner.install(compressed: input ?? compressed, capturedBytes: content,
                              expectedGitSHA1: oid, expectedNativeSHA256: sha, check: check)
        }
        func fanoutFD() throws -> Int32 {
            let fd = open(fanoutURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw Installer.Failure.io }
            borrowedFixtureFDs.append(fd); return fd
        }
        func objectMetadata() throws -> ProjectContentMetadata { try fs.metadata(at: objectName, in: fanoutFD()) }
        func putObject(_ bytes: Data) throws {
            try FileManager.default.createDirectory(at: fanoutURL, withIntermediateDirectories: true)
            try bytes.write(to: objectURL, options: .atomic)
        }
        func temporaryURL(_ owner: Installer) -> URL { fanoutURL.appendingPathComponent(String(decoding: owner.temporaryName!, as: UTF8.self)) }
        func remove() {
            fs.beforePublish = nil; fs.beforeRead = nil
            borrowedFixtureFDs.forEach { _ = close($0) }; _ = close(objectsFD)
            try? FileManager.default.removeItem(at: root)
        }
    }
    private final class FS: NativeGitBlobInstallationFileSystem, @unchecked Sendable {
        enum RenameFailure { case before, after }
        let base = NativeGitBlobInstallationPOSIXFileSystem()
        var writes = 0, publishes = 0, tempCreates = 0, fanoutCreates = 0
        var temporaryFD: Int32 = -1
        var zeroWrite = false, shortWrites = false, unsupported = false, didPublish = false
        var denyTemporaryStatus = false, failFullSync = false, failSyncAfterPublication = false
        var renameFailure: RenameFailure?
        var beforePublish: (() throws -> Void)?, beforeRead: ((Int32) throws -> Void)?
        func metadata(of fd: Int32) throws -> ProjectContentMetadata {
            if denyTemporaryStatus && fd == temporaryFD { throw Installer.Failure.io }
            return try base.metadata(of: fd)
        }
        func metadata(at name: Data, in fd: Int32) throws -> ProjectContentMetadata { try base.metadata(at: name, in: fd) }
        func metadataIfPresent(at name: Data, in fd: Int32) throws -> ProjectContentMetadata? { try base.metadataIfPresent(at: name, in: fd) }
        func isLocalAPFS(_ fd: Int32) throws -> Bool { try !unsupported && base.isLocalAPFS(fd) }
        func openDirectory(at name: Data, in fd: Int32) throws -> Int32 { try base.openDirectory(at: name, in: fd) }
        func openFile(at name: Data, in fd: Int32) throws -> Int32 { try base.openFile(at: name, in: fd) }
        func read(_ fd: Int32, offset: Int, count: Int) throws -> Data { try beforeRead?(fd); return try base.read(fd, offset: offset, count: count) }
        func close(_ fd: Int32) { base.close(fd) }
        func createFanout(_ name: Data, parent: Int32) throws -> Bool { fanoutCreates += 1; return try base.createFanout(name, parent: parent) }
        func createTemporary(_ name: Data, parent: Int32) throws -> Int32 {
            tempCreates += 1; temporaryFD = try base.createTemporary(name, parent: parent); return temporaryFD
        }
        func write(_ fd: Int32, bytes: Data, offset: Int) throws -> Int {
            writes += 1; if zeroWrite { return 0 }
            return try base.write(fd, bytes: shortWrites ? Data(bytes.prefix(7)) : bytes, offset: offset)
        }
        func makeReadOnly(_ fd: Int32) throws { try base.makeReadOnly(fd) }
        func sync(_ fd: Int32) throws {
            if failSyncAfterPublication && didPublish { throw Installer.Failure.io }; try base.sync(fd)
        }
        func fullSync(_ fd: Int32) throws { if failFullSync { throw Installer.Failure.io }; try base.fullSync(fd) }
        func publish(_ temporary: Data, as name: Data, parent: Int32) throws -> Bool {
            publishes += 1; try beforePublish?()
            if renameFailure == .before { throw Installer.Failure.io }
            let result = try base.publish(temporary, as: name, parent: parent); didPublish = result
            if renameFailure == .after { throw Installer.Failure.io }
            return result
        }
        func removeTemporary(_ name: Data, parent: Int32) throws { try base.removeTemporary(name, parent: parent) }
    }
}
