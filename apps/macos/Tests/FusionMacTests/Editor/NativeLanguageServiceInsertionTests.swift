import AppKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// Native application of already-validated completion presentation values. No
/// document coordinator, filesystem, helper, or provider is exercised here.
@MainActor
final class NativeLanguageServiceInsertionTests: XCTestCase {
    func testNativeInsertionReplacesEmojiAdjacentRangeInOneUndoableEdit() throws {
        let editor = try editable("😀hello!")
        let host = NativeEditorMountView()
        host.bind(editor)
        defer { host.unbind(); editor.dispose() }
        try editor.select(range: NSRange(location: 7, length: 0))
        let revision = editor.document.revision
        let generation = editor.languageServiceGeneration
        let cursor = editor.selectedRange
        let item = completion(insertText: "world", range: NSRange(location: 2, length: 5))

        XCTAssertTrue(editor.insertLanguageServiceCompletion(item, expectedRevision: revision,
                                                             expectedGeneration: generation, expectedSelection: cursor))
        XCTAssertEqual(editor.document.text, "😀world!")
        XCTAssertEqual(editor.document.revision, revision + 1)
        XCTAssertEqual(editor.selectedRange, NSRange(location: 7, length: 0))
        XCTAssertTrue(editor.undo())
        XCTAssertEqual(editor.document.text, "😀hello!")
        XCTAssertTrue(editor.redo())
        XCTAssertEqual(editor.document.text, "😀world!")
    }

    func testNativeInsertionSelectsFirstPlaceholderAcrossEmojiInsertion() throws {
        let editor = try editable("X")
        defer { editor.dispose() }
        try editor.select(range: NSRange(location: 1, length: 0))
        let revision = editor.document.revision
        let generation = editor.languageServiceGeneration
        let item = completion(insertText: "λ😀z", range: NSRange(location: 1, length: 0),
                              placeholders: [NSRange(location: 1, length: 2), NSRange(location: 3, length: 1)])

        XCTAssertTrue(editor.insertLanguageServiceCompletion(item, expectedRevision: revision,
                                                             expectedGeneration: generation, expectedSelection: editor.selectedRange))
        XCTAssertEqual(editor.document.text, "Xλ😀z")
        XCTAssertEqual(editor.selectedRange, NSRange(location: 2, length: 2))
    }

    func testInsertionRejectsEditorStateAndStaleIdentityWithoutMutation() throws {
        let readOnly = try NativeEditorSession(document: EditorDocument(baseline: try EditorTextCodec.decode(Data("x".utf8))),
                                               mode: .readOnlySnapshot)
        defer { readOnly.dispose() }
        let normal = completion(insertText: "v", range: NSRange(location: 1, length: 0))
        XCTAssertFalse(readOnly.insertLanguageServiceCompletion(normal, expectedRevision: readOnly.document.revision,
                                                                 expectedGeneration: readOnly.languageServiceGeneration,
                                                                 expectedSelection: readOnly.selectedRange))

        let editor = try editable("😀x")
        let host = NativeEditorMountView(); host.bind(editor)
        defer { host.unbind(); editor.dispose() }
        let text = try nativeText(in: host)
        try editor.select(range: NSRange(location: 3, length: 0))
        let revision = editor.document.revision
        let generation = editor.languageServiceGeneration
        let selection = editor.selectedRange
        let valid = completion(insertText: "v", range: NSRange(location: 2, length: 1))
        let original = editor.document.text
        let originalUndo = editor.logicalUndoBytes

        XCTAssertFalse(editor.insertLanguageServiceCompletion(valid, expectedRevision: revision + 1,
                                                              expectedGeneration: generation, expectedSelection: selection))
        XCTAssertFalse(editor.insertLanguageServiceCompletion(valid, expectedRevision: revision,
                                                              expectedGeneration: generation + 1, expectedSelection: selection))
        XCTAssertFalse(editor.insertLanguageServiceCompletion(valid, expectedRevision: revision,
                                                              expectedGeneration: generation, expectedSelection: NSRange(location: 0, length: 0)))
        _ = text.resignFirstResponder()
        XCTAssertFalse(editor.insertLanguageServiceCompletion(valid, expectedRevision: revision,
                                                              expectedGeneration: generation, expectedSelection: selection))
        editor.suspendEditing(true)
        XCTAssertFalse(editor.insertLanguageServiceCompletion(valid, expectedRevision: editor.document.revision,
                                                              expectedGeneration: editor.languageServiceGeneration,
                                                              expectedSelection: editor.selectedRange))
        editor.suspendEditing(false)
        text.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 3))
        XCTAssertTrue(editor.isComposing)
        XCTAssertFalse(editor.insertLanguageServiceCompletion(valid, expectedRevision: revision,
                                                              expectedGeneration: editor.languageServiceGeneration,
                                                              expectedSelection: editor.selectedRange))
        editor.dispose()
        XCTAssertFalse(editor.insertLanguageServiceCompletion(valid, expectedRevision: editor.document.revision,
                                                              expectedGeneration: editor.languageServiceGeneration,
                                                              expectedSelection: editor.selectedRange))
        XCTAssertEqual(editor.document.text, original)
        XCTAssertEqual(editor.logicalUndoBytes, originalUndo)
    }

    func testInsertionRejectsMalformedRangesPlaceholdersAndPayloadWithoutUndo() throws {
        let editor = try editable("😀x")
        defer { editor.dispose() }
        try editor.select(range: NSRange(location: 3, length: 0))
        let revision = editor.document.revision
        let generation = editor.languageServiceGeneration
        let selection = editor.selectedRange
        let original = editor.document.text
        let originalUndo = editor.logicalUndoBytes
        let malformed = [
            completion(insertText: "v", range: NSRange(location: -1, length: 0)),
            completion(insertText: "v", range: NSRange(location: 1, length: 2)),
            completion(insertText: "v", range: NSRange(location: Int.max, length: 1)),
            completion(insertText: "v", range: NSRange(location: 2, length: 1), placeholders: [NSRange(location: -1, length: 1)]),
            completion(insertText: "v", range: NSRange(location: 2, length: 1), placeholders: [NSRange(location: Int.max, length: 1)]),
            completion(insertText: "😀", range: NSRange(location: 2, length: 1), placeholders: [NSRange(location: 1, length: 1)]),
            completion(insertText: "value", range: NSRange(location: 2, length: 1),
                       placeholders: [NSRange(location: 0, length: 3), NSRange(location: 2, length: 2)]),
            completion(insertText: "<#raw#>", range: NSRange(location: 2, length: 1)),
            completion(insertText: "a\0b", range: NSRange(location: 2, length: 1)),
            completion(insertText: String(repeating: "x", count: 8 * 1024 + 1), range: NSRange(location: 2, length: 1)),
            completion(insertText: String(repeating: "x", count: 33), range: NSRange(location: 2, length: 1),
                       placeholders: (0..<33).map { NSRange(location: $0, length: 1) }),
        ]
        for item in malformed {
            XCTAssertFalse(editor.insertLanguageServiceCompletion(item, expectedRevision: revision,
                                                                  expectedGeneration: generation, expectedSelection: selection))
            XCTAssertEqual(editor.document.text, original)
            XCTAssertEqual(editor.document.revision, revision)
            XCTAssertEqual(editor.logicalUndoBytes, originalUndo)
        }
    }

    private func editable(_ text: String) throws -> NativeEditorSession {
        NativeEditorSession(document: EditorDocument(baseline: try EditorTextCodec.decode(Data(text.utf8))))
    }

    private func completion(
        insertText: String,
        range: NSRange,
        placeholders: [NSRange] = []
    ) -> NativeLanguageServicePresentation.Completion {
        .init(label: "fixture", insertText: insertText, range: range, placeholders: placeholders)
    }

    private func nativeText(in host: NativeEditorMountView) throws -> NSTextView {
        let scroll = try XCTUnwrap(host.subviews.first as? NSScrollView)
        return try XCTUnwrap(scroll.documentView as? NSTextView)
    }
}
