import CryptoKit
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeGitSelectedFileObservationTests: XCTestCase {
    func testRealNestedBytesAndRevalidationPreserveBorrowedRootAndBudget() throws {
        let f = try Fixture(); defer { f.close() }
        let directory = f.root.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let bytes = Data((0..<140_000).map { UInt8($0 % 256) })
        try bytes.write(to: directory.appendingPathComponent("line\nbreak.txt"))
        let result = try f.capture("nested/line\nbreak.txt")
        XCTAssertEqual(result.bytes, bytes)
        XCTAssertEqual(result.sha256, Data(SHA256.hash(data: bytes)))
        XCTAssertNil(result.missingComponent)
        try f.observer.revalidate(result, root: f.fd, check: {})
        XCTAssertGreaterThanOrEqual(fcntl(f.fd, F_GETFD), 0)
        XCTAssertEqual(f.budget.snapshot().reservations, 0)
    }

    func testRealAbsentLeafAndAbsentDirectoryAreNotEmptyFiles() throws {
        let f = try Fixture(); defer { f.close() }
        for path in ["gone.txt", "gone-directory/file.txt"] {
            let result = try f.capture(path, allowAbsent: true)
            XCTAssertEqual(result.missingComponent, 0)
            XCTAssertNil(result.bytes); XCTAssertNil(result.sha256)
            try f.observer.revalidate(result, root: f.fd, check: {})
            XCTAssertThrowsError(try f.capture(path))
        }
        let directory = f.root.appendingPathComponent("present-parent")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let nested = try f.capture("present-parent/missing.txt", allowAbsent: true)
        XCTAssertEqual(nested.missingComponent, 1)
        XCTAssertEqual(nested.chain.count, 2)
        try f.observer.revalidate(nested, root: f.fd, check: {})
        try FileManager.default.moveItem(at: directory, to: f.root.appendingPathComponent("old-parent"))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        XCTAssertThrowsError(try f.observer.revalidate(nested, root: f.fd, check: {}))
        let absent = try f.capture("appears.txt", allowAbsent: true)
        try Data().write(to: f.root.appendingPathComponent("appears.txt"))
        XCTAssertThrowsError(try f.observer.revalidate(absent, root: f.fd, check: {}))
        let empty = try f.capture("appears.txt")
        XCTAssertEqual(empty.bytes, Data()); XCTAssertNil(empty.missingComponent)
        XCTAssertEqual(f.budget.snapshot().reservations, 0)
    }

    func testRevalidationDetectsSameLengthContentAndDirectoryReplacement() throws {
        let f = try Fixture(); defer { f.close() }
        let directory = f.root.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let file = directory.appendingPathComponent("file.txt")
        try Data("first".utf8).write(to: file)
        let original = try f.capture("nested/file.txt")
        try Data("other".utf8).write(to: file)
        XCTAssertThrowsError(try f.observer.revalidate(original, root: f.fd, check: {}))
        let changed = try f.capture("nested/file.txt")
        try FileManager.default.moveItem(at: directory, to: f.root.appendingPathComponent("old"))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try Data("other".utf8).write(to: file)
        XCTAssertThrowsError(try f.observer.revalidate(changed, root: f.fd, check: {}))
        XCTAssertEqual(f.budget.snapshot().reservations, 0)
    }

    func testSymlinkHardLinkFIFOAndMetadataPathsNeverRead() throws {
        let f = try Fixture(); defer { f.close() }
        let real = f.root.appendingPathComponent("real.txt")
        try Data("secret fixture".utf8).write(to: real)
        try FileManager.default.createSymbolicLink(atPath: f.root.appendingPathComponent("symbolic").path, withDestinationPath: real.path)
        XCTAssertThrowsError(try f.capture("symbolic"))
        try FileManager.default.linkItem(at: real, to: f.root.appendingPathComponent("hard.txt"))
        XCTAssertThrowsError(try f.capture("hard.txt"))
        XCTAssertEqual(mkfifo(f.root.appendingPathComponent("fifo").path, 0o600), 0)
        XCTAssertThrowsError(try f.capture("fifo"))
        try FileManager.default.createSymbolicLink(atPath: f.root.appendingPathComponent("dirlink").path, withDestinationPath: f.root.path)
        XCTAssertThrowsError(try f.capture("dirlink/real.txt"))
        for path in [".git/config", ".GiT/HEAD", "nested/.GIT/index", "/absolute", "a/../b", "a//b", "", "a\0b"] {
            XCTAssertThrowsError(try f.capture(path))
        }
        XCTAssertEqual(f.budget.snapshot().reservations, 0)
    }

    func testCompleteByteLimitAndOverflowWithoutPartialObservation() throws {
        let f = try Fixture(); defer { f.close() }
        let url = f.root.appendingPathComponent("limit.txt")
        let exact = Data(repeating: 65, count: NativeGitSelectedFileObservation.maximumBytes)
        try exact.write(to: url)
        XCTAssertEqual(try f.capture("limit.txt").bytes, exact)
        try (exact + Data([66])).write(to: url)
        XCTAssertThrowsError(try f.capture("limit.txt")) { error in
            XCTAssertEqual(error as? NativeGitSelectedFileObservation.Failure, .tooLarge)
        }
        try exact.write(to: url)
        let grows = Probe(beforeRead: { try (exact + Data([66])).write(to: url) })
        let worker = NativeGitSelectedFileObservation(fileSystem: grows, budget: f.budget)
        XCTAssertThrowsError(try worker.capture(root: f.fd, expectedRoot: f.identity,
            path: Data("limit.txt".utf8), allowAbsent: false, check: {})) { error in
            XCTAssertEqual(error as? NativeGitSelectedFileObservation.Failure, .tooLarge)
        }
        XCTAssertEqual(f.budget.snapshot().reservations, 0)
    }

    func testRacedRegularFileToFIFOFailsWithoutReadingOrBlocking() throws {
        let f = try Fixture(); defer { f.close() }
        let url = f.root.appendingPathComponent("file")
        try Data("original".utf8).write(to: url)
        let probe = Probe(beforeOpen: {
            try FileManager.default.removeItem(at: url)
            guard mkfifo(url.path, 0o600) == 0 else { throw CocoaError(.fileWriteUnknown) }
        })
        let worker = NativeGitSelectedFileObservation(fileSystem: probe, budget: f.budget)
        XCTAssertThrowsError(try worker.capture(root: f.fd, expectedRoot: f.identity, path: Data("file".utf8), allowAbsent: false, check: {}))
        XCTAssertEqual(probe.readCount, 0)
        XCTAssertEqual(f.budget.snapshot().reservations, 0)
    }

    func testReadMutationAndCancellationReleaseOnlyOwnedDescriptors() throws {
        let f = try Fixture(); defer { f.close() }
        let url = f.root.appendingPathComponent("file")
        try Data(repeating: 65, count: 100_000).write(to: url)
        let probe = Probe(beforeRead: { try Data(repeating: 66, count: 100_000).write(to: url) })
        let worker = NativeGitSelectedFileObservation(fileSystem: probe, budget: f.budget)
        XCTAssertThrowsError(try worker.capture(root: f.fd, expectedRoot: f.identity, path: Data("file".utf8), allowAbsent: false, check: {}))
        enum Cancel: Error { case requested }
        var checks = 0
        XCTAssertThrowsError(try f.observer.capture(root: f.fd, expectedRoot: f.identity, path: Data("file".utf8), allowAbsent: false, check: {
            checks += 1
            if checks == 7 { throw Cancel.requested }
        })) { XCTAssertTrue($0 is Cancel) }
        XCTAssertEqual(f.budget.snapshot().reservations, 0)
        XCTAssertGreaterThanOrEqual(fcntl(f.fd, F_GETFD), 0)
    }

    func testDatalessUnsupportedVolumeAndReadErrorsStayFailures() throws {
        let f = try Fixture(); defer { f.close() }
        try Data("fixture".utf8).write(to: f.root.appendingPathComponent("file"))
        for probe in [Probe(dataless: true), Probe(localVolume: false), Probe(readFailure: true)] {
            let worker = NativeGitSelectedFileObservation(fileSystem: probe, budget: f.budget)
            XCTAssertThrowsError(try worker.capture(root: f.fd, expectedRoot: f.identity, path: Data("file".utf8), allowAbsent: true, check: {}))
            XCTAssertEqual(f.budget.snapshot().reservations, 0)
        }
        let missing = try ProjectContentPOSIXFileSystem().metadataIfPresent(at: Data("missing".utf8), in: f.fd)
        XCTAssertNil(missing)
        XCTAssertThrowsError(try ProjectContentPOSIXFileSystem().metadataIfPresent(at: Data("file".utf8), in: -1))
    }

    func testDescriptorBudgetFailureDoesNotReleaseForeignReservation() throws {
        let f = try Fixture(); defer { f.close() }
        try Data("fixture".utf8).write(to: f.root.appendingPathComponent("file"))
        let held = try f.budget.reserve([.init(.fileDescriptor, ProjectResourceBudget.Resource.fileDescriptor.globalLimit)])
        XCTAssertThrowsError(try f.capture("file"))
        XCTAssertEqual(f.budget.snapshot().count(.fileDescriptor), ProjectResourceBudget.Resource.fileDescriptor.globalLimit)
        held.release()
        XCTAssertEqual(f.budget.snapshot().reservations, 0)
    }

    private final class Fixture {
        let root: URL, fd: Int32, identity: ProjectFileIdentity
        let budget = ProjectResourceBudget()
        var observer: NativeGitSelectedFileObservation { .init(budget: budget) }
        init() throws {
            root = URL(fileURLWithPath: "/private/tmp/FusionGitSelectedFile-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            fd = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
            identity = try ProjectDescriptorIdentity.read(fd).fileIdentity
        }
        func capture(_ path: String, allowAbsent: Bool = false) throws -> NativeGitSelectedFileObservation.Snapshot {
            try observer.capture(root: fd, expectedRoot: identity, path: Data(path.utf8), allowAbsent: allowAbsent, check: {})
        }
        func close() { Darwin.close(fd); try? FileManager.default.removeItem(at: root) }
    }

    private final class Probe: ProjectContentFileSystem, @unchecked Sendable {
        let posix = ProjectContentPOSIXFileSystem()
        let beforeOpen: (() throws -> Void)?, beforeRead: (() throws -> Void)?
        let dataless: Bool, localVolume: Bool, readFailure: Bool
        private(set) var readCount = 0
        init(beforeOpen: (() throws -> Void)? = nil, beforeRead: (() throws -> Void)? = nil,
             dataless: Bool = false, localVolume: Bool = true, readFailure: Bool = false) {
            self.beforeOpen = beforeOpen; self.beforeRead = beforeRead
            self.dataless = dataless; self.localVolume = localVolume; self.readFailure = readFailure
        }
        func metadata(of descriptor: Int32) throws -> ProjectContentMetadata {
            var value = Darwin.stat()
            guard fstat(descriptor, &value) == 0 else { throw ProjectFileContentError.readFailed }
            if dataless { value.st_flags |= UInt32(SF_DATALESS) }
            return try ProjectContentMetadata(value)
        }
        func metadata(at name: Data, in descriptor: Int32) throws -> ProjectContentMetadata { try posix.metadata(at: name, in: descriptor) }
        func metadataIfPresent(at name: Data, in descriptor: Int32) throws -> ProjectContentMetadata? { try posix.metadataIfPresent(at: name, in: descriptor) }
        func isLocalAPFS(_ descriptor: Int32) throws -> Bool { try localVolume && posix.isLocalAPFS(descriptor) }
        func openDirectory(at name: Data, in descriptor: Int32) throws -> Int32 { try posix.openDirectory(at: name, in: descriptor) }
        func openFile(at name: Data, in descriptor: Int32) throws -> Int32 { try beforeOpen?(); return try posix.openFile(at: name, in: descriptor) }
        func read(_ descriptor: Int32, offset: Int, count: Int) throws -> Data {
            readCount += 1
            if readFailure { throw ProjectFileContentError.readFailed }
            if readCount == 1 { try beforeRead?() }
            return try posix.read(descriptor, offset: offset, count: count)
        }
        func close(_ descriptor: Int32) { posix.close(descriptor) }
    }
}
