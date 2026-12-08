import AppKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeEditorReadOnlyTests: XCTestCase {
    func testReadOnlyModeRejectsProgrammaticNativeMarkedAndDelegateMutations() throws {
        let session = try makeSession()
        let host = NativeEditorMountView()
        host.bind(session)
        defer { host.unbind(); session.dispose() }
        let text = try nativeText(in: host)
        XCTAssertFalse(text.isEditable)
        XCTAssertFalse(text.allowsUndo)
        XCTAssertNil(session.undoManager(for: text))
        XCTAssertThrowsError(try session.replaceText("changed")) {
            XCTAssertEqual($0 as? NativeEditorError, .readOnly)
        }
        text.insertText("changed", replacementRange: NSRange(location: 0, length: 4))
        text.setMarkedText("marked", selectedRange: NSRange(location: 0, length: 0),
                           replacementRange: NSRange(location: 0, length: 4))
        XCTAssertFalse(session.textView(text, shouldChangeTextInRanges: [NSValue(range: NSRange(location: 0, length: 4))],
                                        replacementStrings: ["changed"]))
        XCTAssertEqual(text.string, "base")
        XCTAssertEqual(session.document.text, "base")
        XCTAssertEqual(session.document.revision, 1)
        XCTAssertFalse(session.document.isModified)
        XCTAssertFalse(session.isComposing)
        XCTAssertFalse(session.undo())
        XCTAssertFalse(session.redo())
        XCTAssertEqual(session.logicalUndoBytes, 0)
    }

    func testReadOnlySelectionFindConfigurationAndRemountKeepSnapshot() throws {
        let session = try makeSession()
        defer { session.dispose() }
        let first = NativeEditorMountView(), second = NativeEditorMountView()
        first.bind(session)
        let native = try nativeText(in: first)
        XCTAssertTrue(native.isSelectable)
        XCTAssertTrue(native.usesFindBar)
        try session.select(range: NSRange(location: 1, length: 2))
        second.bind(session)
        first.unbind()
        XCTAssertTrue(try nativeText(in: second) === native)
        XCTAssertEqual(session.selectedRange, NSRange(location: 1, length: 2))
        XCTAssertNotNil(session.prepareForClose())
        XCTAssertFalse(session.document.isModified)
    }

    func testUnexpectedNativeChangeNotificationCannotMutateReadOnlyDocument() throws {
        let session = try makeSession()
        let host = NativeEditorMountView()
        host.bind(session)
        defer { host.unbind(); session.dispose() }
        let text = try nativeText(in: host)
        text.string = "unexpected"
        text.didChangeText()
        XCTAssertEqual(text.string, "base")
        XCTAssertEqual(session.document.text, "base")
        XCTAssertEqual(session.document.revision, 1)
        XCTAssertFalse(session.document.isModified)
    }

    private func makeSession() throws -> NativeEditorSession {
        NativeEditorSession(document: EditorDocument(baseline: try EditorTextCodec.decode(Data("base".utf8))),
                            mode: .readOnlySnapshot)
    }

    private func nativeText(in host: NativeEditorMountView) throws -> NSTextView {
        let scroll = try XCTUnwrap(host.subviews.first as? NSScrollView)
        return try XCTUnwrap(scroll.documentView as? NSTextView)
    }
}
