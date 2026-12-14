import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeMemoryPlainMarkdownVaultTests: XCTestCase {
    func testLargeOrdinaryVaultTreeMatchesGalaxyInventory() async throws {
        let fixture = try MarkdownGalaxyFixture()
        defer { fixture.remove() }
        let witness = fixture.root.appendingPathComponent(".test-witness")
        try Data([0xff]).write(to: fixture.root.appendingPathComponent("Invalid.MD"))
        for index in 0..<(3_600 - fixture.notePaths.count - 1) {
            try Data("# Synthetic\n".utf8).write(to: fixture.root.appendingPathComponent("Notes/Note-\(index).md"))
        }
        let before = try names(in: fixture.root)
        let vault = try NativeMemoryVault(url: fixture.root, importWitnessDirectory: witness)
        let tree = try await vault.editorInventory()
        XCTAssertTrue(tree.isPlainMarkdown)
        XCTAssertFalse(tree.fusionFoldersReady)
        XCTAssertFalse(tree.treeCapacityExceeded)

        let selection = try NativeMemoryGalaxySelection.open(fixture.root, profileID: LocalProfileID(), windowID: UUID())
        defer { selection.revoke() }
        let galaxy = try NativeMemoryGalaxySnapshotReader().capture(selection, operation: .init())
        let notes = tree.entries.filter { !$0.isFolder }.map { Data($0.path.utf8) }
        let folders = tree.entries.filter(\.isFolder).map { Data($0.path.utf8) }
        XCTAssertEqual(notes.count, 3_600)
        XCTAssertEqual(notes, galaxy.input.inventory.map { Data($0.path.utf8) })
        XCTAssertEqual(folders, galaxy.input.directories.map { Data($0.utf8) })
        XCTAssertEqual(galaxy.input.parse.omitted.fileTooLarge, 1)
        XCTAssertEqual(galaxy.input.parse.omitted.invalidUTF8, 1)
        XCTAssertEqual(try names(in: fixture.root), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: witness.path))
    }

    func testTreeInventoryNeedsNoAggregateContentReadBudget() async throws {
        let fixture = try ScratchVault()
        defer { fixture.remove() }
        let noteSize = NativeMemoryGalaxyLimits.maximumNoteBytes
        let count = NativeMemoryGalaxyLimits.maximumReadBytes / noteSize + 1
        for index in 0..<count {
            let note = fixture.root.appendingPathComponent("Large-\(index).md")
            try Data().write(to: note)
            // Sparse files exceed Galaxy's aggregate body limit without writing it to disk.
            XCTAssertEqual(truncate(note.path, off_t(noteSize)), 0)
        }
        let vault = try NativeMemoryVault(url: fixture.root, importWitnessDirectory: fixture.witness)
        let tree = try await vault.editorInventory()
        XCTAssertEqual(tree.entries.count, count)
        XCTAssertFalse(tree.treeCapacityExceeded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.witness.path))
    }

    func testPlainRootedReadAndSaveDoNotCreateScopeFolders() async throws {
        let fixture = try ScratchVault()
        defer { fixture.remove() }
        let note = fixture.root.appendingPathComponent("Notes and ideas/Café.MD")
        try FileManager.default.createDirectory(at: note.deletingLastPathComponent(), withIntermediateDirectories: false)
        try Data("original".utf8).write(to: note)
        let lease = NativeMemoryVault.Lease()
        let vault = try NativeMemoryVault(url: fixture.root, lease: lease, importWitnessDirectory: fixture.witness)
        let document = try await vault.readEditorNote("Notes and ideas/Café.MD", plainMarkdown: true)
        XCTAssertEqual(document.text, "original")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.witness.path))
        XCTAssertEqual(try names(in: fixture.root), ["Notes and ideas"])

        do {
            _ = try await vault.read(document.path)
            XCTFail("The scoped API opened an ordinary note.")
        } catch NativeMemoryVault.Failure.invalidPath {}
        let saved = try await vault.saveEditorNote(document.path, text: "changed", expectedHash: document.hash,
                                                   expectedRevision: document.revision, plainMarkdown: true)
        XCTAssertNotEqual(saved.revision, document.revision)
        XCTAssertEqual(saved.text, "changed")
        XCTAssertEqual(try String(contentsOf: note, encoding: .utf8), "changed")
        XCTAssertEqual(try names(in: fixture.root), [".fusion-native-vault", "Notes and ideas"])

        lease.revoke()
        do {
            _ = try await vault.saveEditorNote(saved.path, text: "revoked", expectedHash: saved.hash,
                                               expectedRevision: saved.revision, plainMarkdown: true)
            XCTFail("A revoked lease published an edit.")
        } catch NativeMemoryVault.Failure.unavailable {}
        XCTAssertEqual(try String(contentsOf: note, encoding: .utf8), "changed")
    }

    func testExplicitSetupCreatesThreeFoldersAndLeavesOrdinaryNotesEditable() async throws {
        let fixture = try ScratchVault()
        defer { fixture.remove() }
        let note = fixture.root.appendingPathComponent("Home.md")
        try Data("original".utf8).write(to: note)
        let vault = try NativeMemoryVault(url: fixture.root, importWitnessDirectory: fixture.witness)
        let before = try names(in: fixture.root)
        let original = try await vault.readEditorNote("Home.md", plainMarkdown: true)
        try await vault.setUpFusionFolders()
        XCTAssertEqual(try names(in: fixture.root).subtracting(before), ["shared", "workspaces", "handoffs"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.witness.path))
        let shared = fixture.root.appendingPathComponent("shared/Saved.md")
        try Data("shared".utf8).write(to: shared)
        try await vault.setUpFusionFolders()
        XCTAssertEqual(try String(contentsOf: shared, encoding: .utf8), "shared")

        let mixed = try await vault.editorInventory()
        XCTAssertTrue(mixed.isPlainMarkdown)
        XCTAssertTrue(mixed.fusionFoldersReady)
        XCTAssertEqual(mixed.entries.filter { !$0.isFolder }.map(\.path), ["Home.md", "shared/Saved.md"])
        _ = try await vault.saveEditorNote(original.path, text: "updated", expectedHash: original.hash,
                                           expectedRevision: original.revision, plainMarkdown: true)
        XCTAssertEqual(try String(contentsOf: note, encoding: .utf8), "updated")
    }

    func testSetupPreflightsCollisionsBeforeCreatingAnyFolders() async throws {
        let fixture = try ScratchVault()
        defer { fixture.remove() }
        let outside = fixture.base.appendingPathComponent("Outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        XCTAssertEqual(symlink(outside.path, fixture.root.appendingPathComponent("handoffs").path), 0)
        let vault = try NativeMemoryVault(url: fixture.root, importWitnessDirectory: fixture.witness)
        do {
            try await vault.setUpFusionFolders()
            XCTFail("Setup accepted a symlink as a scope folder.")
        } catch NativeMemoryVault.Failure.conflict {}
        let tree = try await vault.editorInventory()
        XCTAssertFalse(tree.fusionFoldersReady)
        XCTAssertEqual(try names(in: fixture.root), ["handoffs"])
        XCTAssertTrue(try names(in: outside).isEmpty)
    }

    func testAgentWriteRequiresSetupWhenOrdinaryVaultHasNoDestinationScope() async throws {
        let fixture = try ScratchVault()
        defer { fixture.remove() }
        try Data("ordinary".utf8).write(to: fixture.root.appendingPathComponent("Home.md"))
        let vault = try NativeMemoryVault(url: fixture.root, importWitnessDirectory: fixture.witness)
        do {
            _ = try await vault.writeFromAgent("Agent.md", text: "synthetic", expectedHash: nil, destination: "shared")
            XCTFail("An agent write set up a missing scope in an ordinary folder.")
        } catch NativeMemoryVault.Failure.editorSetupRequired {}
        XCTAssertEqual(try names(in: fixture.root), ["Home.md"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.witness.path))

        try await vault.setUpFusionFolders()
        let saved = try await vault.writeFromAgent("Agent.md", text: "synthetic", expectedHash: nil, destination: "shared")
        XCTAssertEqual(saved.path, "shared/Agent.md")
        let tree = try await vault.editorInventory()
        XCTAssertEqual(tree.entries.filter { !$0.isFolder }.map(\.path), ["Home.md", "shared/Agent.md"])
    }

    func testPlainEditorRejectsLinksAndRestoresTheConcurrentEditAtExchange() async throws {
        let fixture = try ScratchVault()
        defer { fixture.remove() }
        let note = fixture.root.appendingPathComponent("Note.md")
        let outside = fixture.base.appendingPathComponent("Outside.md")
        try Data("original".utf8).write(to: note)
        try Data("outside".utf8).write(to: outside)
        XCTAssertEqual(symlink(outside.path, fixture.root.appendingPathComponent("Link.md").path), 0)
        XCTAssertEqual(link(outside.path, fixture.root.appendingPathComponent("Hardlink.md").path), 0)
        let vault = try NativeMemoryVault(url: fixture.root, beforeExchange: { path in
            XCTAssertEqual(path, "Note.md")
            try Data("concurrent edit".utf8).write(to: note)
        }, importWitnessDirectory: fixture.witness)
        for path in ["../Outside.md", "Link.md", "Hardlink.md", ".hidden.md", "node_modules/note.md", "Note.txt"] {
            do {
                _ = try await vault.readEditorNote(path, plainMarkdown: true)
                XCTFail("Opened an ineligible path \(path).")
            } catch NativeMemoryVault.Failure.invalidPath {}
        }
        let initial = try await vault.readEditorNote("Note.md", plainMarkdown: true)
        do {
            _ = try await vault.saveEditorNote(initial.path, text: "my edit", expectedHash: initial.hash,
                                               expectedRevision: initial.revision, plainMarkdown: true)
            XCTFail("Overwrote an edit made after the final precheck.")
        } catch NativeMemoryVault.Failure.conflict {}
        XCTAssertEqual(try String(contentsOf: note, encoding: .utf8), "concurrent edit")
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "outside")
    }

    func testLegacyScopedNotesKeepTheManagedEditorAndTheActualSetupStatus() async throws {
        let fixture = try ScratchVault()
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.root.appendingPathComponent("shared"), withIntermediateDirectories: false)
        try Data("existing".utf8).write(to: fixture.root.appendingPathComponent("shared/Note.txt"))
        let vault = try NativeMemoryVault(url: fixture.root, importWitnessDirectory: fixture.witness)
        let tree = try await vault.editorInventory()
        XCTAssertFalse(tree.isPlainMarkdown)
        XCTAssertFalse(tree.fusionFoldersReady)
        XCTAssertEqual(tree.entries.filter { !$0.isFolder }.map(\.path), ["shared/Note.txt"])
        XCTAssertEqual(try names(in: fixture.root), ["shared"])
    }

    private func names(in root: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: root.path))
    }

    private struct ScratchVault {
        let base: URL
        let root: URL
        let witness: URL

        init() throws {
            base = URL(fileURLWithPath: "/private/tmp/fusion-plain-markdown-\(UUID())", isDirectory: true)
            root = base.appendingPathComponent("Vault", isDirectory: true)
            witness = base.appendingPathComponent("Witness", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        func remove() { try? FileManager.default.removeItem(at: base) }
    }
}
