import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor final class NativeMemoryVaultPresentationTests: XCTestCase {
    func testCopyCitationRequiresCurrentApprovedSavedNoteAndExactPath() async throws {
        let folder = URL(fileURLWithPath: "/private/tmp/fusion-citation-copy-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.trashItem(at: folder, resultingItemURL: nil) }
        let suite = "fusion.citation.copy.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = LocalProfileID()
        let bookmarks = NativeMemoryGalaxyBookmarks(defaults: defaults, scope: SyntheticVaultBookmarkScope())
        let access = NativeMemoryVaultAccess(bookmarks: bookmarks,
            importWitnessDirectory: folder.appendingPathComponent(".fixture-import-witness"))
        let editor = NativeMemoryVaultEditorState()
        editor.selectedPath = "shared/Unsaved.md"
        var citation = await editor.citationText(access: access, profile: profile)
        XCTAssertNil(citation)

        try await access.choose(folder, profile: profile)
        let vault = try await access.vault(profile)
        let path = "shared/Café.md"
        _ = try await vault.save(path, text: "Synthetic saved note", expectedHash: nil)
        try await editor.loadVault(access, profile: profile)
        try await editor.open(path, in: vault)
        citation = await editor.citationText(access: access, profile: profile)
        XCTAssertEqual(citation, "[Memory: shared/Café.md]")

        editor.editorText = "Unsaved private draft"
        citation = await editor.citationText(access: access, profile: profile)
        XCTAssertNil(citation)
        editor.editorText = editor.savedText
        editor.selectedPath = "private/Secret.md"
        citation = await editor.citationText(access: access, profile: profile)
        XCTAssertNil(citation)
        editor.selectedPath = path

        try await vault.remove(path)
        citation = await editor.citationText(access: access, profile: profile)
        XCTAssertNil(citation)
        _ = try await vault.save(path, text: "Recreated note", expectedHash: nil)
        try await editor.open(path, in: vault)
        bookmarks.forget(profile)
        citation = await editor.citationText(access: access, profile: profile)
        XCTAssertNil(citation)
    }

    func testGalaxyOpensWritableNoteInBoundEditorAndForgetRevokesIt() async throws {
        let folder = URL(fileURLWithPath: "/private/tmp/fusion-vault321-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.trashItem(at: folder, resultingItemURL: nil) }
        let suite = "fusion.test.vault321." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let bookmarks = NativeMemoryGalaxyBookmarks(defaults: defaults, scope: SyntheticVaultBookmarkScope())
        let profile = LocalProfileID()
        let access = NativeMemoryVaultAccess(bookmarks: bookmarks,
            importWitnessDirectory: folder.appendingPathComponent(".fixture-import-witness"))
        try await access.choose(folder, profile: profile)
        let record = try XCTUnwrap(bookmarks.record(profile))
        let vault = try await access.vault(profile, matching: record)
        _ = try await vault.save("shared/Synthetic.md", text: "Synthetic content", expectedHash: nil)
        let editor = NativeMemoryVaultEditorState()
        try await editor.openFromGalaxy("shared/Synthetic.md", access: access, profile: profile, record: record)
        XCTAssertEqual(editor.selectedPath, "shared/Synthetic.md")
        XCTAssertEqual(editor.editorText, "Synthetic content")
        XCTAssertTrue(editor.vault === vault)
        bookmarks.forget(profile)
        do {
            try await editor.openFromGalaxy("shared/Synthetic.md", access: access, profile: profile, record: record)
            XCTFail("Forgotten Galaxy selection opened the editor")
        } catch {}
        XCTAssertNil(editor.selectedPath)
        XCTAssertNil(editor.vault)
    }

    func testGalaxyOpensExactNoteWhenTreeExceedsInventoryLimit() async throws {
        let folder = URL(fileURLWithPath: "/private/tmp/fusion-vault321-large-\(UUID())", isDirectory: true)
        let shared = folder.appendingPathComponent("shared", isDirectory: true)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        defer { try? FileManager.default.trashItem(at: folder, resultingItemURL: nil) }
        for index in 0..<2_000 {
            try Data("Synthetic note \(index)".utf8).write(to: shared.appendingPathComponent("Note-\(index).md"))
        }
        let suite = "fusion.test.vault321.large." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let bookmarks = NativeMemoryGalaxyBookmarks(defaults: defaults, scope: SyntheticVaultBookmarkScope())
        let profile = LocalProfileID()
        let access = NativeMemoryVaultAccess(bookmarks: bookmarks,
            importWitnessDirectory: folder.appendingPathComponent(".fixture-import-witness"))
        try await access.choose(folder, profile: profile)
        let record = try XCTUnwrap(bookmarks.record(profile))
        let editor = NativeMemoryVaultEditorState()
        try await editor.openFromGalaxy("shared/Note-1999.md", access: access, profile: profile, record: record)
        XCTAssertEqual(editor.selectedPath, "shared/Note-1999.md")
        XCTAssertEqual(editor.editorText, "Synthetic note 1999")
        XCTAssertTrue(editor.treeCapacityExceeded)
        XCTAssertEqual(editor.entries.count, 0)
    }

    func testGalaxySelectionChangeDuringReadCannotPublishObsoleteNote() async throws {
        let folder = URL(fileURLWithPath: "/private/tmp/fusion-vault321-stale-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.trashItem(at: folder, resultingItemURL: nil) }
        let suite = "fusion.test.vault321.stale." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let bookmarks = NativeMemoryGalaxyBookmarks(defaults: defaults, scope: SyntheticVaultBookmarkScope())
        let profile = LocalProfileID()
        let access = NativeMemoryVaultAccess(bookmarks: bookmarks,
            importWitnessDirectory: folder.appendingPathComponent(".fixture-import-witness"))
        try await access.choose(folder, profile: profile)
        let record = try XCTUnwrap(bookmarks.record(profile))
        let vault = try await access.vault(profile, matching: record)
        _ = try await vault.save("shared/First.md", text: "first", expectedHash: nil)
        _ = try await vault.save("shared/Second.md", text: "second", expectedHash: nil)
        let editor = NativeMemoryVaultEditorState()
        try await editor.openFromGalaxy("shared/First.md", access: access, profile: profile, record: record)
        let reached = expectation(description: "Second note read reached publication")
        var resume: CheckedContinuation<Void, Never>?
        var selected = true
        let pending = Task {
            try await editor.openFromGalaxy("shared/Second.md", access: access, profile: profile, record: record,
                isCurrent: { selected }, beforePublish: {
                    await withCheckedContinuation { continuation in resume = continuation; reached.fulfill() }
                })
        }
        await fulfillment(of: [reached], timeout: 5)
        selected = false
        resume?.resume()
        do { try await pending.value; XCTFail("Obsolete Galaxy click replaced the editor note") }
        catch { XCTAssertEqual(error as? NativeMemoryGalaxyError, .cancelled) }
        XCTAssertEqual(editor.selectedPath, "shared/First.md")
        XCTAssertEqual(editor.editorText, "first")
    }

    func testOpenCannotPublishAfterReplace() async throws { try await check(.open, replace: true) }
    func testOpenCannotPublishAfterForget() async throws { try await check(.open, replace: false) }
    func testRefreshCannotPublishAfterReplace() async throws { try await check(.refresh, replace: true) }
    func testRefreshCannotPublishAfterForget() async throws { try await check(.refresh, replace: false) }
    func testLoadCannotPublishAfterReplace() async throws { try await check(.load, replace: true) }
    func testLoadCannotPublishAfterForget() async throws { try await check(.load, replace: false) }

    func testSearchCannotPublishAfterForget() async throws { try await check(.search, replace: false) }

    func testImportPreviewCannotPublishAfterForget() async throws { try await check(.previewImport, replace: false) }

    private enum Operation { case open, refresh, load, search, previewImport }

    private func check(_ operation: Operation, replace: Bool) async throws {
        let folder = URL(fileURLWithPath: "/private/tmp/fusion-vault314-\(UUID())", isDirectory: true)
        let first = folder.appendingPathComponent("Old")
        let second = folder.appendingPathComponent("New")
        for root in [first, second] {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.trashItem(at: folder, resultingItemURL: nil) }
        let suite = "fusion.test.vault314." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let bookmarks = NativeMemoryGalaxyBookmarks(defaults: defaults, scope: SyntheticVaultBookmarkScope())
        let profile = LocalProfileID()
        let access = NativeMemoryVaultAccess(bookmarks: bookmarks,
            importWitnessDirectory: folder.appendingPathComponent(".fixture-import-witness"))
        let otherWindow = NativeMemoryVaultAccess(bookmarks: bookmarks,
            importWitnessDirectory: folder.appendingPathComponent(".fixture-import-witness"))
        try await access.choose(first, profile: profile)
        let original = try await access.vault(profile)
        let path = "shared/Old.md"
        _ = try await original.save(path, text: "OLD_VAULT_SYNTHETIC_CONTENT", expectedHash: nil)
        try await original.makeFolder("shared/OldFolder")
        try await original.setDefault("shared/OldFolder")
        let editor = NativeMemoryVaultEditorState()
        if operation != .load { try await editor.loadVault(access, profile: profile) }

        let ready = expectation(description: "Old vault read has returned")
        var resume: CheckedContinuation<Void, Never>?
        let pause: @MainActor () async -> Void = {
            await withCheckedContinuation { continuation in
                resume = continuation
                ready.fulfill()
            }
        }
        let pending = Task {
            switch operation {
            case .open: try await editor.open(path, in: original, beforePublish: pause)
            case .refresh: try await editor.refresh(original, beforePublish: pause)
            case .load: try await editor.loadVault(access, profile: profile, beforePublish: pause)
            case .search:
                let results = try await editor.search("OLD_VAULT_SYNTHETIC_CONTENT", in: original, beforePublish: pause)
                XCTAssertTrue(results.isEmpty, "Forgotten search returned synthetic content")
            case .previewImport:
                _ = try await editor.stageImport(original, read: {
                    try await original.previewFolder(.init(
                        entries: [.init(relativePath: "Incoming.md", targetPath: "shared/Incoming.md",
                                        content: "synthetic", sourceSize: 9)], skipped: [], directories: []))
                }, beforePublish: pause)
                XCTFail("Forgotten vault published its import preview")
            }
        }
        await fulfillment(of: [ready], timeout: 5)
        guard let resume else { return XCTFail("Read did not reach publication") }
        do {
            if replace {
                try await otherWindow.choose(second, profile: profile)
                let replacement = try await otherWindow.vault(profile)
                _ = try await replacement.save("shared/New.md", text: "new", expectedHash: nil)
            } else {
                bookmarks.forget(profile)
            }
            try await editor.loadVault(access, profile: profile)
        } catch {
            resume.resume()
            throw error
        }
        resume.resume()
        do { try await pending.value } catch is CancellationError {}
        XCTAssertNil(editor.selectedPath)
        XCTAssertEqual(editor.editorText, "")
        XCTAssertEqual(editor.entries.filter { !$0.isFolder }.map(\.path), replace ? ["shared/New.md"] : [])
        XCTAssertEqual(editor.configuration?.defaultFolder, replace ? "shared" : nil)
        XCTAssertEqual(editor.vault != nil, replace)
    }
}
