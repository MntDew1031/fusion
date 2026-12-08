import Foundation
import XCTest
@testable import FusionMac

final class NativeSSHPTYStartupMigrationTests: XCTestCase {
    @MainActor
    func testStartupMigratesTwoLegacyPanesWithoutOpeningEither() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-ssh-boot-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let directory = root.appendingPathComponent("SSH/PersistentTerminals", isDirectory: true)
        let old = try NativeSSHPrivateStorage(directory: directory)
        let id1 = UUID(), id2 = UUID()
        let record1 = NativeSSHPTYRecord(hostID: UUID(), sessionID: String(repeating: "ab", count: 16),
                                         secret: String(repeating: "a1b2", count: 16))
        let record2 = NativeSSHPTYRecord(hostID: UUID(), sessionID: String(repeating: "cd", count: 16),
                                         secret: String(repeating: "a3b4", count: 16))
        try old.write(JSONEncoder().encode(record1), to: NativeSSHPTYRecord.file(id1))
        try old.write(JSONEncoder().encode(record2), to: NativeSSHPTYRecord.file(id2))

        let store = NativeSSHPTYRecordStore(directory: directory, backend: RecordKeychain())
        let device = NativeDeviceServices(rootURL: root, sshPTYRecords: store)
        await device.start()
        XCTAssertEqual(device.state, .ready)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(NativeSSHPTYRecord.file(id1)).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(NativeSSHPTYRecord.file(id2)).path))
        XCTAssertTrue(try store.load(id1) == record1)
        XCTAssertTrue(try store.load(id2) == record2)
        XCTAssertEqual(try store.migrateLegacyRecords().migrated, 0)
    }

    func testSweepRetainsTheLegacyFileIfKeychainRefusesIt() throws {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-ssh-refused-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let directory = root.appendingPathComponent("SSH/PersistentTerminals", isDirectory: true)
        let backend = RecordKeychain()
        let store = NativeSSHPTYRecordStore(directory: directory, backend: backend)
        XCTAssertEqual(try store.migrateLegacyRecords().migrated, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))

        let storage = try NativeSSHPrivateStorage(directory: directory)
        let record = NativeSSHPTYRecord(hostID: UUID(), sessionID: String(repeating: "ab", count: 16),
                                        secret: String(repeating: "a1b2", count: 16))
        let name = NativeSSHPTYRecord.file(UUID())
        let bytes = try JSONEncoder().encode(record)
        try storage.write(bytes, to: name)
        backend.failWrites()

        let result = try store.migrateLegacyRecords()
        XCTAssertEqual(result.migrated, 0)
        XCTAssertEqual(result.refused, 1)
        XCTAssertTrue(try storage.read(name) == bytes)
    }
}
