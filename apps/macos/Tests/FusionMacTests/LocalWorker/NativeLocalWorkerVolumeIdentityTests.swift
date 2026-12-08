import Darwin
import XCTest
@testable import FusionMac

final class NativeLocalWorkerVolumeIdentityTests: XCTestCase {
    func testDirectoryAndChildDescriptorsReportTheSameVolume() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("fusion-volume-\(UUID().uuidString)", isDirectory: true)
        let child = root.appendingPathComponent("child")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data("fixture".utf8).write(to: child)
        defer { try? FileManager.default.removeItem(at: root) }

        let directory = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(directory, 0)
        defer { Darwin.close(directory) }
        let file = openat(directory, "child", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(file, 0)
        defer { Darwin.close(file) }

        XCTAssertEqual(
            try NativeLocalWorkerVolumeIdentity.read(from: directory),
            try NativeLocalWorkerVolumeIdentity.read(from: file)
        )
    }

    func testClosedDescriptorFailsClosed() throws {
        let descriptor = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        XCTAssertEqual(Darwin.close(descriptor), 0)
        XCTAssertThrowsError(try NativeLocalWorkerVolumeIdentity.read(from: descriptor))
    }
}
