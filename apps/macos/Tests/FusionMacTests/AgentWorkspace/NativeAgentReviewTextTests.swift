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

#if DEBUG && !FUSION_RELEASE_BUILD
    func testChoosePartsFitsBothChangesInTheInlineReview() async throws {
        _ = NSApplication.shared
        let original = "First line\nKeep this line\nLast line\n"
        let proposal = "New first line\nKeep this line\nNew last line\n"
        let plan = try NativeAgentMutationHunkPlan(originalText: original, proposedText: proposal)
        XCTAssertEqual(plan.hunks.count, 2)
        let call = NativeWorkspaceToolCall(callID: "fixture-review", grantID: "fixture",
            toolName: "replaceFile", arguments: .init(path: "notes.txt", text: proposal, expectedHash: "fixture"))
        let review = try NativeAgentMutationReview(call: call, oldText: original,
                                                  sourceIdentity: nil, proposedText: proposal)
        let captures = ProcessInfo.processInfo.environment["FUSION_REVIEW_534_CAPTURES"]
        for dark in captures == nil ? [false] : [false, true] {
            var applied: Set<Int>?
            let host = NSHostingView(rootView:
                VStack(spacing: 0) {
                    Spacer()
                    NativeAgentMutationReviewView(review: review, decide: { _ in }, stop: {},
                        hunkPlan: plan, onApplyHunks: { applied = $0 }, isInline: true)
                        .frame(maxWidth: 720, maxHeight: 450)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.background)
                .environment(\.measuresAgentReviewControls, true)
                .environment(\.colorScheme, dark ? .dark : .light)
                .environment(\.appearsActive, true))
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1457, height: 812),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil); window.close() }

            let choose = try await reviewControl("agentReview.chooseParts", in: host)
            try clickReviewControl(choose, in: window)
            let first = try await reviewControl("agentReview.hunk.0", in: host)
            let second = try await reviewControl("agentReview.hunk.1", in: host)
            XCTAssertNil(reviewMarker("agentReview.unifiedDiff", in: host),
                         "Selecting changes must use the same preview area")
            XCTAssertTrue(first.visibleRect.contains(NSPoint(x: first.bounds.midX, y: first.bounds.midY)))
            XCTAssertTrue(second.visibleRect.contains(NSPoint(x: second.bounds.midX, y: second.bounds.midY)),
                          "Both choices must be visible without scrolling")

            if let captures {
                let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: image)
                let bytes = try XCTUnwrap(image.representation(using: .png, properties: [:]))
                let output = URL(fileURLWithPath: captures, isDirectory: true)
                try bytes.write(to: output.appendingPathComponent(dark ? "choose-parts-dark.png" : "choose-parts-light.png"))
            }

            try clickReviewControl(second, in: window)
            let apply = try await reviewControl("agentReview.applyChange", in: host)
            try clickReviewControl(apply, in: window)
            XCTAssertEqual(applied, [0], "Clicking the second checkbox leaves only the first change")
        }
    }

    func testInlineFileReviewGivesThePreviewRoomAndSeparatesStopFromApply() async throws {
        let original = (1...22).map { "Keep line \($0)" }.joined(separator: "\n") + "\n"
        let revised = original.replacingOccurrences(of: "Keep line 12", with: "New line 12")
        let plan = try NativeAgentMutationHunkPlan(originalText: original, proposedText: revised)
        let call = NativeWorkspaceToolCall(callID: "fixture-review", grantID: "fixture",
            toolName: "replaceFile", arguments: .init(path: "garden.txt", text: revised, expectedHash: "fixture"))
        let review = try NativeAgentMutationReview(call: call, oldText: original, sourceIdentity: nil,
                                                  proposedText: revised)
        let captures = ProcessInfo.processInfo.environment["FUSION_REVIEW_534_CAPTURES"]
        for dark in captures == nil ? [false] : [false, true] {
            var decisions: [Bool] = []
            let host = NSHostingView(rootView: VStack {
                Spacer()
                NativeAgentMutationReviewView(review: review, decide: { decisions.append($0) },
                    stop: { XCTFail("Apply should not stop the response") }, hunkPlan: plan, isInline: true)
                    .frame(maxHeight: 450)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.background)
            .environment(\.measuresAgentReviewControls, true)
            .environment(\.colorScheme, dark ? .dark : .light)
            .environment(\.appearsActive, true))
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1457, height: 812),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil); window.close() }
            let stop = try await reviewControl("agentReview.stopResponse", in: host)
            let apply = try await reviewControl("agentReview.applyChange", in: host)
            let preview = try await reviewControl("agentReview.unifiedDiff", in: host)
            let diff = preview.convert(preview.bounds, to: host)
            XCTAssertEqual(stop.convert(stop.bounds, to: host).minX, diff.minX, accuracy: 4)
            XCTAssertEqual(apply.convert(apply.bounds, to: host).maxX, diff.maxX, accuracy: 4)
            XCTAssertGreaterThanOrEqual(diff.height, 190)
            XCTAssertGreaterThanOrEqual(diff.width, 560)
            XCTAssertLessThanOrEqual(diff.width, Spectrum.Metric.threadWidth)
            if let captures {
                let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: image)
                let bytes = try XCTUnwrap(image.representation(using: .png, properties: [:]))
                let output = URL(fileURLWithPath: captures, isDirectory: true)
                try bytes.write(to: output.appendingPathComponent(dark ? "review-dark.png" : "review-light.png"))
            }
            try clickReviewControl(apply, in: window)
            XCTAssertEqual(decisions, [true])
        }
    }

    func testReviewDiffUsesLineColumnsInsteadOfPatchHeaders() throws {
        let diff = try XCTUnwrap(NativeAgentReviewDiff(original: "Old line\n", proposed: "New line\n"))
        XCTAssertFalse(diff.text.contains("@@"))
        XCTAssertTrue(diff.text.contains("1\t\t- Old line"))
        XCTAssertTrue(diff.text.contains("\t1\t+ New line"))
        XCTAssertEqual(diff.highlights.count, 2)
    }

    func testNewFileReviewShowsOnlyTheProposedContents() async throws {
        let proposal = "Garden notes\nA second line\n"
        let call = NativeWorkspaceToolCall(callID: "fixture-create", grantID: "fixture",
            toolName: "createFile", arguments: .init(path: "garden.txt", text: proposal))
        let review = try NativeAgentMutationReview(call: call, oldText: nil, sourceIdentity: nil,
                                                  proposedText: proposal)
        let host = NSHostingView(rootView: NativeAgentMutationReviewView(review: review,
            decide: { _ in }, stop: {}, isInline: true)
            .environment(\.measuresAgentReviewControls, true)
            .frame(width: 640, height: 450))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 640, height: 450),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        _ = try await reviewControl("agentReview.applyChange", in: host)
        XCTAssertNil(reviewMarker("agentReview.fullFiles", in: host))
        XCTAssertNil(reviewMarker("agentReview.unifiedDiff", in: host))
        func textViews(_ view: NSView) -> [NSTextView] {
            if let scroll = view as? NSScrollView, let textView = scroll.documentView as? NSTextView {
                return [textView]
            }
            return view.subviews.flatMap(textViews)
        }
        XCTAssertEqual(textViews(host).map(\.string), [proposal])
    }

    private func reviewMarker(_ id: String, in view: NSView) -> NativeAgentReviewMarker? {
        if let marker = view as? NativeAgentReviewMarker, marker.controlID == id { return marker }
        for child in view.subviews {
            if let match = reviewMarker(id, in: child) { return match }
        }
        return nil
    }

    private func reviewControl(_ id: String, in host: NSView) async throws -> NativeAgentReviewMarker {
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            host.layoutSubtreeIfNeeded()
            if let marker = reviewMarker(id, in: host), !marker.bounds.isEmpty {
                return marker
            }
            try await Task.sleep(for: .milliseconds(20))
        } while ContinuousClock.now < deadline
        return try XCTUnwrap(reviewMarker(id, in: host), "Could not find \(id) in the fixture")
    }

    private func clickReviewControl(_ marker: NativeAgentReviewMarker, in window: NSWindow) throws {
        XCTAssertTrue(marker.window === window)
        let point = marker.convert(NSPoint(x: marker.bounds.midX, y: marker.bounds.midY), to: nil)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
        }
        window.postEvent(try event(.leftMouseUp), atStart: true)
        window.sendEvent(try event(.leftMouseDown))
        if let release = NSApp.nextEvent(matching: [.leftMouseUp], until: .distantPast,
                                         inMode: .default, dequeue: true),
           release.windowNumber == window.windowNumber {
            window.sendEvent(release)
        }
    }
#endif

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
