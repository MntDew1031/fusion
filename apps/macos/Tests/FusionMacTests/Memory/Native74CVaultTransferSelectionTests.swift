import Foundation
import SwiftUI
import XCTest
@testable import FusionMac

final class Native74CVaultTransferSelectionTests: XCTestCase {
    @MainActor func testImportAndArchiveNoteSelectionIsVisibleInBothAppearances() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        for (scope, name) in [("shared", "folder-import"), ("workspaces/beta", "archive-restore")] {
            let paths = ["\(scope)/Keep.md", "\(scope)/Skip.md"]
            let control = NativeMemoryTransferNoteSelection(paths: paths, excluded: .constant([paths[1]]))
            try await Native74CVisualEvidence.capture(control, labels: ["Notes to import (1 of 2)"], name: name,
                                                      size: .init(width: 560, height: 160))
        }
    }

    private func directory() throws -> URL {
        let url = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-74c-vault-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    func testFolderPreviewCanDeselectCollisionAndImportOnlyReviewedNote() async throws {
        let source = try directory(), destination = try directory()
        defer {
            try? FileManager.default.trashItem(at: source, resultingItemURL: nil)
            try? FileManager.default.trashItem(at: destination, resultingItemURL: nil)
        }
        try Data("from folder".utf8).write(to: source.appendingPathComponent("Readme.md"))
        try Data("skip this".utf8).write(to: source.appendingPathComponent("Skip.md"))
        try Data("collision".utf8).write(to: source.appendingPathComponent("Existing.md"))
        let vault = try NativeMemoryVault(url: destination)
        _ = try await vault.save("shared/Existing.md", text: "keep this", expectedHash: nil)
        let plan = try NativeMemoryVaultPortability.planFolderImport(sourceURLs: [source], destination: "shared")
        let preview = try await vault.previewFolder(plan, excludingNotes: ["shared/Existing.md", "shared/Skip.md"])
        XCTAssertTrue(preview.conflicts.isEmpty)
        XCTAssertEqual(preview.documents.map(\.path), ["shared/Readme.md"])
        guard preview.conflicts.isEmpty else { return }
        try await vault.applyImport(preview)
        let entries = try await vault.entries().filter { !$0.isFolder }.map(\.path).sorted()
        XCTAssertEqual(entries, ["shared/Existing.md", "shared/Readme.md"])
    }

    func testArchiveMapsSelectedNotesAndCanLeaveWorkspaceSettingsUntouched() async throws {
        let sourceURL = try directory(), targetURL = try directory()
        defer {
            try? FileManager.default.trashItem(at: sourceURL, resultingItemURL: nil)
            try? FileManager.default.trashItem(at: targetURL, resultingItemURL: nil)
        }
        let source = try NativeMemoryVault(url: sourceURL), target = try NativeMemoryVault(url: targetURL)
        try await source.makeFolder("workspaces/alpha")
        _ = try await source.save("workspaces/alpha/Keep.md", text: "import", expectedHash: nil)
        _ = try await source.save("workspaces/alpha/Skip.md", text: "exclude", expectedHash: nil)
        let archive = try NativeMemoryVaultPortability.decode(await source.exportArchive(includeHistory: true))
        let preview = try await target.previewArchive(archive,
            mappings: [.init(sourceWorkspaceKey: "alpha", targetWorkspaceKey: "beta")], includeHistory: true,
            excludingNotes: ["workspaces/beta/Skip.md"], includeWorkspaceSettings: false)
        XCTAssertEqual(preview.documents.map(\.path), ["workspaces/beta/Keep.md"])
        XCTAssertTrue(preview.workspaceConfigs.isEmpty)
        try await target.applyImport(preview)
        let entries = try await target.entries().filter { !$0.isFolder }.map(\.path)
        XCTAssertEqual(entries, ["workspaces/beta/Keep.md"])
    }
}
