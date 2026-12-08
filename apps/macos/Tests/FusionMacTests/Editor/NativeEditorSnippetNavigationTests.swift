import AppKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// Tab/Shift-Tab/Escape navigation across the placeholders of one already
/// accepted semantic completion. No document coordinator, filesystem, helper or
/// provider is exercised: every case drives the real native editor session.
@MainActor
final class NativeEditorSnippetNavigationTests: XCTestCase {
    // MARK: - Forward, backward and final navigation

    func testForwardTabSelectsEachArgumentThenTheInsertionEndAndExits() throws {
        let editor = try editable("")
        defer { editor.dispose() }
        try accept(editor, call())

        XCTAssertEqual(editor.document.text, "f(a, b)")
        XCTAssertEqual(editor.selectedRange, NSRange(location: 2, length: 1))
        XCTAssertTrue(editor.hasActiveSnippetPlaceholders)

        XCTAssertTrue(editor.advanceSnippetPlaceholder(reverse: false))
        XCTAssertEqual(editor.selectedRange, NSRange(location: 5, length: 1))
        XCTAssertTrue(editor.hasActiveSnippetPlaceholders)

        // The final forward step lands on the insertion end and ends navigation.
        XCTAssertTrue(editor.advanceSnippetPlaceholder(reverse: false))
        XCTAssertEqual(editor.selectedRange, NSRange(location: 7, length: 0))
        XCTAssertFalse(editor.hasActiveSnippetPlaceholders)
        XCTAssertEqual(editor.document.text, "f(a, b)")
    }

    func testShiftTabSelectsThePreviousArgumentAndClampsAtTheFirst() throws {
        let editor = try editable("")
        defer { editor.dispose() }
        try accept(editor, call())

        XCTAssertTrue(editor.advanceSnippetPlaceholder(reverse: false))
        XCTAssertEqual(editor.selectedRange, NSRange(location: 5, length: 1))
        XCTAssertTrue(editor.advanceSnippetPlaceholder(reverse: true))
        XCTAssertEqual(editor.selectedRange, NSRange(location: 2, length: 1))
        // Backward from the first argument stays there rather than exiting.
        XCTAssertTrue(editor.advanceSnippetPlaceholder(reverse: true))
        XCTAssertEqual(editor.selectedRange, NSRange(location: 2, length: 1))
        XCTAssertTrue(editor.hasActiveSnippetPlaceholders)
    }

    func testNavigationWalksTheFullThirtyTwoPlaceholderBound() throws {
        let editor = try editable("")
        defer { editor.dispose() }
        let count = NativeEditorSnippetNavigation.maximumPlaceholders
        let item = completion(insertText: String(repeating: "a", count: count),
                              range: NSRange(location: 0, length: 0),
                              placeholders: (0..<count).map { NSRange(location: $0, length: 1) })
        try accept(editor, item)

        for offset in 0..<count {
            XCTAssertEqual(editor.selectedRange, NSRange(location: offset, length: 1), "argument \(offset)")
            XCTAssertTrue(editor.advanceSnippetPlaceholder(reverse: false))
        }
        XCTAssertEqual(editor.selectedRange, NSRange(location: count, length: 0))
        XCTAssertFalse(editor.hasActiveSnippetPlaceholders)
    }

    // MARK: - Ordinary Tab

    func testOrdinaryTabStaysOrdinaryWithoutAndAfterNavigation() throws {
        let editor = try editable("")
        let host = NativeEditorMountView()
        host.bind(editor)
        defer { host.unbind(); editor.dispose() }
        let view = try nativeText(in: host)

        view.insertTab(nil)
        XCTAssertEqual(editor.document.text, "\t")

        try editor.select(range: NSRange(location: 1, length: 0))
        try accept(editor, call(at: 1))
        XCTAssertTrue(editor.hasActiveSnippetPlaceholders)
        view.insertTab(nil)
        XCTAssertEqual(editor.selectedRange, NSRange(location: 6, length: 1))
        XCTAssertEqual(editor.document.text, "\tf(a, b)")

        // Exhausting the arguments returns Tab to ordinary indentation.
        view.insertTab(nil)
        XCTAssertFalse(editor.hasActiveSnippetPlaceholders)
        view.insertTab(nil)
        XCTAssertEqual(editor.document.text, "\tf(a, b)\t")
    }

    func testCompletionWithoutArgumentsStartsNoNavigation() throws {
        let editor = try editable("")
        defer { editor.dispose() }
        try accept(editor, completion(insertText: "done", range: NSRange(location: 0, length: 0)))

        XCTAssertEqual(editor.selectedRange, NSRange(location: 4, length: 0))
        XCTAssertFalse(editor.hasActiveSnippetPlaceholders)
        XCTAssertFalse(editor.advanceSnippetPlaceholder(reverse: false))
    }

    // MARK: - Edits inside the active argument

    func testEmojiInsertionInsideActiveArgumentShiftsLaterArguments() throws {
        let editor = try editable("")
        let host = NativeEditorMountView()
        host.bind(editor)
        defer { host.unbind(); editor.dispose() }
        let view = try nativeText(in: host)
        try accept(editor, call())

        // "😀x" is three UTF-16 units replacing one, so later arguments move by two.
        view.insertText("😀x", replacementRange: NSRange(location: 2, length: 1))
        XCTAssertEqual(editor.document.text, "f(😀x, b)")
        XCTAssertTrue(editor.hasActiveSnippetPlaceholders)

        XCTAssertTrue(editor.advanceSnippetPlaceholder(reverse: false))
        XCTAssertEqual(editor.selectedRange, NSRange(location: 7, length: 1))
        XCTAssertEqual((editor.document.text as NSString).substring(with: editor.selectedRange), "b")

        XCTAssertTrue(editor.advanceSnippetPlaceholder(reverse: false))
        XCTAssertEqual(editor.selectedRange, NSRange(location: 9, length: 0))
        XCTAssertFalse(editor.hasActiveSnippetPlaceholders)
    }

    func testDeletionInsideActiveArgumentShiftsLaterArgumentsBack() throws {
        let editor = try editable("")
        let host = NativeEditorMountView()
        host.bind(editor)
        defer { host.unbind(); editor.dispose() }
        let view = try nativeText(in: host)
        try accept(editor, call())

        // Select the argument and delete it the way a user would.
        view.setSelectedRange(NSRange(location: 2, length: 1))
        XCTAssertTrue(editor.hasActiveSnippetPlaceholders)
        view.deleteBackward(nil)
        XCTAssertEqual(editor.document.text, "f(, b)")
        XCTAssertTrue(editor.hasActiveSnippetPlaceholders)

        XCTAssertTrue(editor.advanceSnippetPlaceholder(reverse: false))
        XCTAssertEqual(editor.selectedRange, NSRange(location: 4, length: 1))
        XCTAssertEqual((editor.document.text as NSString).substring(with: editor.selectedRange), "b")
    }

    func testRepeatedEditsInsideActiveArgumentKeepNavigationUsable() throws {
        let editor = try editable("")
        let host = NativeEditorMountView()
        host.bind(editor)
        defer { host.unbind(); editor.dispose() }
        let view = try nativeText(in: host)
        try accept(editor, call())

        view.insertText("one", replacementRange: NSRange(location: 2, length: 1))
        view.insertText("😀", replacementRange: NSRange(location: 5, length: 0))
        XCTAssertEqual(editor.document.text, "f(one😀, b)")
        XCTAssertTrue(editor.hasActiveSnippetPlaceholders)
        XCTAssertTrue(editor.advanceSnippetPlaceholder(reverse: false))
        XCTAssertEqual((editor.document.text as NSString).substring(with: editor.selectedRange), "b")
    }

    // MARK: - Invalidation

    func testEditOutsideOrPartlyOutsideActiveArgumentEndsNavigation() throws {
        let outside = try editable("")
        let outsideHost = NativeEditorMountView()
        outsideHost.bind(outside)
        defer { outsideHost.unbind(); outside.dispose() }
        try accept(outside, call())
        try nativeText(in: outsideHost).insertText("z", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertFalse(outside.hasActiveSnippetPlaceholders)
        XCTAssertFalse(outside.advanceSnippetPlaceholder(reverse: false))

        // A change starting inside the argument but reaching past it is refused.
        let straddling = try editable("")
        let straddlingHost = NativeEditorMountView()
        straddlingHost.bind(straddling)
        defer { straddlingHost.unbind(); straddling.dispose() }
        try accept(straddling, call())
        try nativeText(in: straddlingHost).insertText("z", replacementRange: NSRange(location: 2, length: 3))
        XCTAssertFalse(straddling.hasActiveSnippetPlaceholders)
    }

    func testUnrelatedSelectionChangeEndsNavigationButCaretInsideArgumentDoesNot() throws {
        let editor = try editable("")
        let host = NativeEditorMountView()
        host.bind(editor)
        defer { host.unbind(); editor.dispose() }
        let view = try nativeText(in: host)
        try accept(editor, call())

        // Inside the active argument, including its exact end, stays available.
        view.setSelectedRange(NSRange(location: 3, length: 0))
        XCTAssertTrue(editor.hasActiveSnippetPlaceholders)

        view.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertFalse(editor.hasActiveSnippetPlaceholders)
        XCTAssertFalse(editor.advanceSnippetPlaceholder(reverse: false))
    }

    func testSuspensionCompositionRebindAndDisposalEndNavigation() throws {
        let suspended = try editable("")
        try accept(suspended, call())
        suspended.suspendEditing(true)
        XCTAssertFalse(suspended.hasActiveSnippetPlaceholders)
        suspended.suspendEditing(false)
        XCTAssertFalse(suspended.hasActiveSnippetPlaceholders)
        suspended.dispose()

        let composing = try editable("")
        try accept(composing, call())
        composing.beginCompositionMutation()
        XCTAssertFalse(composing.hasActiveSnippetPlaceholders)
        composing.endCompositionMutation()
        XCTAssertFalse(composing.hasActiveSnippetPlaceholders)
        composing.dispose()

        let rebound = try editable("")
        try accept(rebound, call())
        XCTAssertFalse(rebound.bindLanguageService(nil, documentID: nil))
        XCTAssertFalse(rebound.hasActiveSnippetPlaceholders)
        rebound.dispose()

        let disposed = try editable("")
        try accept(disposed, call())
        disposed.dispose()
        XCTAssertFalse(disposed.hasActiveSnippetPlaceholders)
        XCTAssertFalse(disposed.advanceSnippetPlaceholder(reverse: false))
    }

    /// A new completion request ends the previous completion's arguments, and
    /// nothing about requesting or cancelling it may bring them back.
    func testNewCompletionRequestEndsNavigationAndCannotReviveIt() throws {
        let editor = try editable("")
        let host = NativeEditorMountView()
        host.bind(editor)
        defer { host.unbind(); editor.dispose() }
        let view = try nativeText(in: host)
        try accept(editor, call())
        XCTAssertTrue(editor.hasActiveSnippetPlaceholders)

        // The request is refused here (no key window or bound service), and the
        // previous arguments end anyway.
        XCTAssertFalse(editor.requestSemanticCompletion())
        XCTAssertFalse(editor.hasActiveSnippetPlaceholders)
        XCTAssertFalse(editor.advanceSnippetPlaceholder(reverse: false))
        XCTAssertFalse(editor.advanceSnippetPlaceholder(reverse: true))
        XCTAssertFalse(editor.exitSnippetPlaceholders())
        XCTAssertEqual(editor.document.text, "f(a, b)")

        // Cancelling that request does not restore them.
        editor.completionDidInvalidate()
        XCTAssertFalse(editor.hasActiveSnippetPlaceholders)

        // Neither does a later edit shaped exactly like an in-argument edit: it
        // is now an ordinary change with no navigation attached.
        view.insertText("z", replacementRange: NSRange(location: 2, length: 1))
        XCTAssertEqual(editor.document.text, "f(z, b)")
        XCTAssertFalse(editor.hasActiveSnippetPlaceholders)
        XCTAssertFalse(editor.advanceSnippetPlaceholder(reverse: false))

        // Tab is ordinary indentation again.
        try editor.select(range: NSRange(location: 7, length: 0))
        view.insertTab(nil)
        XCTAssertEqual(editor.document.text, "f(z, b)\t")
    }

    /// Detaching a source invalidates the session's liveness leaf without
    /// changing its retained binding, so navigation must stop on that signal.
    func testSourceDetachmentEndsNavigation() throws {
        let liveness = ProjectFileWriteLivenessLeaf()
        let editor = NativeEditorSession(
            document: EditorDocument(baseline: try EditorTextCodec.decode(Data())),
            fileWriteSourceLiveness: liveness)
        defer { editor.dispose() }
        try accept(editor, call())
        XCTAssertTrue(editor.hasActiveSnippetPlaceholders)

        liveness.invalidateAndWait()
        XCTAssertFalse(editor.hasActiveSnippetPlaceholders)
        XCTAssertFalse(editor.advanceSnippetPlaceholder(reverse: false))
    }

    /// The exact invalidation the text view performs when it resigns focus.
    func testFocusLossInvalidationRouteEndsNavigation() throws {
        let editor = try editable("")
        let host = NativeEditorMountView()
        host.bind(editor)
        defer { host.unbind(); editor.dispose() }
        try accept(editor, call())

        editor.completionDidInvalidate()
        XCTAssertFalse(editor.hasActiveSnippetPlaceholders)
    }

    func testEndedNavigationIsNeverRevived() throws {
        let editor = try editable("")
        defer { editor.dispose() }
        try accept(editor, call())

        XCTAssertTrue(editor.exitSnippetPlaceholders())
        XCTAssertFalse(editor.hasActiveSnippetPlaceholders)
        XCTAssertFalse(editor.exitSnippetPlaceholders())
        XCTAssertFalse(editor.advanceSnippetPlaceholder(reverse: false))
        XCTAssertFalse(editor.advanceSnippetPlaceholder(reverse: true))
        XCTAssertFalse(editor.hasActiveSnippetPlaceholders)
    }

    // MARK: - Escape and undo

    func testEscapeExitsWithoutMutatingTextSelectionOrRevision() throws {
        let editor = try editable("")
        let host = NativeEditorMountView()
        host.bind(editor)
        defer { host.unbind(); editor.dispose() }
        let view = try nativeText(in: host)
        try accept(editor, call())
        let revision = editor.document.revision
        let selection = editor.selectedRange

        view.cancelOperation(nil)
        XCTAssertFalse(editor.hasActiveSnippetPlaceholders)
        XCTAssertEqual(editor.document.text, "f(a, b)")
        XCTAssertEqual(editor.document.revision, revision)
        XCTAssertEqual(editor.selectedRange, selection)
    }

    func testUndoEndsNavigationAndKeepsTheCompletionAsOneStep() throws {
        let editor = try editable("")
        defer { editor.dispose() }
        try accept(editor, call())

        XCTAssertTrue(editor.undo())
        XCTAssertEqual(editor.document.text, "")
        XCTAssertFalse(editor.hasActiveSnippetPlaceholders)
        XCTAssertTrue(editor.redo())
        XCTAssertEqual(editor.document.text, "f(a, b)")
        // Redo restores text only; it does not resume navigation.
        XCTAssertFalse(editor.hasActiveSnippetPlaceholders)
    }

    func testNavigationAddsNoUndoEntryOrRevisionChange() throws {
        let editor = try editable("")
        defer { editor.dispose() }
        try accept(editor, call())
        let revision = editor.document.revision

        XCTAssertTrue(editor.advanceSnippetPlaceholder(reverse: false))
        XCTAssertTrue(editor.advanceSnippetPlaceholder(reverse: true))
        XCTAssertTrue(editor.advanceSnippetPlaceholder(reverse: false))
        XCTAssertEqual(editor.document.revision, revision)
        XCTAssertEqual(editor.document.text, "f(a, b)")

        // One undo still removes the whole completion, so navigation recorded
        // no history of its own.
        XCTAssertTrue(editor.undo())
        XCTAssertEqual(editor.document.text, "")
        XCTAssertFalse(editor.undo())
    }

    // MARK: - Fixtures

    private func editable(_ text: String) throws -> NativeEditorSession {
        NativeEditorSession(document: EditorDocument(baseline: try EditorTextCodec.decode(Data(text.utf8))))
    }

    /// `f(a, b)` with each argument as a one-unit placeholder.
    private func call(at location: Int = 0) -> NativeLanguageServicePresentation.Completion {
        completion(insertText: "f(a, b)", range: NSRange(location: location, length: 0),
                   placeholders: [NSRange(location: 2, length: 1), NSRange(location: 5, length: 1)])
    }

    private func completion(insertText: String, range: NSRange,
                            placeholders: [NSRange] = []) -> NativeLanguageServicePresentation.Completion {
        .init(label: "fixture", insertText: insertText, range: range, placeholders: placeholders)
    }

    private func accept(_ editor: NativeEditorSession,
                        _ item: NativeLanguageServicePresentation.Completion) throws {
        XCTAssertTrue(editor.insertLanguageServiceCompletion(item,
            expectedRevision: editor.document.revision,
            expectedGeneration: editor.languageServiceGeneration,
            expectedSelection: editor.selectedRange))
    }

    private func nativeText(in host: NativeEditorMountView) throws -> NSTextView {
        let scroll = try XCTUnwrap(host.subviews.first as? NSScrollView)
        return try XCTUnwrap(scroll.documentView as? NSTextView)
    }
}
