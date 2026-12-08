import Darwin
import Foundation
import XCTest
import FusionCore
@testable import FusionMac

final class ProjectFileContentRaceTests: XCTestCase {
    func testFileReplacementBetweenMetadataAndOpenRejectedBeforeRead() async throws {
        let fixture = try ProjectDirectoryFixture()
        let file = fixture.root.appendingPathComponent("file"), old = fixture.root.appendingPathComponent("old")
        try Data("original".utf8).write(to: file)
        let budget = ProjectResourceBudget(), fs = ContentObservedFileSystem()
        let lease = try ContentTestLease(rootURL: fixture.root, path: [Data("file".utf8)], budget: budget)
        fs.beforeOpenFile = { _, _ in
            try FileManager.default.moveItem(at: file, to: old)
            try Data("replacement".utf8).write(to: file)
        }
        await expectContentError(ProjectFileContentError.changed) {
            try await LocalProjectFileContentReader(budget: budget, fileSystem: fs).read(consuming: lease)
        }
        XCTAssertTrue(fs.readRequests.isEmpty)
        XCTAssertEqual(fs.liveCount, 0)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testRacedFIFOUsesNonblockingOpenAndRejectsBeforeBytes() async throws {
        let fixture = try ProjectDirectoryFixture()
        let file = fixture.root.appendingPathComponent("file"), old = fixture.root.appendingPathComponent("old")
        try Data("original".utf8).write(to: file)
        let budget = ProjectResourceBudget(), fs = ContentObservedFileSystem()
        let lease = try ContentTestLease(rootURL: fixture.root, path: [Data("file".utf8)], budget: budget)
        fs.beforeOpenFile = { _, _ in
            try FileManager.default.moveItem(at: file, to: old)
            guard file.path.withCString({ Darwin.mkfifo($0, 0o600) }) == 0 else { throw ProjectFileContentError.readFailed }
        }
        await expectContentError(ProjectFileContentError.notRegularFile) {
            try await LocalProjectFileContentReader(budget: budget, fileSystem: fs).read(consuming: lease)
        }
        XCTAssertEqual(fs.openedFiles, 1)
        XCTAssertTrue(fs.readRequests.isEmpty)
        XCTAssertEqual(fs.liveCount, 0)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testRacedSymlinkCannotRedirectFileOpen() async throws {
        let fixture = try ProjectDirectoryFixture()
        let file = fixture.root.appendingPathComponent("file"), old = fixture.root.appendingPathComponent("old")
        try Data("original".utf8).write(to: file)
        let budget = ProjectResourceBudget(), fs = ContentObservedFileSystem()
        let lease = try ContentTestLease(rootURL: fixture.root, path: [Data("file".utf8)], budget: budget)
        fs.beforeOpenFile = { _, _ in
            try FileManager.default.moveItem(at: file, to: old)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: old)
        }
        await expectContentError(ProjectFileContentError.changed) {
            try await LocalProjectFileContentReader(budget: budget, fileSystem: fs).read(consuming: lease)
        }
        XCTAssertTrue(fs.readRequests.isEmpty)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testAncestorReplacementBetweenStatAndOpenRejected() async throws {
        let fixture = try ProjectDirectoryFixture()
        let directory = try fixture.makeDirectory("parent"), moved = fixture.root.appendingPathComponent("moved")
        try Data("original".utf8).write(to: directory.appendingPathComponent("file"))
        let budget = ProjectResourceBudget(), fs = ContentObservedFileSystem()
        let lease = try ContentTestLease(rootURL: fixture.root, path: [Data("parent".utf8), Data("file".utf8)], budget: budget)
        let once = ReaderOneShot()
        fs.beforeOpenDirectory = { _, _ in try once.run {
            try FileManager.default.moveItem(at: directory, to: moved)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        } }
        await expectContentError(ProjectFileContentError.changed) {
            try await LocalProjectFileContentReader(budget: budget, fileSystem: fs).read(consuming: lease)
        }
        XCTAssertTrue(fs.readRequests.isEmpty)
        XCTAssertEqual(fs.liveCount, 0)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testAncestorMovedDuringReadDiscardsObservedContent() async throws {
        let fixture = try ProjectDirectoryFixture()
        let directory = try fixture.makeDirectory("parent"), moved = fixture.root.appendingPathComponent("moved")
        try Data("original".utf8).write(to: directory.appendingPathComponent("file"))
        let budget = ProjectResourceBudget(), fs = ContentObservedFileSystem()
        let lease = try ContentTestLease(rootURL: fixture.root, path: [Data("parent".utf8), Data("file".utf8)], budget: budget)
        let once = ReaderOneShot()
        fs.afterRead = { try once.run { try FileManager.default.moveItem(at: directory, to: moved) } }
        await expectContentError(ProjectFileContentError.changed) {
            try await LocalProjectFileContentReader(budget: budget, fileSystem: fs).read(consuming: lease)
        }
        XCTAssertFalse(fs.readRequests.isEmpty, "Post-check detects observed movement, not a zero-read/atomic guarantee")
        XCTAssertEqual(fs.liveCount, 0)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testSameSizeInPlaceMutationAfterReadDiscardsSnapshot() async throws {
        let fixture = try ProjectDirectoryFixture()
        let file = fixture.root.appendingPathComponent("file")
        try Data("original".utf8).write(to: file)
        let budget = ProjectResourceBudget(), fs = ContentObservedFileSystem()
        let lease = try ContentTestLease(rootURL: fixture.root, path: [Data("file".utf8)], budget: budget)
        let once = ReaderOneShot()
        fs.afterRead = { try once.run { try Data("modified".utf8).write(to: file) } }
        await expectContentError(ProjectFileContentError.changed) {
            try await LocalProjectFileContentReader(budget: budget, fileSystem: fs).read(consuming: lease)
        }
        XCTAssertEqual(fs.liveCount, 0)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testGrowthPastLimitReadsAtMostOneSentinelByteAndRejects() async throws {
        let fixture = try ProjectDirectoryFixture()
        let file = fixture.root.appendingPathComponent("file")
        try Data("small".utf8).write(to: file)
        let budget = ProjectResourceBudget(), fs = ContentObservedFileSystem()
        let lease = try ContentTestLease(rootURL: fixture.root, path: [Data("file".utf8)], budget: budget)
        let once = ReaderOneShot()
        fs.beforeRead = { try once.run { try Data(repeating: 97, count: EditorTextLimits.maximumFileBytes + 100).write(to: file) } }
        await expectContentError(EditorTextError.byteLimit) {
            try await LocalProjectFileContentReader(budget: budget, fileSystem: fs).read(consuming: lease)
        }
        XCTAssertEqual(fs.readRequests.last?.0, EditorTextLimits.maximumFileBytes)
        XCTAssertEqual(fs.readRequests.last?.1, 1)
        XCTAssertEqual(fs.liveCount, 0)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testObservedHardlinkAfterReadRejects() async throws {
        let fixture = try ProjectDirectoryFixture()
        let file = fixture.root.appendingPathComponent("file"), linked = fixture.root.appendingPathComponent("linked")
        try Data("text".utf8).write(to: file)
        let budget = ProjectResourceBudget(), fs = ContentObservedFileSystem()
        let lease = try ContentTestLease(rootURL: fixture.root, path: [Data("file".utf8)], budget: budget)
        let once = ReaderOneShot()
        fs.afterRead = { try once.run { try FileManager.default.linkItem(at: file, to: linked) } }
        await expectContentError(ProjectFileContentError.hardLink) {
            try await LocalProjectFileContentReader(budget: budget, fileSystem: fs).read(consuming: lease)
        }
        XCTAssertEqual(fs.liveCount, 0)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testKnownDatalessFlagObservedAfterReadRejects() async throws {
        let fixture = try ProjectDirectoryFixture()
        try Data("text".utf8).write(to: fixture.root.appendingPathComponent("file"))
        let budget = ProjectResourceBudget(), fs = ContentObservedFileSystem()
        fs.adjustMetadata = { [weak fs] original in
            var value = original
            if value.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), fs?.readRequests.isEmpty == false {
                value.st_flags |= UInt32(SF_DATALESS)
            }
            return value
        }
        let lease = try ContentTestLease(rootURL: fixture.root, path: [Data("file".utf8)], budget: budget)
        await expectContentError(ProjectFileContentError.unavailableContent) {
            try await LocalProjectFileContentReader(budget: budget, fileSystem: fs).read(consuming: lease)
        }
        XCTAssertEqual(fs.liveCount, 0)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testCrossDeviceFileObservationRejectsBeforeOpen() async throws {
        let fixture = try ProjectDirectoryFixture()
        try Data("text".utf8).write(to: fixture.root.appendingPathComponent("file"))
        let budget = ProjectResourceBudget(), fs = ContentObservedFileSystem()
        fs.adjustMetadata = { original in
            var value = original
            if value.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) { value.st_dev &+= 1 }
            return value
        }
        let lease = try ContentTestLease(rootURL: fixture.root, path: [Data("file".utf8)], budget: budget)
        await expectContentError(ProjectFileContentError.unsupportedVolume) {
            try await LocalProjectFileContentReader(budget: budget, fileSystem: fs).read(consuming: lease)
        }
        XCTAssertEqual(fs.openedFiles, 0)
        XCTAssertTrue(fs.readRequests.isEmpty)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }
}
