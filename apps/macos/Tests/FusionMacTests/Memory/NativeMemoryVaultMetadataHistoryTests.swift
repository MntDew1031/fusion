import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeMemoryVaultMetadataHistoryTests: XCTestCase {
    private final class ProvenanceFixture: @unchecked Sendable {
        private let lock = NSLock()
        private var identity: (dev_t, ino_t)?
        private var reads = 0
        let changed = Data([1, 2, 3])

        func activate(_ file: String) throws {
            var value = stat()
            guard lstat(file, &value) == 0 else { throw NativeMemoryVault.Failure.unavailable }
            lock.withLock { identity = (value.st_dev, value.st_ino) }
        }

        func snapshot(_ fd: Int32) -> Data? {
            var value = stat()
            guard fstat(fd, &value) == 0 else { return nil }
            return lock.withLock {
                guard let identity, identity.0 == value.st_dev, identity.1 == value.st_ino else { return nil }
                reads += 1
                return changed
            }
        }

        var readCount: Int { lock.withLock { reads } }
    }

    private func fixture() throws -> URL {
        let url = URL(fileURLWithPath: "/private/tmp/fusion-vault313-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func assertConcurrentChangeRefused(
        change: @escaping @Sendable (String) throws -> Void,
        verify: (String) throws -> Void,
        provenanceOverride: (@Sendable (Int32) -> Data?)? = nil
    ) async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "shared/Note.md"
        let file = root.appendingPathComponent(path).path
        let vault = try NativeMemoryVault(url: root, beforeExchange: { changed in
            XCTAssertEqual(changed, path)
            try change(file)
        }, provenanceOverride: provenanceOverride)
        let initial = try await vault.save(path, text: "original", expectedHash: nil)
        XCTAssertEqual(chmod(file, 0o644), 0)
        do {
            _ = try await vault.save(path, text: "replacement", expectedHash: initial.hash)
            XCTFail("Save accepted a security metadata change after its final precheck")
        } catch NativeMemoryVault.Failure.conflict {}
        try verify(file)
        XCTAssertEqual(try String(contentsOfFile: file, encoding: .utf8), "original")
        let history = root.appendingPathComponent(".fusion-native-vault/history")
        let noteFolder = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: history, includingPropertiesForKeys: nil).first)
        let capsule = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: noteFolder, includingPropertiesForKeys: nil).first)
        XCTAssertEqual(try String(contentsOf: capsule.appendingPathComponent("note"), encoding: .utf8), "replacement")
        XCTAssertFalse(FileManager.default.fileExists(atPath: capsule.appendingPathComponent("destination").path))
    }

    func testModeChangeImmediatelyBeforeExchangeRefusesAndKeepsRestrictions() async throws {
        try await assertConcurrentChangeRefused(change: { file in
            XCTAssertEqual(chmod(file, 0o600), 0)
        }, verify: { file in
            var value = stat()
            XCTAssertEqual(lstat(file, &value), 0)
            XCTAssertEqual(value.st_mode & 0o777, 0o600)
        })
    }

    func testFlagsChangeImmediatelyBeforeExchangeRefusesAndKeepsFlags() async throws {
        try await assertConcurrentChangeRefused(change: { file in
            XCTAssertEqual(chflags(file, UInt32(UF_HIDDEN)), 0)
        }, verify: { file in
            var value = stat()
            XCTAssertEqual(lstat(file, &value), 0)
            XCTAssertEqual(value.st_flags, UInt32(UF_HIDDEN))
        })
    }

    func testACLChangeImmediatelyBeforeExchangeRefusesAndKeepsACL() async throws {
        try await assertConcurrentChangeRefused(change: { file in
            let command = Process()
            command.executableURL = URL(fileURLWithPath: "/bin/chmod")
            command.arguments = ["+a", "user:\(NSUserName()) deny write", file]
            try command.run()
            command.waitUntilExit()
            XCTAssertEqual(command.terminationStatus, 0)
        }, verify: { file in
            let acl = try XCTUnwrap(acl_get_file(file, ACL_TYPE_EXTENDED))
            defer { acl_free(UnsafeMutableRawPointer(acl)) }
            var entry: acl_entry_t?
            XCTAssertEqual(acl_get_entry(acl, ACL_FIRST_ENTRY.rawValue, &entry), 0)
        })
    }

    func testExtendedAttributeChangeImmediatelyBeforeExchangeRefusesAndKeepsAttribute() async throws {
        try await assertConcurrentChangeRefused(change: { file in
            let bytes: [UInt8] = [1, 2, 3]
            XCTAssertEqual(bytes.withUnsafeBytes { setxattr(file, "com.fusion.fixture", $0.baseAddress, $0.count, 0, 0) }, 0)
        }, verify: { file in
            var bytes = [UInt8](repeating: 0, count: 3)
            XCTAssertEqual(getxattr(file, "com.fusion.fixture", &bytes, bytes.count, 0, 0), 3)
            XCTAssertEqual(bytes, [1, 2, 3])
        })
    }
    func testDifferentSourceAndStageProvenanceDoesNotBlockSaveOrRevision() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let provenance = ProvenanceFixture()
        let vault = try NativeMemoryVault(url: root, provenanceOverride: { provenance.snapshot($0) })
        let path = "shared/Note.md"
        _ = try await vault.save(path, text: "original", expectedHash: nil)
        let opened = try await vault.read(path)
        // Only this inode receives synthetic provenance. A replacement stage has
        // a different inode; no protected attribute or macOS service is changed.
        try provenance.activate(root.appendingPathComponent(path).path)
        let current = try await vault.read(path)
        XCTAssertEqual(current.revision, opened.revision)
        let saved = try await vault.save(path, text: "replacement", expectedHash: opened.hash,
                                         expectedRevision: opened.revision)
        XCTAssertEqual(saved.text, "replacement")
        XCTAssertEqual(provenance.readCount, 0, "Current writes do not depend on OS provenance")
        let history = try await vault.history(path)
        let revision = try await vault.readRevision(path, id: XCTUnwrap(history.first).id)
        XCTAssertEqual(revision.text, "original")
    }

    func testProvenanceChangeImmediatelyBeforeExchangeSucceeds() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let provenance = ProvenanceFixture()
        let path = "shared/Note.md"
        let file = root.appendingPathComponent(path).path
        let vault = try NativeMemoryVault(url: root, beforeExchange: { changed in
            XCTAssertEqual(changed, path)
            try provenance.activate(file)
        }, provenanceOverride: { provenance.snapshot($0) })
        let original = try await vault.save(path, text: "original", expectedHash: nil)
        let saved = try await vault.save(path, text: "replacement", expectedHash: original.hash)
        XCTAssertEqual(saved.text, "replacement")
        XCTAssertEqual(try String(contentsOfFile: file, encoding: .utf8), "replacement")
        let history = try await vault.history(path)
        XCTAssertEqual(history.count, 1)
        let archived = try await vault.readRevision(path, id: XCTUnwrap(history.first).id)
        XCTAssertEqual(archived.text, "original")
    }

    func testVersionOneHistoryKeepsLegacyValidationAndVersionTwoSurvivesRestart() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let provenance = Data([7, 8, 9])
        let vault = try NativeMemoryVault(url: root, provenanceOverride: { _ in provenance })
        let path = "shared/Note.md"
        let original = try await vault.save(path, text: "original", expectedHash: nil)
        _ = try await vault.save(path, text: "replacement", expectedHash: original.hash)
        let historyRoot = root.appendingPathComponent(".fusion-native-vault/history")
        let noteFolder = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: historyRoot,
            includingPropertiesForKeys: nil).first)
        let capsule = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: noteFolder,
            includingPropertiesForKeys: nil).first)
        let receiptURL = capsule.appendingPathComponent("destination")
        let noteURL = capsule.appendingPathComponent("note")
        var receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: receiptURL)) as? [String: Any])
        XCTAssertEqual(receipt["version"] as? Int, 2)
        let restarted = try NativeMemoryVault(url: root, provenanceOverride: { _ in Data([10]) })
        let currentHistory = try await restarted.history(path)
        XCTAssertEqual(currentHistory.count, 1)
        let currentRevision = try await restarted.readRevision(path, id: XCTUnwrap(currentHistory.first).id)
        XCTAssertEqual(currentRevision.text, "original")

        // Reproduce the exact v1 on-disk receipt; only fixture JSON is changed.
        var value = stat()
        XCTAssertEqual(lstat(noteURL.path, &value), 0)
        let fingerprint = "\(value.st_dev):\(value.st_ino):\(value.st_gen):\(value.st_mode):\(value.st_uid):\(value.st_gid):\(value.st_flags):\(value.st_size):\(value.st_mtimespec.tv_sec):\(value.st_mtimespec.tv_nsec):\(value.st_ctimespec.tv_sec):\(value.st_ctimespec.tv_nsec):\(provenance.base64EncodedString())"
        receipt["version"] = 1
        receipt["revision"] = SHA256.hash(data: Data(fingerprint.utf8)).map { String(format: "%02x", $0) }.joined()
        try JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys]).write(to: receiptURL)
        let legacy = try NativeMemoryVault(url: root, provenanceOverride: { _ in provenance })
        let legacyHistory = try await legacy.history(path)
        XCTAssertEqual(legacyHistory.count, 1)
        let legacyRevision = try await legacy.readRevision(path, id: XCTUnwrap(legacyHistory.first).id)
        XCTAssertEqual(legacyRevision.text, "original")
        // Old receipts retain their full legacy fingerprint authentication.
        XCTAssertEqual(chmod(noteURL.path, 0o644), 0)
        let changedHistory = try await legacy.history(path)
        XCTAssertTrue(changedHistory.isEmpty)
    }

    func testGroupChangeImmediatelyBeforeExchangeRefusesAndKeepsGroup() async throws {
        var groups = [gid_t](repeating: 0, count: Int(getgroups(0, nil)))
        XCTAssertGreaterThan(getgroups(Int32(groups.count), &groups), 0)
        let group = try XCTUnwrap(groups.first { $0 != getegid() })
        try await assertConcurrentChangeRefused(change: { file in
            XCTAssertEqual(chown(file, uid_t.max, group), 0)
        }, verify: { file in
            var value = stat()
            XCTAssertEqual(lstat(file, &value), 0)
            XCTAssertEqual(value.st_gid, group)
        })
    }

    func testPermissionChangeSinceOpenRefusesEvenWhenContentIsUnchanged() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = try NativeMemoryVault(url: root)
        let path = "shared/Note.md"
        _ = try await vault.save(path, text: "original", expectedHash: nil)
        let file = root.appendingPathComponent(path).path
        XCTAssertEqual(chmod(file, 0o644), 0)
        let opened = try await vault.read(path)
        XCTAssertEqual(chmod(file, 0o600), 0)
        do {
            _ = try await vault.save(path, text: opened.text, expectedHash: opened.hash, expectedRevision: opened.revision)
            XCTFail("Save ignored a permission-only edit since opening")
        } catch NativeMemoryVault.Failure.conflict {}
        var value = stat()
        XCTAssertEqual(lstat(file, &value), 0)
        XCTAssertEqual(value.st_mode & 0o777, 0o600)
        let reloaded = try await vault.read(path)
        _ = try await vault.save(path, text: "after reload", expectedHash: reloaded.hash, expectedRevision: reloaded.revision)
    }

    func testHistoryIsBoundedAcrossRestartAndRecoveryContainsOnlyDeletedItems() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "shared/Note.md"
        var vault = try NativeMemoryVault(url: root)
        var note = try await vault.save(path, text: "version 0", expectedHash: nil)
        _ = try await vault.save("shared/Deleted.md", text: "deleted item", expectedHash: nil)
        try await vault.remove("shared/Deleted.md")
        for index in 1...24 {
            if index == 6 {
                let existing = try await vault.history(path)
                XCTAssertEqual(existing.count, 5, "Existing saved versions survive the limit change")
                vault = try NativeMemoryVault(url: root)
            }
            note = try await vault.save(path, text: "version \(index)", expectedHash: note.hash)
        }
        let history = root.appendingPathComponent(".fusion-native-vault/history")
        let folders = try FileManager.default.contentsOfDirectory(at: history, includingPropertiesForKeys: nil)
        let noteFolder = try XCTUnwrap(folders.first)
        let capsules = try FileManager.default.contentsOfDirectory(at: noteFolder, includingPropertiesForKeys: nil)
        XCTAssertEqual(capsules.count, 20)
        let texts = try Set(capsules.map { try String(contentsOf: $0.appendingPathComponent("note"), encoding: .utf8) })
        XCTAssertEqual(texts, Set((4...23).map { "version \($0)" }))
        let versions = try await vault.history(path)
        XCTAssertEqual(versions.count, 20, "History list stays bounded after 25 actual saves")
        let oldest = try XCTUnwrap(versions.last)
        let oldestRevision = try await vault.readRevision(path, id: oldest.id)
        XCTAssertEqual(oldestRevision.text, "version 4")
        _ = try await vault.restoreRevision(path, id: oldest.id, expectedHash: note.hash)
        let restoredLongHistory = try await vault.read(path)
        XCTAssertEqual(restoredLongHistory.text, "version 4")
        let restoredHistory = try await vault.history(path)
        XCTAssertEqual(restoredHistory.count, 20)
        let recovery = try await vault.recovery()
        XCTAssertEqual(recovery.map(\.path), ["shared/Deleted.md"])
        try await vault.recover(XCTUnwrap(recovery.first))
        let restored = try await vault.read("shared/Deleted.md")
        XCTAssertEqual(restored.text, "deleted item")
        try await vault.remove(path)
        let deletedHistory = try await vault.history(path)
        XCTAssertEqual(deletedHistory.count, 20)
        let deletedVersion = try XCTUnwrap(deletedHistory.first { $0.id.hasPrefix("deleted-") })
        _ = try await vault.restoreRevision(path, id: deletedVersion.id, expectedHash: nil)
        let recoveredLongHistoryNote = try await vault.read(path)
        XCTAssertEqual(recoveredLongHistoryNote.text, "version 4")
    }

    func testPruningLeavesModifiedForeignAndLegacyArtifactsUntouched() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = try NativeMemoryVault(url: root)
        let path = "shared/Note.md"
        var note = try await vault.save(path, text: "version 0", expectedHash: nil)
        note = try await vault.save(path, text: "version 1", expectedHash: note.hash)
        let home = root.appendingPathComponent(".fusion-native-vault")
        let history = home.appendingPathComponent("history")
        let noteFolder = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: history, includingPropertiesForKeys: nil).first)
        let modified = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: noteFolder, includingPropertiesForKeys: nil).first)
        try Data("outside edit to old copy".utf8).write(to: modified.appendingPathComponent("note"))
        note = try await vault.save(path, text: "version 2", expectedHash: note.hash)
        let permissionChanged = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: noteFolder,
            includingPropertiesForKeys: nil).first { $0 != modified })
        XCTAssertEqual(chmod(permissionChanged.appendingPathComponent("note").path, 0o644), 0)
        let foreign = noteFolder.appendingPathComponent("save-" + UUID().uuidString.lowercased())
        let legacy = home.appendingPathComponent("save-" + UUID().uuidString.lowercased())
        for folder in [foreign, legacy] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data("unowned".utf8).write(to: folder.appendingPathComponent("note"))
        }
        for index in 3...10 {
            note = try await vault.save(path, text: "version \(index)", expectedHash: note.hash)
        }
        XCTAssertEqual(try String(contentsOf: modified.appendingPathComponent("note"), encoding: .utf8), "outside edit to old copy")
        XCTAssertEqual(try String(contentsOf: permissionChanged.appendingPathComponent("note"), encoding: .utf8), "version 1")
        for folder in [foreign, legacy] {
            XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("note"), encoding: .utf8), "unowned")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(at: noteFolder, includingPropertiesForKeys: nil).count, 11)
        let recovery = try await vault.recovery()
        XCTAssertTrue(recovery.isEmpty)
    }

}
