import XCTest
import Foundation
import FusionCore
@testable import FusionMac

@MainActor
final class QuickOpenOrderingTests: XCTestCase {

    // MARK: - Test Helpers

    private func makeItem(
        grantID: ProjectGrantID = ProjectGrantID(UUID(uuidString: "00000000-0000-0000-0000-000000000001")!),
        components: [String]
    ) throws -> QuickOpenFileItem {
        let rawNames = try components.map { try ProjectRawName(bytes: Data($0.utf8)) }
        let relPath = try ProjectRelativePath(components: rawNames)
        let entry = try ProjectEntry(id: ProjectNodeID(grantID: grantID, relativePath: relPath), kind: .regularFile)
        return QuickOpenFileItem(entry: entry, selection: nil)
    }

    private func makeRawByteItem(
        grantID: ProjectGrantID = ProjectGrantID(UUID(uuidString: "00000000-0000-0000-0000-000000000001")!),
        components: [Data]
    ) throws -> QuickOpenFileItem {
        let rawNames = try components.map { try ProjectRawName(bytes: $0) }
        let relPath = try ProjectRelativePath(components: rawNames)
        let entry = try ProjectEntry(id: ProjectNodeID(grantID: grantID, relativePath: relPath), kind: .regularFile)
        return QuickOpenFileItem(entry: entry, selection: nil)
    }

    // MARK: - Total Comparator Axioms

    func testTotalComparatorMathematicalProperties() throws {
        let itemA = try makeItem(components: ["Sources", "Alpha.swift"])
        let itemB = try makeItem(components: ["Sources", "Beta.swift"])
        let itemC = try makeItem(components: ["Sources", "Gamma.swift"])

        // Irreflexivity: !(a < a)
        XCTAssertFalse(WorkspaceQuickOpenStore.compareItems(itemA, itemA))
        XCTAssertFalse(WorkspaceQuickOpenStore.compareItems(itemB, itemB))
        XCTAssertFalse(WorkspaceQuickOpenStore.compareItems(itemC, itemC))

        // Asymmetry: a < b => !(b < a)
        XCTAssertTrue(WorkspaceQuickOpenStore.compareItems(itemA, itemB))
        XCTAssertFalse(WorkspaceQuickOpenStore.compareItems(itemB, itemA))

        XCTAssertTrue(WorkspaceQuickOpenStore.compareItems(itemB, itemC))
        XCTAssertFalse(WorkspaceQuickOpenStore.compareItems(itemC, itemB))

        // Transitivity: a < b and b < c => a < c
        XCTAssertTrue(WorkspaceQuickOpenStore.compareItems(itemA, itemC))
        XCTAssertFalse(WorkspaceQuickOpenStore.compareItems(itemC, itemA))
    }

    // MARK: - Deterministic Shuffled and Reversed Sorting

    func testEmptyQuery_shuffledAndReversedInputDeterministic() throws {
        let store = WorkspaceQuickOpenStore()

        let items = try [
            makeItem(components: ["Sources", "FusionMac", "App", "WorkspaceCommands.swift"]),
            makeItem(components: ["Sources", "FusionCore", "Projects", "ProjectPaths.swift"]),
            makeItem(components: ["Sources", "FusionMac", "Stores", "WorkspaceQuickOpenStore.swift"]),
            makeItem(components: ["Sources", "FusionMac", "Views", "QuickOpenPaletteView.swift"]),
            makeItem(components: ["Tests", "FusionMacTests", "QuickOpen", "QuickOpenOrderingTests.swift"]),
            makeItem(components: ["docs", "file.txt"]),
            makeItem(components: ["docs", "FILE.TXT"]),
            makeItem(components: ["Sources", "Config.swift"]),
            makeItem(components: ["Tests", "Config.swift"]),
            makeItem(components: ["README.md"]),
            makeItem(components: ["Package.swift"])
        ]

        // Baseline run with original order
        store.setIndexedFiles(items)
        let baselineIndexed = store.indexedFiles.map(\.relativePathString)
        let baselineFiltered = store.filteredItems.map(\.relativePathString)

        // Run with reversed order
        store.setIndexedFiles(Array(items.reversed()))
        XCTAssertEqual(store.indexedFiles.map(\.relativePathString), baselineIndexed,
                       "Reversed input must produce identical indexedFiles order")
        XCTAssertEqual(store.filteredItems.map(\.relativePathString), baselineFiltered,
                       "Reversed input must produce identical filteredItems order")

        // Run with multiple deterministic pseudo-shuffles
        let permutations: [[Int]] = [
            [5, 2, 8, 0, 10, 3, 7, 1, 9, 4, 6],
            [10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0],
            [1, 3, 5, 7, 9, 0, 2, 4, 6, 8, 10],
            [3, 7, 1, 4, 9, 2, 8, 5, 0, 10, 6]
        ]

        for (idx, p) in permutations.enumerated() {
            let permuted = p.map { items[$0] }
            store.setIndexedFiles(permuted)
            XCTAssertEqual(store.indexedFiles.map(\.relativePathString), baselineIndexed,
                           "Permutation \(idx) must produce identical indexedFiles order")
            XCTAssertEqual(store.filteredItems.map(\.relativePathString), baselineFiltered,
                           "Permutation \(idx) must produce identical filteredItems order")
        }
    }

    // MARK: - Localized Equal Display Names Fall Through to Relative Path

    func testIdenticalNamesFallThroughToRelativePath() throws {
        let store = WorkspaceQuickOpenStore()

        // Exact duplicate names compare equally; the folder path orders the results.
        // The comparator must fall through to relativePathString: "alpha/file.txt" vs "beta/file.txt".
        let itemAlpha = try makeItem(components: ["alpha", "file.txt"])
        let itemBeta = try makeItem(components: ["beta", "file.txt"])

        XCTAssertTrue(WorkspaceQuickOpenStore.compareItems(itemAlpha, itemBeta),
                      "alpha/file.txt must precede beta/file.txt via relative path fallthrough")
        XCTAssertFalse(WorkspaceQuickOpenStore.compareItems(itemBeta, itemAlpha))

        // Insertion order forward
        store.setIndexedFiles([itemAlpha, itemBeta])
        XCTAssertEqual(store.filteredItems.map(\.relativePathString), ["alpha/file.txt", "beta/file.txt"])

        // Insertion order reversed
        store.setIndexedFiles([itemBeta, itemAlpha])
        XCTAssertEqual(store.filteredItems.map(\.relativePathString), ["alpha/file.txt", "beta/file.txt"],
                       "Reversed insertion must preserve deterministic path-based ordering")
    }

    // MARK: - Case Variants Follow Native Collation

    func testCaseVariantsFollowNativeCollationAndRemainDeterministic() throws {
        let store = WorkspaceQuickOpenStore()
        let lower = try makeItem(components: ["folder", "file.txt"])
        let upper = try makeItem(components: ["folder", "FILE.TXT"])
        // Case variants do not necessarily collate equally on macOS. Native
        // collation wins; byte ordering only applies when collation is equal.
        let nativeOrder = lower.displayName.localizedStandardCompare(upper.displayName)
        let expected = nativeOrder == .orderedAscending ? [lower.id, upper.id] : [upper.id, lower.id]
        store.setIndexedFiles([lower, upper])
        XCTAssertEqual(store.filteredItems.map(\.id), expected)
        store.setIndexedFiles([upper, lower])
        XCTAssertEqual(store.filteredItems.map(\.id), expected)
    }

    // MARK: - Unicode Canonical Equivalence Preserves Raw Byte Identity

    func testUnicodeCanonicalEquivalence_preservesRawByteIdentity() throws {
        let store = WorkspaceQuickOpenStore()

        // Decomposed (NFD) "cafe\u{0301}.txt" vs Precomposed (NFC) "caf\u{00E9}.txt"
        // Native collation may distinguish these canonical forms. Both raw identities must survive.
        // Raw UTF-8 bytes:
        // NFD: "cafe\u{0301}.txt" -> 'c','a','f','e' (0x65), 0xCC, 0x81, ...
        // NFC: "caf\u{00E9}.txt"  -> 'c','a','f', 0xC3, 0xA9, ...
        // At byte index 3: 0x65 (101) < 0xC3 (195).
        // Therefore NFD collates before NFC in raw component bytes.
        let nfdData = Data("cafe\u{0301}.txt".utf8)
        let nfcData = Data("caf\u{00E9}.txt".utf8)
        let folderData = Data("docs".utf8)

        let itemNFD = try makeRawByteItem(components: [folderData, nfdData])
        let itemNFC = try makeRawByteItem(components: [folderData, nfcData])

        XCTAssertNotEqual(itemNFD.id, itemNFC.id)
        XCTAssertTrue(WorkspaceQuickOpenStore.compareItems(itemNFD, itemNFC),
                      "Canonical-form variants retain native ordering")
        XCTAssertFalse(WorkspaceQuickOpenStore.compareItems(itemNFC, itemNFD))

        store.setIndexedFiles([itemNFC, itemNFD])
        XCTAssertEqual(store.filteredItems.map(\.id), [itemNFD.id, itemNFC.id],
                       "Both Unicode filesystem identities must survive")

        store.setIndexedFiles([itemNFD, itemNFC])
        XCTAssertEqual(store.filteredItems.map(\.id), [itemNFD.id, itemNFC.id],
                       "Input order must not affect canonical-form ordering")
    }

    func testPresentationTieKeepsDistinctFilesystemIdentities() throws {
        let store = WorkspaceQuickOpenStore()
        // Explicitly construct equal presentation labels to exercise the final
        // comparator tier. Production path labels escape non-UTF8 names distinctly.
        let originalFirst = try makeRawByteItem(components: [Data("docs".utf8), Data([0x80])])
        let originalSecond = try makeRawByteItem(components: [Data("docs".utf8), Data([0x81])])
        XCTAssertNotEqual(originalFirst.relativePathString, originalSecond.relativePathString)
        let first = QuickOpenFileItem(entry: originalFirst.entry, relativePathString: "same", parentPathString: "", fullDisplayPath: nil)
        let second = QuickOpenFileItem(entry: originalSecond.entry, relativePathString: "same", parentPathString: "", fullDisplayPath: nil)
        XCTAssertEqual(first.displayName, second.displayName)
        XCTAssertEqual(first.displayName.localizedStandardCompare(second.displayName), .orderedSame)
        XCTAssertEqual(first.relativePathString.localizedStandardCompare(second.relativePathString), .orderedSame)
        XCTAssertNotEqual(first.id, second.id)
        for items in [[second, first], [first, second]] {
            store.setIndexedFiles(items)
            XCTAssertEqual(store.filteredItems.map(\.id), [first.id, second.id])
            store.query = first.displayName
            XCTAssertEqual(store.filteredItems.map(\.id), [first.id, second.id])
            store.query = ""
        }
    }

    // MARK: - Duplicate Basenames in Different Folders

    func testDuplicateBasenamesInDifferentFolders() throws {
        let store = WorkspaceQuickOpenStore()

        let itemCore = try makeItem(components: ["Sources", "FusionCore", "Config.swift"])
        let itemMac = try makeItem(components: ["Sources", "FusionMac", "Config.swift"])
        let itemTests = try makeItem(components: ["Tests", "FusionMacTests", "Config.swift"])

        // All 3 items share the exact same displayName: "Config.swift".
        // The comparator must fall through to relativePathString:
        // "Sources/FusionCore/Config.swift" < "Sources/FusionMac/Config.swift" < "Tests/FusionMacTests/Config.swift"
        let expected = [
            "Sources/FusionCore/Config.swift",
            "Sources/FusionMac/Config.swift",
            "Tests/FusionMacTests/Config.swift"
        ]

        store.setIndexedFiles([itemTests, itemMac, itemCore])
        XCTAssertEqual(store.filteredItems.map(\.relativePathString), expected,
                       "Duplicate basenames must be deterministically sorted by their relative paths")

        store.setIndexedFiles([itemMac, itemCore, itemTests])
        XCTAssertEqual(store.filteredItems.map(\.relativePathString), expected,
                       "Permuted input of duplicate basenames must yield identical path-sorted order")
    }

    // MARK: - Nonempty Query Ranking Ties Broken by Total Comparator

    func testNonemptyQuery_equalScoreRankingTieUsesTotalComparator() throws {
        let store = WorkspaceQuickOpenStore()

        let itemCore = try makeItem(components: ["Sources", "FusionCore", "Config.swift"])
        let itemMac = try makeItem(components: ["Sources", "FusionMac", "Config.swift"])
        let itemTests = try makeItem(components: ["Tests", "FusionMacTests", "Config.swift"])

        // Query "config": all three have prefix match score 600.
        // Ranking ties must be broken by Self.compareItems, maintaining identical order:
        // Sources/FusionCore -> Sources/FusionMac -> Tests/FusionMacTests
        store.setIndexedFiles([itemTests, itemMac, itemCore])
        store.query = "config"

        let expected = [
            "Sources/FusionCore/Config.swift",
            "Sources/FusionMac/Config.swift",
            "Tests/FusionMacTests/Config.swift"
        ]
        XCTAssertEqual(store.filteredItems.map(\.relativePathString), expected,
                       "Tied scores on nonempty query must break ties using total comparator")

        // Change query to "Config" (exact prefix)
        store.query = "Config"
        XCTAssertEqual(store.filteredItems.map(\.relativePathString), expected,
                       "Case-varying query with equal scores must break ties identically")
    }

    func testNonemptyQueryCaseVariantsRemainDeterministic() throws {
        let store = WorkspaceQuickOpenStore()
        let lower = try makeItem(components: ["folder", "file.txt"])
        let upper = try makeItem(components: ["folder", "FILE.TXT"])
        let nativeOrder = lower.displayName.localizedStandardCompare(upper.displayName)
        let expected = nativeOrder == .orderedAscending ? [lower.id, upper.id] : [upper.id, lower.id]
        store.setIndexedFiles([lower, upper])
        store.query = "file"
        XCTAssertEqual(store.filteredItems.map(\.id), expected)
        store.setIndexedFiles([upper, lower])
        XCTAssertEqual(store.filteredItems.map(\.id), expected)
    }

    // MARK: - Prefix 50 Cap Determinism

    func testPrefix50Cap_deterministicUnderPermutations() throws {
        let store = WorkspaceQuickOpenStore()

        var items: [QuickOpenFileItem] = []
        for i in 1...75 {
            let name = String(format: "Item_%03d.txt", i)
            items.append(try makeItem(components: ["dir", name]))
        }

        // Set with forward order
        store.setIndexedFiles(items)
        let forwardPrefix = store.filteredItems.map(\.displayName)
        XCTAssertEqual(forwardPrefix.count, 50, "Empty query must cap results at exactly 50 items")
        XCTAssertEqual(forwardPrefix.first, "Item_001.txt")
        XCTAssertEqual(forwardPrefix.last, "Item_050.txt")

        // Set with reversed order
        store.setIndexedFiles(Array(items.reversed()))
        let reversedPrefix = store.filteredItems.map(\.displayName)
        XCTAssertEqual(reversedPrefix, forwardPrefix,
                       "Reversed 75-item list must produce identical capped 50-item list")
    }

    // MARK: - Cross-Grant Tie Breaker

    func testDeterministicGrantIDTieBreakerForCrossGrantIdenticalPaths() throws {
        let grantA = ProjectGrantID(UUID(uuidString: "11111111-1111-1111-1111-111111111111")!)
        let grantB = ProjectGrantID(UUID(uuidString: "22222222-2222-2222-2222-222222222222")!)

        let itemA = try makeItem(grantID: grantA, components: ["shared", "file.txt"])
        let itemB = try makeItem(grantID: grantB, components: ["shared", "file.txt"])

        // In the rare event two entries from different grants share identical paths and component bytes,
        // grant ID UUID string provides the strict total tie-breaker.
        XCTAssertTrue(WorkspaceQuickOpenStore.compareItems(itemA, itemB))
        XCTAssertFalse(WorkspaceQuickOpenStore.compareItems(itemB, itemA))
    }
}
