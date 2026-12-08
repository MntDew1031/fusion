import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeProjectCheckpointFilesTests: XCTestCase {
    func testCapturesBinaryUntrackedBytesAndRestoresModeWithoutGitWrites() throws {
        let fixture = try Fixture(); defer { fixture.close() }
        let bytes = Data([0, 255, 128, 10])
        try fixture.write("untracked.bin", bytes, mode: 0o751)
        try FileManager.default.createDirectory(at: fixture.url.appendingPathComponent(".git"), withIntermediateDirectories: false)
        try fixture.write(".git/index", Data("index remains".utf8))
        try fixture.write(".git/HEAD", Data("head remains".utf8))
        let checkpoint = try fixture.capture("untracked.bin")
        XCTAssertEqual(checkpoint.data, bytes)
        XCTAssertEqual(checkpoint.mode, 0o751)
        try fixture.write("untracked.bin", Data("current".utf8), mode: 0o600)
        let current = try fixture.capture("untracked.bin")
        let result = try fixture.restore(checkpoint, expected: current)
        XCTAssertEqual(try fixture.capture("untracked.bin"), checkpoint)
        XCTAssertNil(result.recoveryPath)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: fixture.url.path).contains { $0.hasPrefix(".fusion-checkpoint-") })
        XCTAssertEqual(try fixture.read(".git/index"), Data("index remains".utf8))
        XCTAssertEqual(try fixture.read(".git/HEAD"), Data("head remains".utf8))
    }

    func testMissingFileRestorationAndDeletionLeaveNoRecoveryArtifacts() throws {
        let fixture = try Fixture(); defer { fixture.close() }
        let absent = try fixture.capture("new.bin")
        XCTAssertNil(absent.data)
        try fixture.write("new.bin", Data([255, 0, 1]))
        let present = try fixture.capture("new.bin")
        let result = try fixture.restore(absent, expected: present)
        XCTAssertEqual(try fixture.capture("new.bin"), absent)
        XCTAssertNil(result.recoveryPath)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: fixture.url.path).contains { $0.hasPrefix(".fusion-checkpoint-") })
        let recreated = try fixture.restore(present, expected: absent)
        XCTAssertNil(recreated.recoveryPath)
        XCTAssertEqual(try fixture.capture("new.bin"), present)
    }

    func testChangedCurrentSnapshotIsRejectedWithoutOverwritingUserBytes() throws {
        let fixture = try Fixture(); defer { fixture.close() }
        try fixture.write("file", Data("before".utf8))
        let before = try fixture.capture("file")
        try fixture.write("file", Data("after".utf8))
        let expected = try fixture.capture("file")
        try fixture.write("file", Data("user edits".utf8))
        XCTAssertThrowsError(try fixture.restore(before, expected: expected))
        XCTAssertEqual(try fixture.read("file"), Data("user edits".utf8))
    }

    func testSwapRaceRetainsDisplacedReplacementAndReportsUncertainty() throws {
        let fixture = try Fixture(); defer { fixture.close() }
        try fixture.write("file", Data("before".utf8))
        let before = try fixture.capture("file")
        try fixture.write("file", Data("after".utf8))
        let expected = try fixture.capture("file")
        let newer = Data("concurrent writer".utf8)
        var recovery: ProjectRelativePath?
        XCTAssertThrowsError(try fixture.restore(before, expected: expected, admit: { publish in
            try FileManager.default.moveItem(at: fixture.url.appendingPathComponent("file"), to: fixture.url.appendingPathComponent("parked"))
            try fixture.write("file", newer)
            return publish()
        })) { error in
            guard case NativeProjectCheckpointFiles.Failure.publicationUnknown(let path) = error else {
                return XCTFail("Expected uncertain publication, got \(error)")
            }
            recovery = path
        }
        XCTAssertEqual(try fixture.read(try XCTUnwrap(recovery)), newer)
        XCTAssertEqual(try fixture.read("parked"), expected.data)
    }

    func testAbsentCreationRaceNeverOverwritesNewFile() throws {
        let fixture = try Fixture(); defer { fixture.close() }
        let absent = try fixture.capture("file")
        try fixture.write("checkpoint-source", Data("checkpoint".utf8))
        let image = try fixture.capture("checkpoint-source")
        let target = NativeProjectCheckpointFile(path: absent.path, data: image.data, mode: image.mode,
            groupID: image.groupID, provenance: image.provenance)
        XCTAssertThrowsError(try fixture.restore(target, expected: absent, admit: { publish in
            try fixture.write("file", Data("new user file".utf8))
            return publish()
        }))
        XCTAssertEqual(try fixture.read("file"), Data("new user file".utf8))
    }

    func testRejectsSymlinksHardlinksSpecialMetadataAndReservedComponents() throws {
        let fixture = try Fixture(); defer { fixture.close() }
        try fixture.write("file", Data("keep".utf8))
        XCTAssertEqual(symlink("file", fixture.url.appendingPathComponent("link").path), 0)
        XCTAssertThrowsError(try fixture.capture("link"))
        XCTAssertEqual(link(fixture.url.appendingPathComponent("file").path, fixture.url.appendingPathComponent("hard").path), 0)
        XCTAssertThrowsError(try fixture.capture("hard"))
        try FileManager.default.removeItem(at: fixture.url.appendingPathComponent("hard"))
        let value = [UInt8](repeating: 1, count: 1)
        XCTAssertEqual(value.withUnsafeBytes { setxattr(fixture.url.appendingPathComponent("file").path, "user.fusion-test", $0.baseAddress, 1, 0, 0) }, 0)
        XCTAssertThrowsError(try fixture.capture("file"))
        for name in [".git/index", "nested/.GIT/config", ".fusion-agent-recovery-abc/original", ".fusion-checkpoint-recovery-abc"] {
            XCTAssertThrowsError(try fixture.capture(name))
        }
        XCTAssertThrowsError(try fixture.capture("missing-parent/file"))
    }

    func testRawFilenameAndWrongSelectedRootIdentity() throws {
        let fixture = try Fixture(); defer { fixture.close() }
        let other = try Fixture(); defer { other.close() }
        let rawName = Data([0x66, 0xff, 0x65])
        let path = try ProjectRelativePath(components: [ProjectRawName(bytes: rawName)])
        let descriptor = (rawName + Data([0])).withUnsafeBytes {
            openat(fixture.fd, $0.baseAddress!.assumingMemoryBound(to: CChar.self), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        }
        if descriptor < 0, errno == EILSEQ || errno == EINVAL {
            throw XCTSkip("The fixture filesystem refuses invalid UTF-8 filenames")
        }
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        guard descriptor >= 0 else { return }
        Darwin.close(descriptor)
        let captured = try NativeProjectCheckpointFiles.capture(root: fixture.fd, expectedRoot: fixture.identity, path: path)
        XCTAssertEqual(captured.path, path)
        XCTAssertEqual(captured.data, Data())
        XCTAssertThrowsError(try NativeProjectCheckpointFiles.capture(root: fixture.fd, expectedRoot: other.identity, path: path))
    }

    func testPreservesAuthorizedSupplementaryGroup() throws {
        let fixture = try Fixture(); defer { fixture.close() }
        let count = getgroups(0, nil)
        guard count > 0 else { throw XCTSkip("No supplementary groups are available") }
        var groups = [gid_t](repeating: 0, count: Int(count))
        XCTAssertEqual(getgroups(count, &groups), count)
        guard let group = groups.first(where: { $0 != getegid() }) else { throw XCTSkip("No non-primary group is available") }
        try fixture.write("file", Data("checkpoint".utf8))
        XCTAssertEqual(chown(fixture.url.appendingPathComponent("file").path, geteuid(), group), 0)
        let before = try fixture.capture("file")
        XCTAssertEqual(before.groupID, UInt32(group))
        try fixture.write("file", Data("current".utf8))
        XCTAssertEqual(chown(fixture.url.appendingPathComponent("file").path, geteuid(), getegid()), 0)
        let expected = try fixture.capture("file")
        _ = try fixture.restore(before, expected: expected)
        XCTAssertEqual(try fixture.capture("file"), before)
    }

    func testPreservesAllowedProvenanceWithoutAcceptingOtherMetadata() throws {
        let fixture = try Fixture(); defer { fixture.close() }
        try fixture.write("file", Data("checkpoint".utf8))
        let provenance = Data([1, 2, 3, 4])
        let result = provenance.withUnsafeBytes {
            setxattr(fixture.url.appendingPathComponent("file").path, "com.apple.provenance", $0.baseAddress, $0.count, 0, 0)
        }
        if result != 0, errno == EPERM || errno == EACCES {
            throw XCTSkip("This host reserves provenance xattr creation to the OS")
        }
        XCTAssertEqual(result, 0)
        let before = try fixture.capture("file")
        XCTAssertNotNil(before.provenance, "The OS may normalize the assigned provenance bytes")
        try fixture.write("file", Data("current".utf8))
        let expected = try fixture.capture("file")
        _ = try fixture.restore(before, expected: expected)
        XCTAssertEqual(try fixture.capture("file"), before)
    }

    func testExpectedFileIdentityRejectsReplacedFileEvenWithSameBytes() throws {
        let fixture = try Fixture(); defer { fixture.close() }
        try fixture.write("file", Data("same".utf8))
        let name = Data("file".utf8)
        let expectedIdentity = try ProjectContentPOSIXFileSystem().metadata(at: name, in: fixture.fd).identity.fileIdentity
        try FileManager.default.moveItem(at: fixture.url.appendingPathComponent("file"), to: fixture.url.appendingPathComponent("original"))
        try fixture.write("file", Data("same".utf8))
        XCTAssertThrowsError(try NativeProjectCheckpointFiles.capture(root: fixture.fd, expectedRoot: fixture.identity,
            path: fixture.path("file"), expectedFileIdentity: expectedIdentity))
    }

    func testRejectsOversizedFilesAndCancellationBeforePublication() throws {
        let fixture = try Fixture(); defer { fixture.close() }
        try fixture.write("large", Data(repeating: 0, count: NativeProjectCheckpointFiles.maximumFileBytes + 1))
        XCTAssertThrowsError(try fixture.capture("large"))
        try fixture.write("file", Data("before".utf8))
        let target = try fixture.capture("file")
        try fixture.write("file", Data("current".utf8))
        let expected = try fixture.capture("file")
        XCTAssertThrowsError(try NativeProjectCheckpointFiles.restore(root: fixture.fd, expectedRoot: fixture.identity,
            target: target, expectedCurrent: expected, check: { throw CancellationError() }))
        XCTAssertEqual(try fixture.read("file"), expected.data)
    }

    private final class Fixture {
        let url: URL
        let fd: Int32
        let identity: ProjectFileIdentity

        init() throws {
            url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("checkpoint-files-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
            identity = try ProjectContentPOSIXFileSystem().metadata(of: fd).identity.fileIdentity
        }
        func close() { Darwin.close(fd); try? FileManager.default.removeItem(at: url) }
        func path(_ name: String) throws -> ProjectRelativePath {
            try .init(components: name.split(separator: "/", omittingEmptySubsequences: false).map { try .init(bytes: Data($0.utf8)) })
        }
        func write(_ name: String, _ bytes: Data, mode: mode_t = 0o600) throws {
            let file = url.appendingPathComponent(name)
            try bytes.write(to: file)
            guard chmod(file.path, mode) == 0 else { throw CocoaError(.fileWriteUnknown) }
        }
        func read(_ name: String) throws -> Data { try Data(contentsOf: url.appendingPathComponent(name)) }
        func read(_ path: ProjectRelativePath) throws -> Data {
            try read(path.components.map { String(decoding: $0.bytes, as: UTF8.self) }.joined(separator: "/"))
        }
        func capture(_ name: String) throws -> NativeProjectCheckpointFile {
            try NativeProjectCheckpointFiles.capture(root: fd, expectedRoot: identity, path: path(name))
        }
        func restore(_ target: NativeProjectCheckpointFile, expected: NativeProjectCheckpointFile,
                     admit: (() -> Int32) throws -> Int32 = { $0() }) throws -> NativeProjectCheckpointFiles.RestoreResult {
            try NativeProjectCheckpointFiles.restore(root: fd, expectedRoot: identity, target: target, expectedCurrent: expected,
                                                      admitPublication: admit)
        }
    }
}
