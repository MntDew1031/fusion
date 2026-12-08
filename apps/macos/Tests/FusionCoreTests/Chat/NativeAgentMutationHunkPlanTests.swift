import Foundation
import XCTest
@testable import FusionCore

final class NativeAgentMutationHunkPlanTests: XCTestCase {
    func testSeparatedChangesInLongTextRemainIndependentlySelectable() throws {
        let middle = String(repeating: "unchanged\r\n", count: 3_000)
        let original = "first\n" + middle + "last"
        let proposed = "FIRST\n" + middle + "LAST"
        let plan = try NativeAgentMutationHunkPlan(originalText: original, proposedText: proposed)
        XCTAssertEqual(plan.hunks.count, 2)
        XCTAssertEqual(try plan.selectedText(hunkIDs: [0]), "FIRST\n" + middle + "last")
        XCTAssertEqual(try plan.selectedText(hunkIDs: [1]), "first\n" + middle + "LAST")
        XCTAssertEqual(try plan.selectedText(hunkIDs: [0, 1]), proposed)
    }

    func testSeparatedChangesSelectIndependentlyAndAllReconstructProposal() throws {
        let plan = try NativeAgentMutationHunkPlan(originalText: "first\nkeep\nlast\n", proposedText: "FIRST\nkeep\nLAST\n")
        XCTAssertEqual(plan.hunks.count, 2)
        XCTAssertEqual(plan.hunks[0].originalLines, 0..<1)
        XCTAssertEqual(plan.hunks[1].proposedLines, 2..<3)
        XCTAssertEqual(try plan.selectedText(hunkIDs: [0]), "FIRST\nkeep\nlast\n")
        XCTAssertEqual(try plan.selectedText(hunkIDs: [1]), "first\nkeep\nLAST\n")
        XCTAssertEqual(try plan.selectedText(hunkIDs: [0, 1]), "FIRST\nkeep\nLAST\n")
    }

    func testInsertDeleteAndAdjacentReplacementHaveExactRanges() throws {
        let inserted = try NativeAgentMutationHunkPlan(originalText: "keep\n", proposedText: "new\nkeep\n")
        XCTAssertEqual(inserted.hunks[0].originalLines, 0..<0)
        XCTAssertEqual(try inserted.selectedText(hunkIDs: [0]), "new\nkeep\n")
        let deleted = try NativeAgentMutationHunkPlan(originalText: "keep\nold\n", proposedText: "keep\n")
        XCTAssertEqual(deleted.hunks[0].proposedLines, 1..<1)
        XCTAssertEqual(try deleted.selectedText(hunkIDs: [0]), "keep\n")
        let replaced = try NativeAgentMutationHunkPlan(originalText: "a\nb\n", proposedText: "c\nd\n")
        XCTAssertEqual(replaced.hunks.count, 1)
        XCTAssertEqual(replaced.hunks[0].originalBytes, Data("a\nb\n".utf8))
        XCTAssertEqual(replaced.hunks[0].proposedBytes, Data("c\nd\n".utf8))
    }

    func testExactBytesPreserveBOMMixedEndingsFinalNewlineAndUnicodeNormalization() throws {
        let before = "\u{feff}é\r\nkeep\rthird\nlast"
        let after = "\u{feff}e\u{301}\r\nkeep\rTHIRD\nlast\n"
        let plan = try NativeAgentMutationHunkPlan(originalText: before, proposedText: after)
        XCTAssertEqual(plan.hunks.count, 2)
        XCTAssertEqual(Data(try plan.selectedText(hunkIDs: [0]).utf8), Data("\u{feff}e\u{301}\r\nkeep\rthird\nlast".utf8))
        XCTAssertEqual(Data(try plan.selectedText(hunkIDs: Set(plan.hunks.map(\.id))).utf8), Data(after.utf8))
    }

    func testEmptyFilesAndUnchangedContent() throws {
        for (before, after) in [("", "a"), ("a", ""), ("a", "a\n"), ("a\n", "a")] {
            let plan = try NativeAgentMutationHunkPlan(originalText: before, proposedText: after)
            XCTAssertEqual(plan.hunks.count, 1)
            XCTAssertEqual(try plan.selectedText(hunkIDs: [0]), after)
        }
        for text in ["", "same\n"] {
            let plan = try NativeAgentMutationHunkPlan(originalText: text, proposedText: text)
            XCTAssertTrue(plan.hunks.isEmpty)
            XCTAssertThrowsError(try plan.selectedText(hunkIDs: []))
        }
    }

    func testInvalidSelectionTextAndPlanningBoundsRefuse() throws {
        let plan = try NativeAgentMutationHunkPlan(originalText: "old", proposedText: "new")
        let selections: [Set<Int>] = [[], [-1], [1], [0, 1]]
        for ids in selections {
            XCTAssertThrowsError(try plan.selectedText(hunkIDs: ids)) { XCTAssertEqual($0 as? NativeAgentMutationHunkPlan.Failure, .invalidSelection) }
        }
        XCTAssertThrowsError(try NativeAgentMutationHunkPlan(originalText: "\0", proposedText: "a"))
        let oversized = String(repeating: "a", count: NativeAgentMutationHunkPlan.maximumBytes + 1)
        XCTAssertThrowsError(try NativeAgentMutationHunkPlan(originalText: oversized, proposedText: "")) { XCTAssertEqual($0 as? NativeAgentMutationHunkPlan.Failure, .tooLarge) }
        XCTAssertThrowsError(try NativeAgentMutationHunkPlan(originalText: "", proposedText: oversized)) { XCTAssertEqual($0 as? NativeAgentMutationHunkPlan.Failure, .tooLarge) }
    }

    func testPartialSelectionCannotExceedWriterLimitEvenWhenBothInputsFit() throws {
        let large = String(repeating: "x", count: 140_000) + "\n"
        let kept = "keep1\nkeep2\nkeep3\n"
        let plan = try NativeAgentMutationHunkPlan(originalText: large + kept, proposedText: kept + large)
        XCTAssertEqual(plan.hunks.count, 2)
        XCTAssertThrowsError(try plan.selectedText(hunkIDs: [1])) { XCTAssertEqual($0 as? NativeAgentMutationHunkPlan.Failure, .tooLarge) }
        XCTAssertEqual(try plan.selectedText(hunkIDs: [0, 1]), kept + large)
    }

    func testRepeatedLinesAndEverySmallInputPairReconstructExactly() throws {
        let fixtures = ["", "a\n", "b\n", "a\na\n", "a\nb\na\n", "b\na\nb\n", "a\r\nb", "b\ra", "\n\n"]
        for before in fixtures { for after in fixtures where before != after {
            let plan = try NativeAgentMutationHunkPlan(originalText: before, proposedText: after)
            XCTAssertFalse(plan.hunks.isEmpty)
            XCTAssertEqual(Data(try plan.selectedText(hunkIDs: Set(plan.hunks.map(\.id))).utf8), Data(after.utf8))
            XCTAssertEqual(plan, try NativeAgentMutationHunkPlan(originalText: before, proposedText: after))
        } }
    }
}
