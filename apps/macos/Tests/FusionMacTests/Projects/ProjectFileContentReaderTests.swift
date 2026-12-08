import Darwin
import Foundation
import XCTest
import FusionCore
@testable import FusionMac

final class ProjectFileContentReaderTests: XCTestCase {
    func testInjectedNonUTF8FilenameUsesOriginalBytesInsteadOfReplacementOrEscapeDecoys() async throws {
        let fixture = try ProjectDirectoryFixture()
        let rawName = Data("invalid-".utf8) + Data([0xff]) + Data(".txt".utf8)
        let replacementName = Data("invalid-\u{fffd}.txt".utf8)
        let escapedName = Data("invalid-\\xFF.txt".utf8)
        XCTAssertNil(String(data: rawName, encoding: .utf8))
        XCTAssertEqual(Set([rawName, replacementName, escapedName]).count, 3)
        let expected = Data("original raw-byte file\r\n".utf8)
        // The attempted real raw-FF fixture failed at openat before reader entry:
        // this host's APFS returned EILSEQ (92). This seam proves reader byte
        // identity, not actual APFS support for malformed-UTF8 directory entries.
        for (name, bytes) in [("original", expected),
                              ("replacement", Data("replacement-glyph decoy".utf8)),
                              ("escaped", Data("literal-escape decoy".utf8))] {
            try bytes.write(to: fixture.root.appendingPathComponent(name))
        }
        let budget = ProjectResourceBudget()
        let fs = ContentMappedNameFileSystem(names: [rawName: Data("original".utf8),
            replacementName: Data("replacement".utf8), escapedName: Data("escaped".utf8)])
        let sourcePath = try ProjectRelativePath(components: [ProjectRawName(bytes: rawName)])
        let lease = try ContentTestLease(rootURL: fixture.root, path: [Data("original".utf8)],
            budget: budget, syntheticSourcePath: sourcePath)
        let document = try await LocalProjectFileContentReader(budget: budget, fileSystem: fs).read(consuming: lease)
        XCTAssertEqual(document.source?.relativePath.components.map(\.bytes), [rawName])
        XCTAssertEqual(document.baseline.bytes, expected)
        XCTAssertFalse(fs.requestedNames.isEmpty)
        XCTAssertTrue(fs.requestedNames.allSatisfy { $0 == rawName })
        XCTAssertEqual(fs.base.openedFiles, 1)
        XCTAssertEqual(fs.base.liveCount, 0)
        XCTAssertEqual(lease.closeCount, 1)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testRealUTF8BOMMixedEndingsAndSourceRemainExactAfterCleanup() async throws {
        let fixture = try ProjectDirectoryFixture()
        let directory = try fixture.makeDirectory("nested")
        let name = "control\n\\name.swift"
        let bytes = Data([0xef, 0xbb, 0xbf, 0xef, 0xbb, 0xbf]) + Data("a\r\ne\u{301}\r\nlast\n".utf8)
        try bytes.write(to: directory.appendingPathComponent(name))
        let budget = ProjectResourceBudget()
        let fs = ContentObservedFileSystem()
        let lease = try ContentTestLease(rootURL: fixture.root, path: [Data("nested".utf8), Data(name.utf8)], budget: budget)
        let reader = LocalProjectFileContentReader(budget: budget, fileSystem: fs)
        let document = try await reader.read(consuming: lease)
        XCTAssertEqual(document.baseline.bytes, bytes)
        XCTAssertEqual(document.text.unicodeScalars.first?.value, 0xfeff)
        XCTAssertEqual(document.source, lease.source)
        XCTAssertFalse(document.isModified)
        XCTAssertEqual(document.revision, 1)
        XCTAssertEqual(lease.validationCount, 2)
        XCTAssertEqual(lease.closeCount, 1)
        XCTAssertEqual(fs.liveCount, 0)
        XCTAssertEqual(budget.snapshot().reservations, 0)
        XCTAssertTrue(fs.allOffMain)
    }

    func testEmptyAndExactOneMiBFilesSucceedWithBoundedLookahead() async throws {
        let fixture = try ProjectDirectoryFixture()
        let file = fixture.root.appendingPathComponent("file")
        for size in [0, EditorTextLimits.maximumFileBytes] {
            let bytes = Data(repeating: 97, count: size)
            try bytes.write(to: file)
            let budget = ProjectResourceBudget()
            let fs = ContentObservedFileSystem()
            let lease = try ContentTestLease(rootURL: fixture.root, path: [Data("file".utf8)], budget: budget)
            let result = try await LocalProjectFileContentReader(budget: budget, fileSystem: fs).read(consuming: lease)
            XCTAssertEqual(result.baseline.bytes, bytes)
            XCTAssertTrue(fs.readRequests.allSatisfy { $0.1 <= 65_536 && $0.0 + $0.1 <= EditorTextLimits.maximumFileBytes + 1 })
            XCTAssertEqual(fs.readRequests.last?.0, size)
            XCTAssertEqual(budget.snapshot().reservations, 0)
        }
    }

    func testInitiallyOversizedFileRejectedWithoutOpenOrRead() async throws {
        let fixture = try ProjectDirectoryFixture()
        try Data(repeating: 97, count: EditorTextLimits.maximumFileBytes + 1).write(to: fixture.root.appendingPathComponent("file"))
        let budget = ProjectResourceBudget(), fs = ContentObservedFileSystem()
        let lease = try ContentTestLease(rootURL: fixture.root, path: [Data("file".utf8)], budget: budget)
        await expectContentError(EditorTextError.byteLimit) {
            try await LocalProjectFileContentReader(budget: budget, fileSystem: fs).read(consuming: lease)
        }
        XCTAssertEqual(fs.openedFiles, 0)
        XCTAssertTrue(fs.readRequests.isEmpty)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testShortReadsContinueUntilExplicitEOF() async throws {
        let fixture = try ProjectDirectoryFixture()
        let bytes = Data("first\r\nsecond\nthird".utf8)
        try bytes.write(to: fixture.root.appendingPathComponent("file"))
        let budget = ProjectResourceBudget(), fs = ContentObservedFileSystem()
        fs.maximumChunk = 3
        let lease = try ContentTestLease(rootURL: fixture.root, path: [Data("file".utf8)], budget: budget)
        let result = try await LocalProjectFileContentReader(budget: budget, fileSystem: fs).read(consuming: lease)
        XCTAssertEqual(result.baseline.bytes, bytes)
        XCTAssertEqual(fs.readRequests.last?.0, bytes.count)
        XCTAssertGreaterThan(fs.readRequests.count, 3)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testUnsupportedUTF8BinaryAndEncodingErrorsPublishNoDocumentAndClose() async throws {
        let fixture = try ProjectDirectoryFixture()
        let cases: [(Data, EditorTextError)] = [
            (Data([0xc0, 0xaf]), .invalidUTF8), (Data([97, 0, 98]), .binaryContent),
            (Data([0xff, 0xfe, 97, 0]), .unsupportedEncoding)
        ]
        for (bytes, error) in cases {
            try bytes.write(to: fixture.root.appendingPathComponent("file"))
            let budget = ProjectResourceBudget(), fs = ContentObservedFileSystem()
            let lease = try ContentTestLease(rootURL: fixture.root, path: [Data("file".utf8)], budget: budget)
            await expectContentError(error) { try await LocalProjectFileContentReader(budget: budget, fileSystem: fs).read(consuming: lease) }
            XCTAssertEqual(lease.closeCount, 1)
            XCTAssertEqual(fs.liveCount, 0)
            XCTAssertEqual(budget.snapshot().reservations, 0)
        }
    }

    func testSymlinkFIFOAndDirectoryRejectedBeforeFileOpen() async throws {
        let fixture = try ProjectDirectoryFixture()
        let target = fixture.root.appendingPathComponent("target")
        try Data("text".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: fixture.root.appendingPathComponent("link"), withDestinationURL: target)
        XCTAssertEqual(fixture.root.appendingPathComponent("fifo").path.withCString { Darwin.mkfifo($0, 0o600) }, 0)
        _ = try fixture.makeDirectory("directory")
        for name in ["link", "fifo", "directory"] {
            let budget = ProjectResourceBudget(), fs = ContentObservedFileSystem()
            let lease = try ContentTestLease(rootURL: fixture.root, path: [Data(name.utf8)], budget: budget)
            await expectContentError(ProjectFileContentError.notRegularFile) {
                try await LocalProjectFileContentReader(budget: budget, fileSystem: fs).read(consuming: lease)
            }
            XCTAssertEqual(fs.openedFiles, 0)
            XCTAssertTrue(fs.readRequests.isEmpty)
            XCTAssertEqual(budget.snapshot().reservations, 0)
        }
    }

    func testHardlinkRejectedBeforeRead() async throws {
        let fixture = try ProjectDirectoryFixture()
        let file = fixture.root.appendingPathComponent("file")
        try Data("private".utf8).write(to: file)
        try FileManager.default.linkItem(at: file, to: fixture.root.appendingPathComponent("other"))
        let budget = ProjectResourceBudget(), fs = ContentObservedFileSystem()
        let lease = try ContentTestLease(rootURL: fixture.root, path: [Data("file".utf8)], budget: budget)
        await expectContentError(ProjectFileContentError.hardLink) {
            try await LocalProjectFileContentReader(budget: budget, fileSystem: fs).read(consuming: lease)
        }
        XCTAssertEqual(fs.openedFiles, 0)
        XCTAssertTrue(fs.readRequests.isEmpty)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testNonLocalAPFSVolumeRejectedBeforeOpen() async throws {
        let fixture = try ProjectDirectoryFixture()
        try Data("text".utf8).write(to: fixture.root.appendingPathComponent("file"))
        let budget = ProjectResourceBudget(), fs = ContentObservedFileSystem()
        fs.localAPFS = false
        let lease = try ContentTestLease(rootURL: fixture.root, path: [Data("file".utf8)], budget: budget)
        await expectContentError(ProjectFileContentError.unsupportedVolume) {
            try await LocalProjectFileContentReader(budget: budget, fileSystem: fs).read(consuming: lease)
        }
        XCTAssertEqual(fs.openedFiles, 0)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testKnownDatalessFlagRejectedBeforeFirstRead() async throws {
        let fixture = try ProjectDirectoryFixture()
        try Data("text".utf8).write(to: fixture.root.appendingPathComponent("file"))
        let budget = ProjectResourceBudget(), fs = ContentObservedFileSystem()
        fs.adjustMetadata = { original in
            var value = original
            if value.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) { value.st_flags |= UInt32(SF_DATALESS) }
            return value
        }
        let lease = try ContentTestLease(rootURL: fixture.root, path: [Data("file".utf8)], budget: budget)
        await expectContentError(ProjectFileContentError.unavailableContent) {
            try await LocalProjectFileContentReader(budget: budget, fileSystem: fs).read(consuming: lease)
        }
        XCTAssertEqual(fs.openedFiles, 0)
        XCTAssertTrue(fs.readRequests.isEmpty)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testWrongObservedFileAndRootIdentityRejectWithoutReading() async throws {
        let fixture = try ProjectDirectoryFixture()
        try Data("text".utf8).write(to: fixture.root.appendingPathComponent("file"))
        let wrong = try ProjectFileIdentity(bytes: Data([99]))
        for wrongRoot in [false, true] {
            let budget = ProjectResourceBudget(), fs = ContentObservedFileSystem()
            let lease = try ContentTestLease(rootURL: fixture.root, path: [Data("file".utf8)], budget: budget,
                expectedFileIdentity: wrongRoot ? nil : wrong, expectedRootIdentity: wrongRoot ? wrong : nil)
            await expectContentError(ProjectFileContentError.changed) {
                try await LocalProjectFileContentReader(budget: budget, fileSystem: fs).read(consuming: lease)
            }
            XCTAssertTrue(fs.readRequests.isEmpty)
            XCTAssertEqual(budget.snapshot().reservations, 0)
        }
    }
}

/// Deliberately injected raw-name namespace backed by three distinct real
/// objects. A lossy/display conversion selects a decoy identity, not the target.
private final class ContentMappedNameFileSystem: ProjectContentFileSystem, @unchecked Sendable {
    let base = ContentObservedFileSystem()
    private let names: [Data: Data]
    private let lock = NSLock()
    private var requested: [Data] = []
    var requestedNames: [Data] { lock.lock(); defer { lock.unlock() }; return requested }
    init(names: [Data: Data]) { self.names = names }
    private func mapped(_ name: Data) throws -> Data {
        lock.lock(); requested.append(name); lock.unlock()
        guard let result = names[name] else { throw ProjectFileContentError.changed }
        return result
    }
    func metadata(of descriptor: Int32) throws -> ProjectContentMetadata { try base.metadata(of: descriptor) }
    func metadata(at name: Data, in descriptor: Int32) throws -> ProjectContentMetadata {
        try base.metadata(at: mapped(name), in: descriptor)
    }
    func isLocalAPFS(_ descriptor: Int32) throws -> Bool { try base.isLocalAPFS(descriptor) }
    func openDirectory(at name: Data, in descriptor: Int32) throws -> Int32 {
        try base.openDirectory(at: mapped(name), in: descriptor)
    }
    func openFile(at name: Data, in descriptor: Int32) throws -> Int32 {
        try base.openFile(at: mapped(name), in: descriptor)
    }
    func read(_ descriptor: Int32, offset: Int, count: Int) throws -> Data {
        try base.read(descriptor, offset: offset, count: count)
    }
    func close(_ descriptor: Int32) { base.close(descriptor) }
}
