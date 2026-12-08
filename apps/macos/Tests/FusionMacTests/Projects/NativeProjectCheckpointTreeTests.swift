import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeProjectCheckpointTreeTests: XCTestCase {
    private func withDirectory(_ body: (Int32) throws -> Void) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("checkpoint-tree-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: url) }
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { Darwin.close(fd) }
        try body(fd)
    }

    func testNestedEmptyAndBinaryFilesRoundTripWithModesAndGroup() throws {
        try withDirectory { source in
            XCTAssertEqual(try NativeProjectCheckpointTree.capture(directory: source, check: {}), try NativeProjectCheckpointTree.empty())
            XCTAssertEqual(mkdirat(source, "folder", 0o700), 0)
            let folder = openat(source, "folder", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            defer { Darwin.close(folder) }
            XCTAssertEqual(mkdirat(folder, "empty", 0o700), 0)
            let file = openat(folder, "file\nbin", O_CREAT | O_EXCL | O_RDWR, 0o600)
            defer { Darwin.close(file) }
            let content = Data([0, 255, 1, 13, 10])
            XCTAssertEqual(content.withUnsafeBytes { write(file, $0.baseAddress, $0.count) }, content.count)
            XCTAssertEqual(fchmod(file, 0o751), 0)
            XCTAssertEqual(fchmod(folder, 0o750), 0)
            let image = try NativeProjectCheckpointTree.capture(directory: source, check: {})
            XCTAssertTrue(NativeProjectCheckpointTree.valid(image))
            let metrics = try NativeProjectCheckpointTree.metrics(image)
            XCTAssertEqual(metrics.entries, 4)
            XCTAssertEqual(metrics.bytes, content.count)
            try withDirectory { destination in
                try NativeProjectCheckpointTree.populate(image, directory: destination, check: {})
                let fs = ProjectContentPOSIXFileSystem()
                let restoredFolder = try fs.openDirectory(at: Data("folder".utf8), in: destination)
                defer { fs.close(restoredFolder) }
                let restored = try fs.openFile(at: Data("file\nbin".utf8), in: restoredFolder)
                defer { fs.close(restored) }
                var original = stat(), actual = stat()
                XCTAssertEqual(fstat(file, &original), 0)
                XCTAssertEqual(fstat(restored, &actual), 0)
                XCTAssertEqual(actual.st_gid, original.st_gid)
                XCTAssertEqual(actual.st_mode & 0o777, 0o751)
                XCTAssertEqual(try fs.metadata(of: restoredFolder).mode & 0o777, 0o750)
                XCTAssertEqual(try fs.read(restored, offset: 0, count: 6), content)
                XCTAssertTrue(try fs.metadata(at: Data("empty".utf8), in: restoredFolder).identity.isDirectory)
                XCTAssertEqual(try NativeProjectCheckpointTree.capture(directory: destination, check: {}), image)
                XCTAssertThrowsError(try NativeProjectCheckpointTree.populate(image, directory: destination, check: {}))
            }
        }
    }

    func testRefusesReservedNamesLinksFIFOAndUnrepresentableMetadata() throws {
        try withDirectory { root in
            for name in [".GIT", ".Fusion-checkpoint"] {
                XCTAssertEqual(mkdirat(root, name, 0o700), 0)
                XCTAssertThrowsError(try NativeProjectCheckpointTree.capture(directory: root, check: {}))
                XCTAssertEqual(unlinkat(root, name, AT_REMOVEDIR), 0)
            }
            let file = openat(root, "file", O_CREAT | O_EXCL | O_RDWR, 0o600)
            defer { Darwin.close(file) }
            XCTAssertEqual(symlinkat("file", root, "link"), 0)
            XCTAssertThrowsError(try NativeProjectCheckpointTree.capture(directory: root, check: {}))
            XCTAssertEqual(unlinkat(root, "link", 0), 0)
            XCTAssertEqual(linkat(root, "file", root, "another", 0), 0)
            XCTAssertThrowsError(try NativeProjectCheckpointTree.capture(directory: root, check: {}))
            XCTAssertEqual(unlinkat(root, "another", 0), 0)
            XCTAssertEqual(mkfifoat(root, "pipe", 0o600), 0)
            XCTAssertThrowsError(try NativeProjectCheckpointTree.capture(directory: root, check: {}))
            XCTAssertEqual(unlinkat(root, "pipe", 0), 0)
            var byte: UInt8 = 1
            XCTAssertEqual(fsetxattr(file, "org.example.checkpoint", &byte, 1, 0, 0), 0)
            XCTAssertThrowsError(try NativeProjectCheckpointTree.capture(directory: root, check: {}))
        }
    }

    func testReplacedAncestorStopsPopulateBeforeWritingThroughDetachedDescriptor() throws {
        try withDirectory { source in
            XCTAssertEqual(mkdirat(source, "folder", 0o700), 0)
            let fd = openat(source, "folder/file", O_CREAT | O_EXCL | O_RDWR, 0o600)
            defer { Darwin.close(fd) }
            var byte: UInt8 = 3
            XCTAssertEqual(write(fd, &byte, 1), 1)
            let image = try NativeProjectCheckpointTree.capture(directory: source, check: {})
            try withDirectory { destination in
                var replaced = false
                XCTAssertThrowsError(try NativeProjectCheckpointTree.populate(image, directory: destination) {
                    var file = stat()
                    guard !replaced, fstatat(destination, "folder/file", &file, AT_SYMLINK_NOFOLLOW) == 0 else { return }
                    replaced = true
                    XCTAssertEqual(renameat(destination, "folder", destination, "detached"), 0)
                    XCTAssertEqual(mkdirat(destination, "folder", 0o700), 0)
                })
                XCTAssertTrue(replaced)
                var file = stat()
                XCTAssertEqual(fstatat(destination, "detached/file", &file, AT_SYMLINK_NOFOLLOW), 0)
                XCTAssertEqual(file.st_size, 0)
                XCTAssertEqual(fstatat(destination, "folder/file", &file, AT_SYMLINK_NOFOLLOW), -1)
                XCTAssertEqual(errno, ENOENT)
            }
        }
    }

    func testRefusesOversizedTreeWithoutReturningPartialImage() throws {
        try withDirectory { directory in
            for index in 0..<128 {
                let fd = openat(directory, "f\(index)", O_CREAT | O_EXCL | O_RDWR, 0o600)
                XCTAssertGreaterThanOrEqual(fd, 0)
                Darwin.close(fd)
            }
            XCTAssertThrowsError(try NativeProjectCheckpointTree.capture(directory: directory, check: {})) {
                XCTAssertEqual($0 as? NativeProjectCheckpointFiles.Failure, .tooLarge)
            }
        }
        try withDirectory { directory in
            let fd = openat(directory, "large", O_CREAT | O_EXCL | O_RDWR, 0o600)
            defer { Darwin.close(fd) }
            XCTAssertEqual(ftruncate(fd, off_t(NativeProjectCheckpointFiles.maximumFileBytes + 1)), 0)
            XCTAssertThrowsError(try NativeProjectCheckpointTree.capture(directory: directory, check: {})) {
                XCTAssertEqual($0 as? NativeProjectCheckpointFiles.Failure, .tooLarge)
            }
        }
    }
}
