import Foundation
import XCTest
@testable import FusionMac

final class NativeVaultSyncConflictCopiesTests: XCTestCase {
    func testReviewedHostedConflictRetainsBothVersionsAndDoesNotDuplicateOnReplay() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-vault372-conflict-" + UUID().uuidString)
        let notes = root.appendingPathComponent("vault"), witness = root.appendingPathComponent("witness")
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = try NativeMemoryVault(url: notes, importWitnessDirectory: witness)
        let path = "shared/guide.md"
        let local = try await vault.save(path, text: "local version", expectedHash: nil)
        let hosted = "hosted version"
        let review = try makeReview(path: path, localHash: local.hash, hosted: hosted,
            hostedHash: NativeMemoryVaultPortability.digest(hosted))
        let id = UUID()
        let reviewed = try await NativeVaultSyncConflictCopies.preview(for: review, reviewID: id, in: vault)
        XCTAssertEqual(reviewed.documents.count, 1)
        let copyPath = try XCTUnwrap(reviewed.documents.first?.path)
        XCTAssertTrue(copyPath.hasPrefix("shared/Hosted conflicts/"))
        XCTAssertTrue(copyPath.hasSuffix("guide hosted conflict.md"))
        try await vault.applyImport(reviewed)
        let copy = try await vault.read(copyPath)
        let original = try await vault.read(path)
        XCTAssertEqual(original.revision, local.revision)
        XCTAssertEqual(copy.text, hosted)
        let replay = try await NativeVaultSyncConflictCopies.preview(for: review, reviewID: id, in: vault)
        XCTAssertTrue(replay.documents.isEmpty)
        XCTAssertEqual(replay.identical, [copyPath])
    }

    func testUnverifiedHostedConflictHasNoLocalPublication() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-vault372-conflict-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = try NativeMemoryVault(url: root)
        let path = "shared/guide.md"
        let local = try await vault.save(path, text: "local version", expectedHash: nil)
        let review = try makeReview(path: path, localHash: local.hash, hosted: "corrupted",
            hostedHash: NativeMemoryVaultPortability.digest("hosted version"))
        do {
            _ = try await NativeVaultSyncConflictCopies.preview(for: review, reviewID: UUID(), in: vault)
            XCTFail("An unverified hosted response was admitted")
        } catch { XCTAssertEqual(error as? NativeVaultSyncError, .invalidResponse) }
        let entries = try await vault.entries()
        XCTAssertEqual(entries.filter { !$0.isFolder }.map(\.path), [path])
    }

    func testScopeRevocationAfterPublicRenameRollsBackBeforeCommittingWitness() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-vault372-scope-" + UUID().uuidString)
        let selected = root.appendingPathComponent("vault")
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = try NativeMemoryVault(url: selected, importWitnessDirectory: root.appendingPathComponent("witness"))
        let path = "shared/guide.md"
        let local = try await vault.save(path, text: "local", expectedHash: nil)
        let review = try makeReview(path: path, localHash: local.hash, hosted: "hosted",
            hostedHash: NativeMemoryVaultPortability.digest("hosted"))
        let reviewID = UUID()
        try await vault.makeFolder("shared/Hosted conflicts")
        try await vault.makeFolder("shared/Hosted conflicts/" + reviewID.uuidString.lowercased())
        let copies = try await NativeVaultSyncConflictCopies.preview(for: review, reviewID: reviewID, in: vault)
        XCTAssertTrue(copies.directories.isEmpty)
        XCTAssertEqual(copies.documents.count, 1)
        let scope = NativeMemoryVault.Lease()
        let proof = NativeMemoryVault.ImportPublication(lease: scope, deadline: .distantFuture, now: { .now })
        do {
            try await vault.applyImport(copies, importHook: {
                if case .published = $0 { scope.revoke() }
            }, publication: proof)
            XCTFail("Revoked hosted scope was allowed to commit")
        } catch is CancellationError {}
        let entries = try await vault.entries()
        XCTAssertEqual(entries.filter { !$0.isFolder }.map(\.path), [path])
    }

    func testExpiredScopeCannotPublishConflictCopy() async throws {
        let scope = NativeMemoryVault.Lease()
        let proof = NativeMemoryVault.ImportPublication(lease: scope, deadline: .distantPast, now: { .now })
        XCTAssertThrowsError(try proof.active { XCTFail("Expired scope was allowed") }) { error in
            XCTAssertTrue(error is CancellationError)
        }
    }

    private func makeReview(path: String, localHash: String, hosted: String, hostedHash: String) throws
    -> NativeVaultSyncMigrationPreview {
        let response: [String: Any] = [
            "planId": String(repeating: "a", count: 64),
            "items": [["sourcePath": path, "targetPath": path, "status": "conflict", "expectedRevision": NSNull(),
                       "currentRevision": hostedHash, "incomingRevision": localHash, "currentContent": hosted]],
            "counts": ["create": 0, "update": 0, "conflict": 1, "unchanged": 0],
            "directoryConflicts": [], "directories": 0, "workspaceConfigs": 0, "revisions": 0
        ]
        return try JSONDecoder().decode(NativeVaultSyncMigrationPreview.self, from: JSONSerialization.data(withJSONObject: response))
    }
}
