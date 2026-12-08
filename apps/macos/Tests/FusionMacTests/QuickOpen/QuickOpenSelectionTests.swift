import XCTest
import Foundation
@testable import FusionCore
@testable import FusionMac

@MainActor
final class QuickOpenSelectionTests: XCTestCase {

    private func makeRaw(_ string: String) throws -> ProjectRawName {
        try ProjectRawName(bytes: Data(string.utf8))
    }

    private func makeEntry(
        pathComponents: [String],
        grantID: ProjectGrantID = ProjectGrantID(UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
    ) throws -> ProjectEntry {
        let rawComponents = try pathComponents.map { try makeRaw($0) }
        let path = try ProjectRelativePath(components: rawComponents)
        let identity = try ProjectFileIdentity(bytes: Data([1, 2, 3]))
        return try ProjectEntry(
            id: ProjectNodeID(grantID: grantID, relativePath: path),
            kind: .regularFile,
            fileIdentity: identity
        )
    }

    // MARK: - Test Cases

    func testSelectionStability_insertionAboveSelectedItemPreservesIdentity() throws {
        let store = WorkspaceQuickOpenStore()

        let entryBeta = try makeEntry(pathComponents: ["Sources", "Beta.swift"])
        let entryGamma = try makeEntry(pathComponents: ["Sources", "Gamma.swift"])
        let entryDelta = try makeEntry(pathComponents: ["Sources", "Delta.swift"])

        // Initial set of files
        store.setIndexedFiles([
            QuickOpenFileItem(entry: entryBeta, selection: nil),
            QuickOpenFileItem(entry: entryGamma, selection: nil),
            QuickOpenFileItem(entry: entryDelta, selection: nil)
        ])

        // Empty query sorts alphabetically: [Beta, Delta, Gamma]
        XCTAssertEqual(store.filteredItems.count, 3)
        XCTAssertEqual(store.filteredItems[0].displayName, "Beta.swift")
        XCTAssertEqual(store.filteredItems[1].displayName, "Delta.swift")
        XCTAssertEqual(store.filteredItems[2].displayName, "Gamma.swift")

        // User moves selection to Delta.swift (index 1)
        store.selectNext()
        XCTAssertEqual(store.selectedIndex, 1)
        XCTAssertEqual(store.selectedItem?.id, entryDelta.id)

        // Background discovery delivers Alpha.swift, which sorts before Beta.swift
        let entryAlpha = try makeEntry(pathComponents: ["Sources", "Alpha.swift"])
        store.setIndexedFiles([
            QuickOpenFileItem(entry: entryAlpha, selection: nil),
            QuickOpenFileItem(entry: entryBeta, selection: nil),
            QuickOpenFileItem(entry: entryGamma, selection: nil),
            QuickOpenFileItem(entry: entryDelta, selection: nil)
        ])

        // New order is [Alpha, Beta, Delta, Gamma]
        XCTAssertEqual(store.filteredItems.count, 4)
        XCTAssertEqual(store.filteredItems[0].displayName, "Alpha.swift")
        XCTAssertEqual(store.filteredItems[1].displayName, "Beta.swift")
        XCTAssertEqual(store.filteredItems[2].displayName, "Delta.swift")
        XCTAssertEqual(store.filteredItems[3].displayName, "Gamma.swift")

        // Selected index must shift from 1 to 2 to preserve Delta.swift identity
        XCTAssertEqual(store.selectedIndex, 2)
        XCTAssertEqual(store.selectedItem?.id, entryDelta.id)
        XCTAssertEqual(store.selectedItem?.displayName, "Delta.swift")
    }

    func testSelectionStability_duplicateBasenamesInDifferentFolders() throws {
        let store = WorkspaceQuickOpenStore()

        let entryCore = try makeEntry(pathComponents: ["Sources", "FusionCore", "Config.swift"])
        let entryMac = try makeEntry(pathComponents: ["Sources", "FusionMac", "Config.swift"])

        store.setIndexedFiles([
            QuickOpenFileItem(entry: entryCore, selection: nil),
            QuickOpenFileItem(entry: entryMac, selection: nil)
        ])

        // Both display names are "Config.swift", but paths differ:
        // Index 0: Sources/FusionCore/Config.swift
        // Index 1: Sources/FusionMac/Config.swift
        XCTAssertEqual(store.filteredItems.count, 2)
        XCTAssertEqual(store.filteredItems[0].relativePathString, "Sources/FusionCore/Config.swift")
        XCTAssertEqual(store.filteredItems[1].relativePathString, "Sources/FusionMac/Config.swift")

        // Select the second one (FusionMac)
        store.selectNext()
        XCTAssertEqual(store.selectedIndex, 1)
        XCTAssertEqual(store.selectedItem?.id, entryMac.id)

        // Background discovery adds another file (Sources/FusionMac/App.swift)
        let entryApp = try makeEntry(pathComponents: ["Sources", "FusionMac", "App.swift"])
        store.setIndexedFiles([
            QuickOpenFileItem(entry: entryCore, selection: nil),
            QuickOpenFileItem(entry: entryMac, selection: nil),
            QuickOpenFileItem(entry: entryApp, selection: nil)
        ])

        // "App.swift" sorts before "Config.swift", shifting both Config items
        // Index 0: Sources/FusionMac/App.swift
        // Index 1: Sources/FusionCore/Config.swift
        // Index 2: Sources/FusionMac/Config.swift
        XCTAssertEqual(store.filteredItems.count, 3)
        XCTAssertEqual(store.filteredItems[0].displayName, "App.swift")
        XCTAssertEqual(store.filteredItems[1].relativePathString, "Sources/FusionCore/Config.swift")
        XCTAssertEqual(store.filteredItems[2].relativePathString, "Sources/FusionMac/Config.swift")

        // Selection must remain on exact ProjectNodeID for FusionMac/Config.swift (index 2), NOT FusionCore (index 1)
        XCTAssertEqual(store.selectedIndex, 2)
        XCTAssertEqual(store.selectedItem?.id, entryMac.id)
        XCTAssertEqual(store.selectedItem?.relativePathString, "Sources/FusionMac/Config.swift")
    }

    func testSelectionStability_removalOfSelectedResultFallsBackInBounds() throws {
        let store = WorkspaceQuickOpenStore()

        let entryAlpha = try makeEntry(pathComponents: ["Alpha.swift"])
        let entryBeta = try makeEntry(pathComponents: ["Beta.swift"])
        let entryGamma = try makeEntry(pathComponents: ["Gamma.swift"])

        store.setIndexedFiles([
            QuickOpenFileItem(entry: entryAlpha, selection: nil),
            QuickOpenFileItem(entry: entryBeta, selection: nil),
            QuickOpenFileItem(entry: entryGamma, selection: nil)
        ])

        // Select Beta.swift (index 1)
        store.selectNext()
        XCTAssertEqual(store.selectedIndex, 1)
        XCTAssertEqual(store.selectedItem?.displayName, "Beta.swift")

        // New batch removes Beta.swift
        store.setIndexedFiles([
            QuickOpenFileItem(entry: entryAlpha, selection: nil),
            QuickOpenFileItem(entry: entryGamma, selection: nil)
        ])

        // Beta.swift is gone. Deterministic fallback uses prior index clamped into bounds.
        // Items are [Alpha, Gamma] (count = 2). Clamped index 1 is Gamma.swift.
        XCTAssertEqual(store.filteredItems.count, 2)
        XCTAssertEqual(store.selectedIndex, 1)
        XCTAssertEqual(store.selectedItem?.displayName, "Gamma.swift")

        // Now select the last item (Gamma.swift at index 1)
        XCTAssertEqual(store.selectedIndex, 1)

        // Next batch removes Gamma.swift, leaving only Alpha.swift (count = 1)
        store.setIndexedFiles([
            QuickOpenFileItem(entry: entryAlpha, selection: nil)
        ])

        // Prior index 1 is clamped to count - 1 = 0
        XCTAssertEqual(store.filteredItems.count, 1)
        XCTAssertEqual(store.selectedIndex, 0)
        XCTAssertEqual(store.selectedItem?.displayName, "Alpha.swift")
    }

    func testSelectionStability_emptyResultsSetsZeroIndexAndNilItem() throws {
        let store = WorkspaceQuickOpenStore()

        // 1. Initial empty files
        store.setIndexedFiles([])
        XCTAssertTrue(store.filteredItems.isEmpty)
        XCTAssertEqual(store.selectedIndex, 0)
        XCTAssertNil(store.selectedItem)

        // 2. Add files then filter with query matching nothing
        let entry = try makeEntry(pathComponents: ["File.swift"])
        store.setIndexedFiles([QuickOpenFileItem(entry: entry, selection: nil)])
        XCTAssertEqual(store.filteredItems.count, 1)
        XCTAssertEqual(store.selectedIndex, 0)
        XCTAssertNotNil(store.selectedItem)

        store.query = "nonexistent_query_string"
        XCTAssertTrue(store.filteredItems.isEmpty)
        XCTAssertEqual(store.selectedIndex, 0)
        XCTAssertNil(store.selectedItem)
    }

    func testSelectionStability_queryChangeIntentionallySelectsTopRankedResult() throws {
        let store = WorkspaceQuickOpenStore()

        let entryApple = try makeEntry(pathComponents: ["Apple.swift"])
        let entryApp = try makeEntry(pathComponents: ["Application.swift"])
        let entryBanana = try makeEntry(pathComponents: ["Banana.swift"])

        store.setIndexedFiles([
            QuickOpenFileItem(entry: entryApple, selection: nil),
            QuickOpenFileItem(entry: entryApp, selection: nil),
            QuickOpenFileItem(entry: entryBanana, selection: nil)
        ])

        // Search for "app"
        store.query = "app"
        XCTAssertEqual(store.filteredItems.count, 2)
        XCTAssertEqual(store.selectedIndex, 0)

        // User navigates down to select second item (Application.swift)
        store.selectNext()
        XCTAssertEqual(store.selectedIndex, 1)
        XCTAssertEqual(store.selectedItem?.displayName, "Application.swift")

        // User types 'b' to change query to "b"
        // Contract: A user query change intentionally selects the top-ranked result (index 0).
        store.query = "b"
        XCTAssertEqual(store.filteredItems.count, 1)
        XCTAssertEqual(store.selectedIndex, 0)
        XCTAssertEqual(store.selectedItem?.displayName, "Banana.swift")
    }

    func testSelectionStability_selectedItemFilteredOutsideVisible50FallsBackInBounds() throws {
        let store = WorkspaceQuickOpenStore()

        // Create 60 items: File11.swift ... File60.swift (50 items), then File01 ... File10 (10 items)
        var initialEntries: [ProjectEntry] = []
        for i in 11...60 {
            let name = String(format: "File%02d.swift", i)
            initialEntries.append(try makeEntry(pathComponents: [name]))
        }

        store.setIndexedFiles(initialEntries.map { QuickOpenFileItem(entry: $0, selection: nil) })
        XCTAssertEqual(store.filteredItems.count, 50)

        // Select item at index 45 (which is File56.swift)
        store.selectedIndex = 45
        let selectedID = store.selectedItem?.id
        XCTAssertEqual(store.selectedItem?.displayName, "File56.swift")

        // Now discovery adds 10 items (File01 ... File10) that sort before File11
        var newEntries: [ProjectEntry] = []
        for i in 1...10 {
            let name = String(format: "File%02d.swift", i)
            newEntries.append(try makeEntry(pathComponents: [name]))
        }
        let allEntries = newEntries + initialEntries
        store.setIndexedFiles(allEntries.map { QuickOpenFileItem(entry: $0, selection: nil) })

        // Visible cap is still 50 items (File01 ... File50)
        XCTAssertEqual(store.filteredItems.count, 50)
        XCTAssertEqual(store.filteredItems[0].displayName, "File01.swift")
        XCTAssertEqual(store.filteredItems[49].displayName, "File50.swift")

        // File56.swift is now at rank 55, outside the top 50
        XCTAssertFalse(store.filteredItems.contains { $0.id == selectedID })

        // Fallback must stay deterministically in-bounds at prior index 45
        XCTAssertEqual(store.selectedIndex, 45)
        XCTAssertTrue(store.selectedIndex < store.filteredItems.count)
        XCTAssertNotNil(store.selectedItem)
        XCTAssertEqual(store.selectedItem?.displayName, "File46.swift")
    }

    func testSelectionStability_unicodeAndMultibytePaths() throws {
        let store = WorkspaceQuickOpenStore()

        let entryJp = try makeEntry(pathComponents: ["Sources", "日本語", "設定.swift"])
        let entryEn = try makeEntry(pathComponents: ["Sources", "English", "設定.swift"])
        let entryCafe = try makeEntry(pathComponents: ["Sources", "café", "menu.swift"])

        store.setIndexedFiles([
            QuickOpenFileItem(entry: entryJp, selection: nil),
            QuickOpenFileItem(entry: entryEn, selection: nil),
            QuickOpenFileItem(entry: entryCafe, selection: nil)
        ])

        // Select the Japanese path
        let jpIndex = try XCTUnwrap(store.filteredItems.firstIndex(where: { $0.id == entryJp.id }))
        store.selectedIndex = jpIndex
        XCTAssertEqual(store.selectedItem?.id, entryJp.id)

        // Background discovery adds another multibyte file
        let entryEs = try makeEntry(pathComponents: ["Sources", "Español", "guía.swift"])
        store.setIndexedFiles([
            QuickOpenFileItem(entry: entryJp, selection: nil),
            QuickOpenFileItem(entry: entryEn, selection: nil),
            QuickOpenFileItem(entry: entryCafe, selection: nil),
            QuickOpenFileItem(entry: entryEs, selection: nil)
        ])

        // Selection must be preserved on exact ProjectNodeID
        XCTAssertEqual(store.selectedItem?.id, entryJp.id)
        XCTAssertEqual(store.selectedItem?.relativePathString, "Sources/日本語/設定.swift")
    }
}
