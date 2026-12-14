import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor final class Native74LDocumentFormatTests: XCTestCase {
    func testJSONFormattingUsesNativeUndoAndLeavesSaveDirty() throws {
        let document = EditorDocument(baseline: try EditorTextCodec.decode(Data(#"{"answer":42}"#.utf8)))
        let session = NativeEditorSession(document: document)
        defer { session.dispose() }
        let before = session.document.text
        let formatted = try NativeDocumentFormatter.format(before, fileName: "answer.json")
        XCTAssertTrue(formatted.contains("\n  \"answer\" : 42"))
        try session.replaceText(formatted)
        XCTAssertTrue(session.document.isModified)
        XCTAssertTrue(session.canUndo)
        session.undo()
        XCTAssertEqual(session.document.text, before)
        XCTAssertFalse(session.document.isModified)
    }

    func testUnsupportedAndEmptyDocumentsExplainWhyFormattingIsUnavailable() {
        XCTAssertEqual(NativeDocumentFormatter.unavailableReason(fileName: "notes.txt", text: "hello"),
                       "No formatter is available for .txt files.")
        XCTAssertEqual(NativeDocumentFormatter.unavailableReason(fileName: "answer.json", text: ""),
                       "The document is empty.")
    }

    func testMalformedJSONDoesNotMutateTheOriginalDocument() throws {
        let document = EditorDocument(baseline: try EditorTextCodec.decode(Data("{broken".utf8)))
        let session = NativeEditorSession(document: document)
        defer { session.dispose() }
        XCTAssertThrowsError(try NativeDocumentFormatter.format(session.document.text, fileName: "broken.json"))
        XCTAssertEqual(session.document.text, "{broken")
        XCTAssertFalse(session.document.isModified)
    }

    func testSwiftFormatterUsesInstalledToolchainWhenAvailable() async throws {
        let source = "func answer(){print(42)}"
        let availability = NativeSwiftFormatAvailability.shared
        availability.startIfNeeded()
        for _ in 0..<100 where availability.status == .checking {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard availability.status == .available else {
            throw XCTSkip("Swift toolchain formatter is unavailable on this host")
        }
        let formatted = try await Task.detached {
            try NativeDocumentFormatter.format(source, fileName: "answer.swift")
        }.value
        XCTAssertTrue(formatted.contains("func answer()"))
        XCTAssertTrue(formatted.contains("print(42)"))
        XCTAssertNotEqual(formatted, source)
    }

    func testLargeJSONNumberIsRefusedWithoutChangingEditor() throws {
        let source = #"{"precise":123456789012345678901234567890}"#
        let document = EditorDocument(baseline: try EditorTextCodec.decode(Data(source.utf8)))
        let session = NativeEditorSession(document: document)
        defer { session.dispose() }
        XCTAssertThrowsError(try NativeDocumentFormatter.format(source, fileName: "precise.json"))
        XCTAssertEqual(session.document.text, source)
        XCTAssertFalse(session.document.isModified)
    }

    func testDuplicateJSONKeysAreRefused() {
        XCTAssertThrowsError(try NativeDocumentFormatter.format(#"{"x":1,"x":2}"#, fileName: "duplicate.json"))
    }
}
