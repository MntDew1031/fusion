import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class ProjectReaderRootLeaseTests: XCTestCase {
    func testRuntimeIdentityHasDeterministicBytesAndSeparatesObjects() throws {
        var metadata = Darwin.stat()
        metadata.st_dev = 7
        metadata.st_ino = 9
        metadata.st_gen = 3
        metadata.st_mode = mode_t(S_IFDIR) | 0o700
        let identity = try ProjectDescriptorIdentity(metadata: metadata)
        XCTAssertTrue(identity.isDirectory)
        XCTAssertEqual(identity.device, 7)
        XCTAssertEqual(identity.fileIdentity.bytes, Data([
            1, 7, 0, 0, 0, 9, 0, 0, 0, 0, 0, 0, 0, 3, 0, 0, 0, 0, 64,
        ]))
        XCTAssertFalse(identity.description.contains("7"))

        metadata.st_mode = mode_t(S_IFDIR) | 0o755
        metadata.st_size = 500
        metadata.st_mtimespec.tv_sec = 123
        XCTAssertEqual(try ProjectDescriptorIdentity(metadata: metadata), identity)
        metadata.st_gen += 1
        XCTAssertNotEqual(try ProjectDescriptorIdentity(metadata: metadata), identity)
        metadata.st_gen -= 1
        metadata.st_ino += 1
        XCTAssertNotEqual(try ProjectDescriptorIdentity(metadata: metadata), identity)
        metadata.st_ino -= 1
        metadata.st_dev += 1
        XCTAssertNotEqual(try ProjectDescriptorIdentity(metadata: metadata), identity)
        metadata.st_dev -= 1
        metadata.st_mode = mode_t(S_IFREG) | 0o700
        XCTAssertFalse(try ProjectDescriptorIdentity(metadata: metadata).isDirectory)
        XCTAssertNotEqual(try ProjectDescriptorIdentity(metadata: metadata), identity)
    }

    func testReadInspectsExistingDescriptorWithoutOwningOrClosingIt() throws {
        let fixture = try ProjectDirectoryFixture()
        defer { try? fixture.remove() }
        let budget = ProjectResourceBudget()
        let reservation = try budget.reserve([.init(.fileDescriptor)])
        let fd = fixture.root.withUnsafeFileSystemRepresentation {
            $0.map { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) } ?? -1
        }
        XCTAssertGreaterThanOrEqual(fd, 0)
        guard fd >= 0 else { reservation.release(); return }
        defer { Darwin.close(fd); reservation.release() }
        let first = try ProjectDescriptorIdentity.read(fd)
        XCTAssertTrue(first.isDirectory)
        XCTAssertEqual(try ProjectDescriptorIdentity.read(fd), first)
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 1)
        XCTAssertNotEqual(Darwin.fcntl(fd, F_GETFD), -1)
    }

    func testInvalidDescriptorFailsWithoutPathOrSystemErrorDisclosure() {
        XCTAssertThrowsError(try ProjectDescriptorIdentity.read(-1)) { error in
            XCTAssertEqual(error as? ProjectError, .permissionLost)
        }
    }

    func testDeviceRebindComparisonRelaxesOnlyTheExpectedPriorDevice() throws {
        var persistedMetadata = Darwin.stat()
        persistedMetadata.st_dev = 17
        persistedMetadata.st_ino = 23
        persistedMetadata.st_gen = 5
        persistedMetadata.st_mode = mode_t(S_IFDIR) | 0o700
        let persisted = try ProjectDescriptorIdentity(metadata: persistedMetadata).fileIdentity

        var currentMetadata = persistedMetadata
        currentMetadata.st_dev = 19
        let current = try ProjectDescriptorIdentity(metadata: currentMetadata).fileIdentity
        XCTAssertEqual(ProjectDescriptorIdentity.device(in: persisted), 17)
        XCTAssertTrue(ProjectDescriptorIdentity.matchesExceptDevice(
            persisted: persisted,
            current: current,
            expectedPriorDevice: 17
        ))
        XCTAssertFalse(ProjectDescriptorIdentity.matchesExceptDevice(
            persisted: persisted,
            current: current,
            expectedPriorDevice: 18
        ))

        currentMetadata.st_ino += 1
        XCTAssertFalse(ProjectDescriptorIdentity.matchesExceptDevice(
            persisted: persisted,
            current: try ProjectDescriptorIdentity(metadata: currentMetadata).fileIdentity,
            expectedPriorDevice: 17
        ))
        currentMetadata = persistedMetadata
        currentMetadata.st_dev = 19
        currentMetadata.st_gen += 1
        XCTAssertFalse(ProjectDescriptorIdentity.matchesExceptDevice(
            persisted: persisted,
            current: try ProjectDescriptorIdentity(metadata: currentMetadata).fileIdentity,
            expectedPriorDevice: 17
        ))
        currentMetadata = persistedMetadata
        currentMetadata.st_dev = 19
        currentMetadata.st_mode = mode_t(S_IFREG) | 0o700
        XCTAssertFalse(ProjectDescriptorIdentity.matchesExceptDevice(
            persisted: persisted,
            current: try ProjectDescriptorIdentity(metadata: currentMetadata).fileIdentity,
            expectedPriorDevice: 17
        ))

        var unsupportedBytes = persisted.bytes
        unsupportedBytes[unsupportedBytes.startIndex] = 2
        let unsupported = try ProjectFileIdentity(bytes: unsupportedBytes)
        XCTAssertNil(ProjectDescriptorIdentity.device(in: unsupported))
        XCTAssertFalse(ProjectDescriptorIdentity.matchesExceptDevice(
            persisted: unsupported,
            current: current,
            expectedPriorDevice: 17
        ))
        XCTAssertFalse(ProjectDescriptorIdentity.matchesExceptDevice(
            persisted: try ProjectFileIdentity(bytes: Data([1, 17])),
            current: current,
            expectedPriorDevice: 17
        ))
    }
}
