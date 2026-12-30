import AppKit
import ApplicationServices
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class NativeAgentReviewTextTests: XCTestCase {
    func testMultipleChangesStartInOneReviewWithOptionalChooseParts() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let middle = String(repeating: "keep\n", count: 20)
        let old = "first\n" + middle + "last\n"
        let next = "FIRST\n" + middle + "LAST\n"
        let plan = try NativeAgentMutationHunkPlan(originalText: old, proposedText: next)
        XCTAssertEqual(plan.hunks.count, 2)
        let call = NativeWorkspaceToolCall(callID: "review-fixture", grantID: "fixture",
            toolName: "replaceFile", arguments: .init(path: "src/example.txt", text: next,
                expectedHash: "fixture"))
        let review = try NativeAgentMutationReview(call: call, oldText: old,
            sourceIdentity: nil, proposedText: next)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 900, height: 640),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Inline review fixture \(UUID())"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: NativeAgentMutationReviewView(
            review: review, decide: { _ in }, stop: {}, hunkPlan: plan))
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.close() }
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            window.contentView?.layoutSubtreeIfNeeded()
            if try sidebarCleanupFindAX(window: window,
                label: "Choose parts", role: kAXButtonRole) != nil { break }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        XCTAssertNotNil(try sidebarCleanupFindAX(window: window,
            label: "Apply change", role: kAXButtonRole))
        XCTAssertNotNil(try sidebarCleanupFindAX(window: window,
            label: "Choose parts", role: kAXButtonRole))
    }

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

    func testUnifiedDiffKeepsLineNumbersMarkersAndSelectedBytesSeparate() throws {
        let before = "one\r\ntwo\r\nthree\r\n"
        let after = "one\r\nTWO\r\nthree\r\nfour\r\n"
        let diff = try XCTUnwrap(NativeAgentReviewDiff(original: before, proposed: after))
        XCTAssertEqual(diff.added, 2)
        XCTAssertEqual(diff.removed, 1)
        XCTAssertEqual(diff.highlights.map(\.isAddition), [false, true, true])
        let scroll = NativeAgentReviewText.makeScrollView(text: diff.text,
            accessibilityTitle: "Unified diff", wrapsLines: true, highlights: diff.highlights)
        let view = try XCTUnwrap(scroll.documentView as? NSTextView)
        let layout = try XCTUnwrap(view.layoutManager)
        for highlight in diff.highlights {
            let value = (diff.text as NSString).substring(with: highlight.range)
            XCTAssertTrue(value.contains(highlight.isAddition ? "+" : "-"))
            XCTAssertNotNil(layout.temporaryAttribute(.backgroundColor,
                atCharacterIndex: highlight.range.location, effectiveRange: nil))
        }
        XCTAssertNil(layout.temporaryAttribute(.backgroundColor, atCharacterIndex: 0, effectiveRange: nil))
        XCTAssertTrue(diff.text.contains("2\t\t- two"))
        XCTAssertTrue(diff.text.contains("\t2\t+ TWO"))
        XCTAssertTrue(diff.text.contains("\t4\t+ four"))
        XCTAssertTrue((diff.text as NSString).substring(from: diff.firstChangeUTF16).hasPrefix("2"))
    }

    func testLateChangeAndKilometerLineAreBoundedAndWrapped() throws {
        let prefix = String(repeating: "let stable = 1\n", count: 2_000)
        let longLine = String(repeating: "wide · ", count: 150)
        let diff = try XCTUnwrap(NativeAgentReviewDiff(original: prefix + "old\n",
            proposed: prefix + longLine + "\n"))
        XCTAssertEqual(diff.added, 1)
        XCTAssertEqual(diff.removed, 1)
        XCTAssertTrue(diff.text.contains("2001\t\t- old"))
        XCTAssertTrue(diff.text.contains("\t2001\t+ \(longLine)"))
        XCTAssertLessThan(diff.firstChangeUTF16, 160)
        let scroll = NativeAgentReviewText.makeScrollView(text: diff.text,
            accessibilityTitle: "Long diff", wrapsLines: true,
            initialScrollLocation: diff.firstChangeUTF16)
        scroll.frame = NSRect(x: 0, y: 0, width: 620, height: 220)
        scroll.tile()
        NativeAgentReviewText.update(scroll, text: diff.text, accessibilityTitle: "Long diff",
            wrapsLines: true, initialScrollLocation: diff.firstChangeUTF16)
        let view = try XCTUnwrap(scroll.documentView as? NSTextView)
        XCTAssertFalse(scroll.hasHorizontalScroller)
        XCTAssertTrue(view.textContainer?.widthTracksTextView == true)
        XCTAssertEqual(view.string, diff.text)
        XCTAssertFalse(view.isEditable)
    }

    func testDistinctFileDiffsKeepOwnCountsAndFirstChange() throws {
        let first = try XCTUnwrap(NativeAgentReviewDiff(original: "old\n", proposed: "new\n"))
        let second = try XCTUnwrap(NativeAgentReviewDiff(original: "a\nb\n", proposed: "a\nb\nc\n"))
        XCTAssertEqual(first.added, 1)
        XCTAssertEqual(first.removed, 1)
        XCTAssertEqual(second.added, 1)
        XCTAssertEqual(second.removed, 0)
        XCTAssertTrue(first.text.contains("- old"))
        XCTAssertFalse(second.text.contains("- old"))
        XCTAssertTrue(second.text.contains("+ c"))
    }

    func testOnlyFinalLineBreakDifferenceIsNamedInReview() throws {
        let added = try XCTUnwrap(NativeAgentReviewDiff(original: "same", proposed: "same\n"))
        let removed = try XCTUnwrap(NativeAgentReviewDiff(original: "same\n", proposed: "same"))
        XCTAssertTrue(added.text.contains("final line break"))
        XCTAssertTrue(removed.text.contains("final line break"))
        XCTAssertEqual(added.added, 1)
        XCTAssertEqual(removed.removed, 1)
    }

    func testCRLFOnlyLabelDoesNotHideAChangedLastCharacter() throws {
        let removed = try XCTUnwrap(NativeAgentReviewDiff(original: "total = 10\r\n", proposed: "total = 10"))
        XCTAssertTrue(removed.text.contains("Only the final line break is removed."))
        let changed = try XCTUnwrap(NativeAgentReviewDiff(original: "total = 10\r\n", proposed: "total = 1"))
        XCTAssertFalse(changed.text.contains("Only the final line break"))
        XCTAssertTrue(changed.text.contains("- total = 10"))
        XCTAssertTrue(changed.text.contains("+ total = 1"))
        let added = try XCTUnwrap(NativeAgentReviewDiff(original: "total = 10", proposed: "total = 10\r\n"))
        XCTAssertTrue(added.text.contains("Only the final line break is added."))
    }

    func testDisplayProjectionDoesNotChangeNativeReviewOrApprovalIdentity() throws {
        let call = NativeWorkspaceToolCall(callID: "qa-review", grantID: "qa-grant", toolName: "replaceFile",
            arguments: NativeWorkspaceToolArguments(path: "src/example.txt", text: "new\n", expectedHash: "fixture"))
        let review = try NativeAgentMutationReview(call: call, oldText: "old\n",
            sourceIdentity: nil, proposedText: "new\n")
        let original = review
        _ = NativeAgentReviewDiff(original: review.oldText ?? "", proposed: review.newText)
        XCTAssertEqual(review, original)
        XCTAssertEqual(review.id, original.id)
        XCTAssertEqual(Data(review.newText.utf8), Data(original.newText.utf8))
    }
}
