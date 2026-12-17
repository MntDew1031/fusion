import Foundation
import XCTest
@testable import FusionMac

final class NativeMemoryVaultTransferTests: XCTestCase {
    private func fixture() throws -> URL {
        let url = FusionTestHomeVolume.baseDirectory
            .appendingPathComponent("fusion-vault318-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    func testEveryWebFileTypeImportsEditsSearchesKeepsHistoryAndExports() async throws {
        let source = try fixture(), destination = try fixture()
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: destination) }
        let original = try NativeMemoryVault(url: source)
        let extensions = ["md", "txt", "json", "yaml", "yml"]
        for ext in extensions {
            _ = try await original.save("shared/Note.\(ext)", text: "initial \(ext)", expectedHash: nil)
        }
        let archive = try NativeMemoryVaultPortability.decode(await original.exportArchive(includeHistory: false))
        let imported = try NativeMemoryVault(url: destination)
        let preview = try await imported.previewArchive(archive, mappings: [], includeHistory: true)
        XCTAssertEqual(Set(preview.documents.map(\.path)), Set(extensions.map { "shared/Note.\($0)" }))
        try await imported.applyImport(preview)
        for ext in extensions {
            let path = "shared/Note.\(ext)"
            let current = try await imported.read(path)
            XCTAssertEqual(current.text, "initial \(ext)")
            let edited = try await imported.save(path, text: "find-me-\(ext)", expectedHash: current.hash)
            XCTAssertEqual(edited.text, "find-me-\(ext)")
            let versions = try await imported.history(path)
            let matches = try await imported.search("find-me-\(ext)")
            XCTAssertEqual(versions.count, 1)
            XCTAssertTrue(matches.contains(where: { $0.path == path }))
        }
        let exported = try NativeMemoryVaultPortability.decode(await imported.exportArchive(includeHistory: true))
        XCTAssertEqual(Set(exported.documents.map(\.path)), Set(extensions.map { "shared/Note.\($0)" }))
        XCTAssertEqual(exported.history?.count, 5)
    }

    func testPortableHistoryRoundTripAndBoundary() async throws {
        let source = try fixture(), destination = try fixture()
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: destination) }
        let vault = try NativeMemoryVault(url: source)
        try await vault.makeFolder("shared/Nested")
        let path = "shared/Nested/Note.md"
        var note = try await vault.save(path, text: "first", expectedHash: nil)
        for index in 0..<24 { note = try await vault.save(path, text: "update \(index)", expectedHash: note.hash) }
        try Data("PRIVATE_OUTSIDE".utf8).write(to: source.appendingPathComponent("Outside.md"))
        try Data("PRIVATE_BOOKMARK_/Users/example/secret".utf8)
            .write(to: source.appendingPathComponent(".fusion-native-vault/bookmark"))
        try FileManager.default.createSymbolicLink(at: source.appendingPathComponent("shared/secret.md"),
            withDestinationURL: source.appendingPathComponent("Outside.md"))
        let encoded = try await vault.exportArchive(includeHistory: true)
        let serialized = String(decoding: encoded, as: UTF8.self)
        for forbidden in ["PRIVATE_OUTSIDE", "PRIVATE_BOOKMARK", "/Users/example", ".fusion-native-vault", "destination", "secret.md"] {
            XCTAssertFalse(serialized.contains(forbidden))
        }
        let archive = try NativeMemoryVaultPortability.decode(encoded)
        XCTAssertEqual(archive.stats.revisions, 20)
        let noHistory = try await vault.exportArchive(includeHistory: false)
        XCTAssertNil(try NativeMemoryVaultPortability.decode(noHistory).history)
        let target = try NativeMemoryVault(url: destination)
        let preview = try await target.previewArchive(archive, mappings: [], includeHistory: true)
        XCTAssertEqual(preview.documents.map(\.path), [path])
        XCTAssertEqual(preview.revisions.first?.revisions.count, 20)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("shared").path))
        try await target.applyImport(preview)
        let actual = try await target.read(path)
        XCTAssertEqual(actual.text, note.text)
        let versions = try await target.history(path)
        XCTAssertEqual(versions.count, 20)
        let restored = try await target.readRevision(path, id: try XCTUnwrap(versions.first).id)
        XCTAssertEqual(restored.text, "update 22")
        let differing = try await target.save(path, text: "unrelated edit", expectedHash: actual.hash)
        let conflict = try await target.previewArchive(archive, mappings: [], includeHistory: true)
        XCTAssertEqual(conflict.conflicts, [path])
        do { try await target.applyImport(conflict); XCTFail("Applied over a reported conflict") }
        catch NativeMemoryVault.Failure.conflict {}
        let afterConflict = try await target.read(path)
        XCTAssertEqual(afterConflict.hash, differing.hash)
    }

    func testForcedFailureAfterFirstPublishRollsBackWithoutChangingExistingFiles() async throws {
        enum Forced: Error { case failure }
        let source = try fixture(), destination = try fixture()
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: destination) }
        let vault = try NativeMemoryVault(url: source)
        _ = try await vault.save("shared/Incoming.md", text: "new", expectedHash: nil)
        _ = try await vault.save("handoffs/Incoming.md", text: "new", expectedHash: nil)
        let archive = try NativeMemoryVaultPortability.decode(await vault.exportArchive(includeHistory: false))
        let target = try NativeMemoryVault(url: destination)
        _ = try await target.save("shared/Original.md", text: "untouched", expectedHash: nil)

        func snapshot() throws -> [String: Data] {
            var values: [String: Data] = [:]
            let entries = FileManager.default.enumerator(at: destination,
                includingPropertiesForKeys: [.isDirectoryKey])!
            for case let path as URL in entries {
                let folder = try path.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
                values[String(path.path.dropFirst(destination.path.count + 1))] = folder ? Data() : try Data(contentsOf: path)
            }
            return values
        }
        let baseline = try snapshot()
        let preview = try await target.previewArchive(archive, mappings: [], includeHistory: true)
        do {
            try await target.applyImport(preview, beforePublish: { if $0 == 1 { throw Forced.failure } })
            XCTFail("Expected the injected failure")
        } catch Forced.failure {}
        XCTAssertEqual(try snapshot(), baseline)
    }

    func testRevokedSelectionCannotApplyReviewedArchive() async throws {
        let source = try fixture(), destination = try fixture()
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: destination) }
        let vault = try NativeMemoryVault(url: source)
        _ = try await vault.save("shared/Note.md", text: "new", expectedHash: nil)
        let archive = try NativeMemoryVaultPortability.decode(await vault.exportArchive(includeHistory: false))
        let lease = NativeMemoryVault.Lease()
        let target = try NativeMemoryVault(url: destination, lease: lease)
        let preview = try await target.previewArchive(archive, mappings: [], includeHistory: true)
        lease.revoke()
        do { try await target.applyImport(preview); XCTFail("A retired preview retained write authority") }
        catch NativeMemoryVault.Failure.unavailable {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
    }
}
