import AppKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// AppKit objects with supplied strings only: no application, window, picker,
/// files, event injection or claims about real IME/keyboard accessibility.
@MainActor
final class NativeEditorSessionTests: XCTestCase {
    func testIndependentDocumentsUndoRedoAndExactBaseline() throws {
        let first = try session("first"), second = try session("second")
        defer { first.dispose(); second.dispose() }
        try first.replaceText("changed")
        XCTAssertEqual(first.document.text, "changed")
        XCTAssertTrue(first.document.isModified)
        XCTAssertEqual(second.document.text, "second")
        XCTAssertFalse(second.canUndo)
        XCTAssertTrue(first.undo())
        XCTAssertEqual(first.document.text, "first")
        XCTAssertFalse(first.document.isModified)
        XCTAssertTrue(first.redo())
        XCTAssertEqual(first.document.text, "changed")
        XCTAssertEqual(first.document.revision, 4)
    }

    func testSameByteCommandDoesNotChangeRevisionHistoryOrSelection() throws {
        let subject = try session("hello")
        defer { subject.dispose() }
        try subject.select(range: NSRange(location: 1, length: 2))
        try subject.replaceText("hello")
        XCTAssertEqual(subject.document.revision, 1)
        XCTAssertEqual(subject.selectedRange, NSRange(location: 1, length: 2))
        XCTAssertEqual(subject.logicalUndoBytes, 0)
        XCTAssertFalse(subject.canUndo)
    }

    func testNativeIdenticalReplacementDoesNotCreateUnchargedUndoGroup() throws {
        let subject = try session("base")
        let host = NativeEditorMountView()
        host.bind(subject)
        defer { host.unbind(); subject.dispose() }
        let text = try nativeText(in: host)
        for _ in 0..<10 { text.insertText("base", replacementRange: NSRange(location: 0, length: 4)) }
        XCTAssertEqual(subject.document.revision, 1)
        XCTAssertEqual(subject.logicalUndoBytes, 0)
        XCTAssertFalse(subject.canUndo)
        try subject.replaceText("new")
        XCTAssertTrue(subject.undo())
        XCTAssertEqual(subject.document.text, "base")
        XCTAssertFalse(subject.undo())
    }

    func testCanonicalEquivalentAndMixedLineEndingsRemainByteExact() throws {
        let original = "é\r\nx\ry\nz\n"
        let changed = "e\u{301}\r\nx\ry\nz\n"
        let subject = try session(original)
        defer { subject.dispose() }
        try subject.replaceText(changed)
        XCTAssertEqual(Data(subject.document.text.utf8), Data(changed.utf8))
        XCTAssertTrue(subject.document.isModified)
        XCTAssertTrue(subject.undo())
        XCTAssertEqual(Data(subject.document.text.utf8), Data(original.utf8))
        XCTAssertFalse(subject.document.isModified)
    }

    func testOversizedAndNULCommandsRejectBeforeChangingTextOrUndo() throws {
        let subject = try session("base")
        defer { subject.dispose() }
        try subject.replaceText("accepted")
        let revision = subject.document.revision, charge = subject.logicalUndoBytes
        XCTAssertThrowsError(try subject.replaceText(String(repeating: "x", count: EditorTextLimits.maximumFileBytes + 1))) {
            XCTAssertEqual($0 as? EditorTextError, .byteLimit)
        }
        XCTAssertThrowsError(try subject.replaceText("a\0b")) {
            XCTAssertEqual($0 as? EditorTextError, .binaryContent)
        }
        XCTAssertEqual(subject.document.text, "accepted")
        XCTAssertEqual(subject.document.revision, revision)
        XCTAssertEqual(subject.logicalUndoBytes, charge)
        XCTAssertNotNil(subject.statusMessage)
        XCTAssertTrue(subject.undo())
        XCTAssertEqual(subject.document.text, "base")
    }

    func testNativeTypingPathUpdatesCommittedDocumentAndUndo() throws {
        let subject = try session("abc")
        let host = NativeEditorMountView(frame: NSRect(x: 0, y: 0, width: 500, height: 300))
        host.bind(subject)
        defer { host.unbind(); subject.dispose() }
        let text = try nativeText(in: host)
        text.insertText("D", replacementRange: NSRange(location: 1, length: 1))
        XCTAssertEqual(subject.document.text, "aDc")
        XCTAssertTrue(subject.undo())
        XCTAssertEqual(subject.document.text, "abc")
    }

    func testNativeUndoManagerRouteRefreshesObservedAvailability() throws {
        let subject = try session("base")
        let host = NativeEditorMountView()
        host.bind(subject)
        defer { host.unbind(); subject.dispose() }
        let text = try nativeText(in: host)
        try subject.replaceText("new")
        let manager = try XCTUnwrap(text.undoManager)
        manager.undo()
        XCTAssertEqual(subject.document.text, "base")
        XCTAssertFalse(subject.canUndo)
        XCTAssertTrue(subject.canRedo)
        manager.redo()
        XCTAssertEqual(subject.document.text, "new")
        XCTAssertTrue(subject.canUndo)
        XCTAssertFalse(subject.canRedo)
    }

    func testNativeOversizedReplacementIsRejectedAndKeepsPreviousUndo() throws {
        let subject = try session("base")
        let host = NativeEditorMountView()
        host.bind(subject)
        defer { host.unbind(); subject.dispose() }
        try subject.replaceText("accepted")
        let text = try nativeText(in: host)
        text.insertText(String(repeating: "x", count: EditorTextLimits.maximumFileBytes + 1),
                        replacementRange: NSRange(location: 0, length: 8))
        XCTAssertEqual(subject.document.text, "accepted")
        XCTAssertEqual(text.string, "accepted")
        XCTAssertTrue(subject.undo())
        XCTAssertEqual(subject.document.text, "base")
    }

    func testSelectionRejectsSurrogateSplitAndOutOfBoundsThenUsesNativeGraphemeSelection() throws {
        let subject = try session("😀e\u{301}")
        defer { subject.dispose() }
        XCTAssertThrowsError(try subject.select(range: NSRange(location: 1, length: 0)))
        XCTAssertThrowsError(try subject.select(range: NSRange(location: NSNotFound, length: 0)))
        XCTAssertThrowsError(try subject.select(range: NSRange(location: 0, length: Int.max)))
        for range in [NSRange(location: -1, length: 0), NSRange(location: Int.min, length: 0),
                      NSRange(location: 0, length: -1), NSRange(location: 0, length: Int.min),
                      NSRange(location: Int.max, length: Int.max)] {
            XCTAssertThrowsError(try subject.select(range: range)) {
                XCTAssertEqual($0 as? NativeEditorError, .invalidRange)
            }
        }
        try subject.select(range: NSRange(location: 3, length: 1))
        // AppKit deliberately expands a combining-scalar range to its composed
        // character; the API rejects invalid UTF-16, not native selection rules.
        XCTAssertEqual(subject.selectedRange, NSRange(location: 2, length: 2))
    }

    func testDelegateRejectsNegativeAndOverflowingRangesBeforeFoundationAccess() throws {
        let subject = try session("base")
        let host = NativeEditorMountView()
        host.bind(subject)
        defer { host.unbind(); subject.dispose() }
        let text = try nativeText(in: host)
        for range in [NSRange(location: -1, length: 0), NSRange(location: Int.min, length: 0),
                      NSRange(location: 0, length: -1), NSRange(location: 0, length: Int.min),
                      NSRange(location: Int.max, length: Int.max)] {
            XCTAssertFalse(subject.textView(text, shouldChangeTextInRanges: [NSValue(range: range)],
                                            replacementStrings: ["x"]))
        }
        XCTAssertEqual(subject.document.text, "base")
        XCTAssertEqual(subject.logicalUndoBytes, 0)
    }

    func testMultiRangeValidationIsRealDelegateAndBoundsAggregateBeforeMutation() throws {
        let subject = try session("base")
        let host = NativeEditorMountView()
        host.bind(subject)
        defer { host.unbind(); subject.dispose() }
        let text = try nativeText(in: host)
        XCTAssertTrue(subject.responds(to: #selector(NSTextViewDelegate.textView(_:shouldChangeTextInRanges:replacementStrings:))))
        let ranges = [NSValue(range: NSRange(location: 0, length: 1)), NSValue(range: NSRange(location: 2, length: 1))]
        let fragment = String(repeating: "x", count: 600_000)
        XCTAssertFalse(text.shouldChangeText(inRanges: ranges, replacementStrings: [fragment, fragment]))
        XCTAssertEqual(subject.document.text, "base")
        XCTAssertEqual(subject.logicalUndoBytes, 0)
        XCTAssertFalse(subject.canUndo)
        let many = Array(repeating: NSValue(range: NSRange(location: 0, length: 0)),
                         count: NativeEditorSession.maximumReplacementRanges + 1)
        XCTAssertFalse(text.shouldChangeText(inRanges: many, replacementStrings: Array(repeating: "", count: many.count)))
        XCTAssertFalse(subject.canUndo)
    }

    func testMarkedCompositionBlocksCloseAndProgrammaticReplacementUntilCommit() throws {
        let subject = try session("base")
        let host = NativeEditorMountView()
        host.bind(subject)
        defer { host.unbind(); subject.dispose() }
        let text = try nativeText(in: host)
        text.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0),
                           replacementRange: NSRange(location: 0, length: 4))
        XCTAssertTrue(text.hasMarkedText())
        XCTAssertTrue(subject.isComposing)
        XCTAssertEqual(subject.document.text, "base")
        XCTAssertNil(subject.prepareForClose())
        XCTAssertThrowsError(try subject.replaceText("other")) {
            XCTAssertEqual($0 as? NativeEditorError, .compositionInProgress)
        }
        text.unmarkText()
        XCTAssertFalse(subject.isComposing)
        XCTAssertEqual(subject.document.text, "仮")
        let intent = try XCTUnwrap(subject.prepareForClose())
        XCTAssertTrue(subject.document.matches(intent))
    }

    func testClosePreparationDoesNotMutateRevisionAndOldIntentBecomesStale() throws {
        let subject = try session("base")
        defer { subject.dispose() }
        let intent = try XCTUnwrap(subject.prepareForClose())
        XCTAssertEqual(subject.document.revision, 1)
        try subject.replaceText("new")
        XCTAssertFalse(subject.document.matches(intent))
    }

    func testInvalidMarkedTextIsRejectedBeforeCommitAndValidCompositionCanUndoRedo() throws {
        let subject = try session("base")
        let host = NativeEditorMountView()
        host.bind(subject)
        defer { host.unbind(); subject.dispose() }
        let text = try nativeText(in: host)
        try subject.replaceText("accepted")
        let revision = subject.document.revision, charge = subject.logicalUndoBytes
        for invalid in ["a\0b", String(repeating: "x", count: EditorTextLimits.maximumFileBytes + 1)] {
            text.setMarkedText(invalid, selectedRange: NSRange(location: 0, length: 0),
                               replacementRange: NSRange(location: 0, length: 8))
            XCTAssertEqual(subject.document.text, "accepted")
            XCTAssertEqual(subject.document.revision, revision)
            XCTAssertEqual(text.string, "accepted")
            XCTAssertEqual(subject.logicalUndoBytes, charge)
            text.unmarkText()
        }
        text.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0),
                           replacementRange: NSRange(location: 0, length: 8))
        text.unmarkText()
        XCTAssertEqual(subject.document.text, "仮")
        XCTAssertTrue(subject.undo())
        XCTAssertEqual(subject.document.text, "accepted")
        XCTAssertTrue(subject.redo())
        XCTAssertEqual(subject.document.text, "仮")
    }

    func testIdenticalIMEFinalInsertCommitsMarkedTextExactlyOnceAndSupportsUndoRedo() throws {
        let subject = try session("base")
        let host = NativeEditorMountView()
        host.bind(subject)
        defer { host.unbind(); subject.dispose() }
        let text = try nativeText(in: host)
        text.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0),
                           replacementRange: NSRange(location: 0, length: 4))
        XCTAssertEqual(subject.document.revision, 1)
        text.insertText("仮", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(text.hasMarkedText())
        XCTAssertFalse(subject.isComposing)
        XCTAssertEqual(subject.document.text, "仮")
        XCTAssertEqual(subject.document.revision, 2)
        XCTAssertTrue(subject.undo())
        XCTAssertEqual(subject.document.text, "base")
        XCTAssertTrue(subject.redo())
        XCTAssertEqual(subject.document.text, "仮")
    }

    func testRejectedIMEFinalInsertPreservesMarkedTextAndPreviousCommittedModel() throws {
        let subject = try session("base")
        let host = NativeEditorMountView()
        host.bind(subject)
        defer { host.unbind(); subject.dispose() }
        let text = try nativeText(in: host)
        text.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0),
                           replacementRange: NSRange(location: 0, length: 4))
        let charge = subject.logicalUndoBytes
        for invalid in ["a\0b", String(repeating: "x", count: EditorTextLimits.maximumFileBytes + 1)] {
            text.insertText(invalid, replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertTrue(text.hasMarkedText())
            XCTAssertEqual(text.string, "仮")
            XCTAssertEqual(subject.document.text, "base")
            XCTAssertEqual(subject.document.revision, 1)
            XCTAssertEqual(subject.logicalUndoBytes, charge)
        }
        text.insertText("確定", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(subject.document.text, "確定")
        XCTAssertEqual(subject.document.revision, 2)
        XCTAssertTrue(subject.undo())
        XCTAssertEqual(subject.document.text, "base")
    }

    func testThirtyTwoUndoGroupsLimitIsIndependentOfLogicalPayloadLimit() throws {
        let subject = try session("0")
        defer { subject.dispose() }
        for index in 1...40 { try subject.replaceText(String(index)) }
        var count = 0
        while subject.undo() { count += 1; if count > 40 { XCTFail("Unbounded undo"); break } }
        XCTAssertEqual(count, NativeEditorSession.maximumUndoGroups)
        XCTAssertEqual(subject.document.text, "8")
    }

    func testLogicalHistoryResetIsVisibleAndOnlyAfterValidMutation() throws {
        let initial = String(repeating: "a", count: 800_000)
        let subject = try session(initial)
        defer { subject.dispose() }
        try subject.replaceText(String(repeating: "b", count: 800_000))
        try subject.replaceText(String(repeating: "c", count: 800_000))
        let priorCharge = subject.logicalUndoBytes
        XCTAssertGreaterThan(priorCharge, 6_000_000)
        XCTAssertThrowsError(try subject.replaceText(String(repeating: "x", count: 1_100_000)))
        XCTAssertEqual(subject.logicalUndoBytes, priorCharge)
        try subject.replaceText(String(repeating: "d", count: 800_000))
        XCTAssertLessThan(subject.logicalUndoBytes, priorCharge)
        XCTAssertLessThanOrEqual(subject.logicalUndoBytes, NativeEditorSession.maximumLogicalUndoBytes)
        XCTAssertTrue(subject.statusMessage?.contains("Undo history was cleared") == true)
        XCTAssertEqual(subject.document.text.utf8.first, Character("d").asciiValue)
        XCTAssertTrue(subject.undo())
        XCTAssertEqual(subject.document.text.utf8.first, Character("c").asciiValue)
        XCTAssertFalse(subject.undo())
    }

    func testUndoRedoDoesNotRefundLogicalHistoryCharge() throws {
        let subject = try session("a")
        defer { subject.dispose() }
        try subject.replaceText("b")
        let charge = subject.logicalUndoBytes
        for _ in 0..<5 { XCTAssertTrue(subject.undo()); XCTAssertTrue(subject.redo()) }
        XCTAssertEqual(subject.logicalUndoBytes, charge)
        XCTAssertTrue(subject.undo())
        try subject.replaceText("alternate")
        XCTAssertGreaterThan(subject.logicalUndoBytes, charge)
        XCTAssertFalse(subject.canRedo)
    }

    func testDisposedSessionRejectsLateNativeAndProgrammaticEdits() throws {
        let subject = try session("base")
        let host = NativeEditorMountView()
        host.bind(subject)
        let text = try nativeText(in: host)
        try subject.replaceText("retained")
        subject.dispose()
        text.insertText("late", replacementRange: NSRange(location: 0, length: 8))
        text.setMarkedText("late", selectedRange: NSRange(location: 0, length: 0),
                           replacementRange: NSRange(location: 0, length: 8))
        XCTAssertThrowsError(try subject.replaceText("late")) {
            XCTAssertEqual($0 as? NativeEditorError, .closed)
        }
        XCTAssertEqual(subject.document.text, "retained")
        XCTAssertEqual(text.string, "retained")
        XCTAssertTrue(host.subviews.isEmpty)
        XCTAssertNil(subject.prepareForClose())
        XCTAssertFalse(subject.undo())
        XCTAssertFalse(subject.redo())
        XCTAssertFalse(subject.showFind())
        XCTAssertFalse(subject.canUndo)
        subject.dispose()
    }

    private func session(_ text: String) throws -> NativeEditorSession {
        NativeEditorSession(document: EditorDocument(baseline: try EditorTextCodec.decode(Data(text.utf8))))
    }

    private func nativeText(in host: NativeEditorMountView) throws -> NSTextView {
        let scroll = try XCTUnwrap(host.subviews.first as? NSScrollView)
        return try XCTUnwrap(scroll.documentView as? NSTextView)
    }
}
