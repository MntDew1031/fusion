import AppKit
import XCTest
@testable import FusionMac

@MainActor
final class NativeAgentReviewTextTests: XCTestCase {
    func testShortCommandOutputFitsAboveLegacyHorizontalScrollbar() throws {
        for lineCount in 1...3 {
            let text = Array(repeating: String(repeating: "output ", count: 20), count: lineCount).joined(separator: "\n")
            let scroll = NativeAgentReviewText.makeScrollView(text: text, accessibilityTitle: "Stored output")
            scroll.scrollerStyle = .legacy // Per-view fixture; never changes the system preference.
            scroll.autohidesScrollers = false
            scroll.frame = NSRect(x: 0, y: 0, width: 280, height: ChatOutputCardHeight.height(for: text))
            scroll.tile()
            let view = try XCTUnwrap(scroll.documentView as? NSTextView)
            let container = try XCTUnwrap(view.textContainer)
            let layout = try XCTUnwrap(view.layoutManager)
            layout.ensureLayout(for: container)
            let needed = layout.usedRect(for: container).height + view.textContainerInset.height * 2
            XCTAssertGreaterThanOrEqual(scroll.contentSize.height, needed,
                "Short output must not need vertical scrolling just because a horizontal scrollbar is visible")
            XCTAssertEqual(view.string, text)
            XCTAssertFalse(view.isEditable)
        }
        XCTAssertEqual(ChatOutputCardHeight.height(for: String(repeating: "line\n", count: 1_000)), 180,
            "Long output stays bounded and scrollable")
    }

    func testCompleteLargeUnicodeTextRemainsSelectableAndReadOnly() throws {
        let text = String(repeating: "let message = \"Fusion 👋\"\r\n", count: 8_000)
        XCTAssertGreaterThan(text.utf8.count, 16_384)
        let scroll = NativeAgentReviewText.makeScrollView(text: text, accessibilityTitle: "Proposed file contents")
        let view = try XCTUnwrap(scroll.documentView as? NSTextView)
        XCTAssertEqual(view.string, text)
        XCTAssertFalse(view.isEditable)
        XCTAssertTrue(view.isSelectable)
        XCTAssertFalse(view.allowsUndo)
        XCTAssertEqual(view.accessibilityLabel(), "Proposed file contents")
        XCTAssertTrue(scroll.hasVerticalScroller)
        XCTAssertTrue(scroll.hasHorizontalScroller)
    }

    func testUnchangedReviewPreservesSelectionAndReplacementResetsIt() throws {
        let scroll = NativeAgentReviewText.makeScrollView(text: "complete original", accessibilityTitle: "Original")
        let view = try XCTUnwrap(scroll.documentView as? NSTextView)
        let selection = NSRange(location: 3, length: 5)
        view.setSelectedRange(selection)
        NativeAgentReviewText.update(scroll, text: "complete original", accessibilityTitle: "Original")
        XCTAssertEqual(view.selectedRange(), selection)
        NativeAgentReviewText.update(scroll, text: "new", accessibilityTitle: "Proposed")
        XCTAssertEqual(view.string, "new")
        XCTAssertEqual(view.selectedRange(), NSRange(location: 0, length: 0))
        XCTAssertEqual(view.accessibilityLabel(), "Proposed")
    }

    func testCanonicallyEquivalentReplacementUpdatesActualBytes() throws {
        let decomposed = "e\u{0301}", composed = "é"
        let scroll = NativeAgentReviewText.makeScrollView(text: decomposed, accessibilityTitle: "Original")
        let view = try XCTUnwrap(scroll.documentView as? NSTextView)
        NativeAgentReviewText.update(scroll, text: composed, accessibilityTitle: "Proposed")
        XCTAssertEqual(Data(view.string.utf8), Data(composed.utf8))
        XCTAssertNotEqual(Data(view.string.utf8), Data(decomposed.utf8))
    }
}
