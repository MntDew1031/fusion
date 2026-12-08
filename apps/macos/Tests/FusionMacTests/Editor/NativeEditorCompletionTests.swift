import AppKit
import CryptoKit
import FusionCore
import XCTest
@testable import FusionMac

final class NativeEditorCompletionTests: XCTestCase {
    func testIdentifiersAndLanguageKeywordsHaveDeterministicUsefulRanking() {
        let text = "privateValue printValue printValue primary\npri" as NSString
        let result = NativeEditorCompletion.suggestions(in: text,
            selection: NSRange(location: text.length, length: 0), language: .swift)
        XCTAssertEqual(result?.range, NSRange(location: text.length - 3, length: 3))
        XCTAssertEqual(Array((result?.candidates ?? []).prefix(4)),
                       ["printValue", "primary", "privateValue", "private"])
    }

    func testExactCaseRanksBeforeCaseInsensitiveAndDuplicatesCollapse() {
        let text = "Format fooBar fooBar fo" as NSString
        let result = NativeEditorCompletion.suggestions(in: text,
            selection: NSRange(location: text.length, length: 0), language: .plain)
        XCTAssertEqual(result?.candidates, ["fooBar", "Format"])
    }

    func testUTF16PrefixRangeStartsAfterEmojiWithoutSplittingIt() {
        let text = "😀 valueName val" as NSString
        let result = NativeEditorCompletion.suggestions(in: text,
            selection: NSRange(location: text.length, length: 0), language: .swift)
        XCTAssertEqual(result?.range, NSRange(location: text.length - 3, length: 3))
        XCTAssertEqual(result?.candidates.first, "valueName")
        XCTAssertNil(NativeEditorCompletion.suggestions(in: text,
            selection: NSRange(location: 1, length: 0), language: .swift))
    }

    func testEmptyNumericSelectedAndMidIdentifierPositionsDoNotComplete() {
        for value in ["", "123", "valueTail"] {
            let text = value as NSString
            let location = value == "valueTail" ? 3 : text.length
            XCTAssertNil(NativeEditorCompletion.suggestions(in: text,
                selection: NSRange(location: location, length: 0), language: .swift))
        }
        XCTAssertNil(NativeEditorCompletion.suggestions(in: "value" as NSString,
            selection: NSRange(location: 0, length: 2), language: .swift))
        let numericLeading = "123privateValue pri" as NSString
        XCTAssertFalse(NativeEditorCompletion.suggestions(in: numericLeading,
            selection: NSRange(location: numericLeading.length, length: 0),
            language: .plain)?.candidates.contains("privateValue") == true)
    }

    func testScanAndResultCountsRemainHardBounded() {
        let identifiers = (0..<100).map { "preCandidate\($0)" }.joined(separator: " ")
        let text = (identifiers + " pre") as NSString
        let result = NativeEditorCompletion.suggestions(in: text,
            selection: NSRange(location: text.length, length: 0), language: .plain)
        XCTAssertEqual(result?.candidates.count, NativeEditorCompletion.maximumResults)

        let beyondWindow = ("prefixOutside " + String(repeating: "x", count: NativeEditorCompletion.maximumScanUTF16) + " pre") as NSString
        let bounded = NativeEditorCompletion.suggestions(in: beyondWindow,
            selection: NSRange(location: beyondWindow.length, length: 0), language: .plain)
        XCTAssertFalse(bounded?.candidates.contains("prefixOutside") == true)
    }

    func testIdentifierTruncatedAtRightScanBoundaryIsSkippedButWholeTokenIsKept() {
        let candidate = "preTruncatedSuffix"
        let head = "pre "
        let truncatedPadding = String(repeating: " ", count:
            NativeEditorCompletion.maximumScanUTF16 - (head as NSString).length - 3)
        let truncated = (head + truncatedPadding + candidate) as NSString
        XCTAssertNil(NativeEditorCompletion.suggestions(in: truncated,
            selection: NSRange(location: 3, length: 0), language: .plain))

        let wholePadding = String(repeating: " ", count:
            NativeEditorCompletion.maximumScanUTF16 - (head as NSString).length - (candidate as NSString).length)
        let whole = (head + wholePadding + candidate + " trailing") as NSString
        XCTAssertEqual(NativeEditorCompletion.suggestions(in: whole,
            selection: NSRange(location: 3, length: 0), language: .plain)?.candidates, [candidate])
    }

    func testKeywordsAreSpecificToConfiguredLanguage() {
        let text = "ret" as NSString
        XCTAssertEqual(NativeEditorCompletion.suggestions(in: text,
            selection: NSRange(location: text.length, length: 0), language: .swift)?.candidates, ["rethrows", "return"])
        XCTAssertEqual(NativeEditorCompletion.suggestions(in: text,
            selection: NSRange(location: text.length, length: 0), language: .python)?.candidates, ["return"])
        XCTAssertNil(NativeEditorCompletion.suggestions(in: text,
            selection: NSRange(location: text.length, length: 0), language: .plain))
    }
}

@MainActor
final class NativeEditorCompletionIntegrationTests: XCTestCase {
    func testAppKitCompletionAcceptanceUsesDocumentMutationAndNativeUndo() throws {
        let session = try editable("printValue pri")
        let host = NativeEditorMountView(); host.bind(session)
        defer { host.unbind(); session.dispose() }
        let view = try textView(host)
        session.configureLanguage(fileName: "Example.swift")
        try session.select(range: NSRange(location: (view.string as NSString).length, length: 0))
        let range = view.rangeForUserCompletion
        XCTAssertEqual(range, NSRange(location: 11, length: 3))
        var selected = -1
        let candidates = view.completions(forPartialWordRange: range, indexOfSelectedItem: &selected)
        XCTAssertEqual(candidates?.first, "printValue")
        XCTAssertEqual(selected, 0)

        let revision = session.document.revision
        view.insertCompletion("printValue", forPartialWordRange: range,
                              movement: NSTextMovement.tab.rawValue, isFinal: true)
        XCTAssertEqual(session.document.text, "printValue printValue")
        XCTAssertEqual(session.document.revision, revision + 1)
        XCTAssertTrue(session.undo())
        XCTAssertEqual(session.document.text, "printValue pri")
    }

    func testTentativeNavigationRetainsInvocationAndFinalAcceptanceIsOneUndoGroup() throws {
        let original = "printValue privateValue pri"
        let session = try editable(original)
        let host = NativeEditorMountView(); host.bind(session)
        defer { host.unbind(); session.dispose() }
        let view = try textView(host)
        session.configureLanguage(fileName: "Example.swift")
        try session.select(range: NSRange(location: (original as NSString).length, length: 0))
        let range = try beginCompletion(view)
        let originalSelection = session.selectedRange

        view.insertCompletion("printValue", forPartialWordRange: range, movement: 0, isFinal: false)
        XCTAssertEqual(session.document.text, original)
        XCTAssertEqual(session.document.revision, 1)
        XCTAssertEqual(session.selectedRange, originalSelection)
        view.insertCompletion("privateValue", forPartialWordRange: range, movement: 0, isFinal: false)
        XCTAssertEqual(session.document.text, original)
        XCTAssertEqual(session.document.revision, 1)
        XCTAssertEqual(session.selectedRange, originalSelection)
        view.insertCompletion("privateValue", forPartialWordRange: range,
                              movement: NSTextMovement.return.rawValue, isFinal: true)
        XCTAssertEqual(session.document.text, "printValue privateValue privateValue")
        XCTAssertTrue(session.undo())
        XCTAssertEqual(session.document.text, original)
        XCTAssertFalse(session.undo())
    }

    func testTentativeCompletionCancellationRestoresOriginalText() throws {
        let original = "printValue pri"
        let session = try editable(original)
        let host = NativeEditorMountView(); host.bind(session)
        defer { host.unbind(); session.dispose() }
        let view = try textView(host)
        session.configureLanguage(fileName: "Example.swift")
        try session.select(range: NSRange(location: (original as NSString).length, length: 0))
        let range = try beginCompletion(view)
        view.insertCompletion("printValue", forPartialWordRange: range, movement: 0, isFinal: false)
        XCTAssertEqual(session.document.text, original)
        view.insertCompletion("pri", forPartialWordRange: range,
            movement: NSTextMovement.cancel.rawValue, isFinal: true)
        XCTAssertEqual(session.document.text, original)
        XCTAssertFalse(session.canUndo)
        XCTAssertFalse(session.undo())
    }

    func testOtherOrLegacyIllegalFinalizationCannotAcceptHighlightedCandidate() throws {
        let original = "privateValue pri"
        let session = try editable(original)
        let host = NativeEditorMountView(); host.bind(session)
        defer { host.unbind(); session.dispose() }
        let view = try textView(host)
        try session.select(range: NSRange(location: (original as NSString).length, length: 0))
        let range = try beginCompletion(view)
        view.insertCompletion("privateValue", forPartialWordRange: range, movement: 0, isFinal: false)

        // NSText.h defines `other` as zero and documents legacy `illegal` as
        // the deprecated name for that same value.
        XCTAssertEqual(NSTextMovement.other.rawValue, 0)
        view.insertCompletion("privateValue", forPartialWordRange: range,
                              movement: NSTextMovement.other.rawValue, isFinal: true)
        XCTAssertEqual(session.document.text, original)
        XCTAssertFalse(session.canUndo)
    }

    func testUnrelatedDeleteInvalidatesPopupAndClosesItsOwnUndoGroup() throws {
        let original = "privateValue pri!"
        let session = try editable(original)
        let host = NativeEditorMountView(); host.bind(session)
        defer { host.unbind(); session.dispose() }
        let view = try textView(host)
        try session.select(range: NSRange(location: (original as NSString).length - 1, length: 0))
        let range = try beginCompletion(view)

        view.deleteForward(nil)
        XCTAssertEqual(session.document.text, "privateValue pri")
        view.insertCompletion("privateValue", forPartialWordRange: range,
                              movement: NSTextMovement.return.rawValue, isFinal: true)
        XCTAssertEqual(session.document.text, "privateValue pri")
        XCTAssertTrue(session.undo())
        XCTAssertEqual(session.document.text, original)
    }

    func testResigningFirstResponderCancelsRetainedPopupBeforeLateFinalCallback() throws {
        let original = "privateValue pri"
        let session = try editable(original)
        let host = NativeEditorMountView(); host.bind(session)
        defer { host.unbind(); session.dispose() }
        let view = try textView(host)
        try session.select(range: NSRange(location: (original as NSString).length, length: 0))
        let range = try beginCompletion(view)
        view.insertCompletion("privateValue", forPartialWordRange: range, movement: 0, isFinal: false)

        _ = view.resignFirstResponder()
        view.insertCompletion("privateValue", forPartialWordRange: range,
                              movement: NSTextMovement.return.rawValue, isFinal: true)
        XCTAssertEqual(session.document.text, original)
        XCTAssertEqual(session.selectedRange, NSRange(location: (original as NSString).length, length: 0))
        XCTAssertFalse(session.canUndo)
        XCTAssertFalse(session.undo())
    }

    func testLanguageChangeRejectsCandidateFromPriorInvocationWithSameRange() throws {
        let original = "rethrows ret"
        let session = try editable(original)
        let host = NativeEditorMountView(); host.bind(session)
        defer { host.unbind(); session.dispose() }
        let view = try textView(host)
        session.configureLanguage(fileName: "Example.swift")
        try session.select(range: NSRange(location: (original as NSString).length, length: 0))
        let range = try beginCompletion(view)
        view.insertCompletion("rethrows", forPartialWordRange: range, movement: 0, isFinal: false)
        XCTAssertEqual(session.document.text, original)
        session.configureLanguage(fileName: "example.py")
        XCTAssertEqual(session.document.text, original)
        view.insertCompletion("rethrows", forPartialWordRange: range,
                              movement: NSTextMovement.return.rawValue, isFinal: true)
        XCTAssertEqual(session.document.text, original)
        XCTAssertFalse(session.canUndo)
    }

    func testCompletionDoesNotEnterMarkedTextSelectionSuspensionReadOnlyOrClosedSessions() throws {
        let editable = try editable("print pri")
        let host = NativeEditorMountView(); host.bind(editable)
        let view = try textView(host)
        editable.configureLanguage(fileName: "a.py")
        try editable.select(range: NSRange(location: (view.string as NSString).length, length: 0))
        let originalRange = view.rangeForUserCompletion
        XCTAssertNotEqual(originalRange.location, NSNotFound)
        view.insertCompletion("print", forPartialWordRange: originalRange, movement: 0, isFinal: false)
        XCTAssertEqual(editable.document.text, "print pri")
        view.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0),
                           replacementRange: originalRange)
        let marked = view.string, revision = editable.document.revision
        XCTAssertEqual(view.rangeForUserCompletion.location, NSNotFound)
        view.complete(nil)
        XCTAssertTrue(view.hasMarkedText())
        XCTAssertEqual(view.string, marked)
        XCTAssertEqual(editable.document.revision, revision)
        view.insertCompletion("print", forPartialWordRange: originalRange,
                              movement: NSTextMovement.return.rawValue, isFinal: true)
        XCTAssertEqual(view.string, marked)
        view.unmarkText()

        try editable.select(range: NSRange(location: 0, length: 3))
        XCTAssertEqual(view.rangeForUserCompletion.location, NSNotFound)
        editable.suspendEditing(true)
        XCTAssertEqual(view.rangeForUserCompletion.location, NSNotFound)
        editable.suspendEditing(false)
        try editable.replaceText("print pri")
        try editable.select(range: NSRange(location: (view.string as NSString).length, length: 0))
        let staleAfterSuspension = view.rangeForUserCompletion
        XCTAssertNotEqual(staleAfterSuspension.location, NSNotFound)
        view.insertCompletion("print", forPartialWordRange: staleAfterSuspension, movement: 0, isFinal: false)
        XCTAssertEqual(editable.document.text, "print pri")
        editable.suspendEditing(true); editable.suspendEditing(false)
        XCTAssertEqual(editable.document.text, "print pri")
        view.insertCompletion("print", forPartialWordRange: staleAfterSuspension,
                              movement: NSTextMovement.return.rawValue, isFinal: true)
        XCTAssertEqual(editable.document.text, "print pri")
        try editable.select(range: NSRange(location: (view.string as NSString).length, length: 0))
        let staleAfterDispose = view.rangeForUserCompletion
        view.insertCompletion("print", forPartialWordRange: staleAfterDispose, movement: 0, isFinal: false)
        host.unbind(); editable.dispose()
        view.insertCompletion("print", forPartialWordRange: staleAfterDispose,
                              movement: NSTextMovement.return.rawValue, isFinal: true)
        XCTAssertEqual(view.string, "print pri")
        XCTAssertEqual(view.rangeForUserCompletion.location, NSNotFound)

        let readOnly = NativeEditorSession(document: EditorDocument(
            baseline: try EditorTextCodec.decode(Data("print pri".utf8))), mode: .readOnlySnapshot)
        let readHost = NativeEditorMountView(); readHost.bind(readOnly)
        defer { readHost.unbind(); readOnly.dispose() }
        let readView = try textView(readHost)
        readOnly.configureLanguage(fileName: "a.py")
        try readOnly.select(range: NSRange(location: (readView.string as NSString).length, length: 0))
        XCTAssertEqual(readView.rangeForUserCompletion.location, NSNotFound)
        readView.complete(nil)
        XCTAssertEqual(readOnly.document.text, "print pri")
        XCTAssertFalse(readOnly.canUndo)
    }

    func testBaselineReconciliationInvalidatesRetainedCompletionCallback() throws {
        let session = try sourced("rethrows ret")
        let host = NativeEditorMountView(); host.bind(session)
        defer { host.unbind(); session.dispose() }
        let view = try textView(host)
        session.configureLanguage(fileName: "Example.swift")
        try session.select(range: NSRange(location: (view.string as NSString).length, length: 0))
        let old = session.document
        let range = try beginCompletion(view)
        view.insertCompletion("rethrows", forPartialWordRange: range, movement: 0, isFinal: false)
        XCTAssertEqual(session.document.text, "rethrows ret")
        let submitted = try EditorTextCodec.decodeOwnedSubmittedBytes(
            EditorTextCodec.encode(old.text, format: old.baseline.format), format: old.baseline.format)
        XCTAssertTrue(session.reconcileSubmittedBaseline(documentID: old.id,
            expectedBaselineByteCount: old.baseline.bytes.count,
            expectedBaselineSHA256: SHA256.hash(data: old.baseline.bytes).map { String(format: "%02x", $0) }.joined(),
            expectedSource: try XCTUnwrap(old.source), submitted: submitted,
            committedFileIdentity: try ProjectFileIdentity(bytes: Data([3]))))
        XCTAssertEqual(session.document.text, "rethrows ret")
        view.insertCompletion("rethrows", forPartialWordRange: range,
                              movement: NSTextMovement.return.rawValue, isFinal: true)
        XCTAssertEqual(session.document.text, "rethrows ret")
        XCTAssertFalse(session.canUndo)
    }

    private func editable(_ text: String) throws -> NativeEditorSession {
        NativeEditorSession(document: EditorDocument(baseline: try EditorTextCodec.decode(Data(text.utf8))))
    }

    private func sourced(_ text: String) throws -> NativeEditorSession {
        let source = try EditorSourceBinding(profileID: LocalProfileID(), windowID: UUID(), paneID: UUID(),
            grantID: ProjectGrantID(), grantRevision: 1, authorityEpoch: UUID(),
            rootIdentity: ProjectFileIdentity(bytes: Data([1])),
            relativePath: ProjectRelativePath(components: [ProjectRawName(bytes: Data("file.swift".utf8))]),
            fileIdentity: ProjectFileIdentity(bytes: Data([2])))
        return NativeEditorSession(document: EditorDocument(source: source,
            baseline: try EditorTextCodec.decode(Data(text.utf8))))
    }

    private func beginCompletion(_ view: NativeEditorTextView) throws -> NSRange {
        let range = view.rangeForUserCompletion
        var selected = -1
        let candidates = try XCTUnwrap(view.completions(forPartialWordRange: range,
            indexOfSelectedItem: &selected))
        XCTAssertFalse(candidates.isEmpty)
        XCTAssertEqual(selected, 0)
        return range
    }

    private func textView(_ host: NativeEditorMountView) throws -> NativeEditorTextView {
        let scroll = try XCTUnwrap(host.subviews.first as? NSScrollView)
        return try XCTUnwrap(scroll.documentView as? NativeEditorTextView)
    }
}
