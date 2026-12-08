import Foundation
import XCTest
@testable import FusionCore

final class EditorDocumentTests: XCTestCase {
    func testSuppliedBaselineStartsUnmodifiedWithoutSavePrecondition() throws {
        let baseline = try EditorTextCodec.decode(Data("initial\r\n".utf8))
        let document = EditorDocument(baseline: baseline)
        XCTAssertEqual(document.revision, 1); XCTAssertNil(document.source)
        XCTAssertEqual(document.baseline, baseline); XCTAssertEqual(document.text, baseline.text)
        XCTAssertFalse(document.isModified); XCTAssertNil(document.makeSavePrecondition())
    }

    func testOnlyChangedBytesAdvanceRevisionAndRevertReturnsToUnmodified() throws {
        var document = EditorDocument(baseline: try EditorTextCodec.decode(Data("original".utf8)))
        XCTAssertFalse(try document.replaceText("original")); XCTAssertEqual(document.revision, 1)
        XCTAssertTrue(try document.replaceText("changed")); XCTAssertEqual(document.revision, 2)
        XCTAssertTrue(document.isModified)
        XCTAssertFalse(try document.replaceText("changed")); XCTAssertEqual(document.revision, 2)
        XCTAssertTrue(try document.replaceText("original")); XCTAssertEqual(document.revision, 3)
        XCTAssertFalse(document.isModified); XCTAssertNil(document.makeSavePrecondition())
        XCTAssertEqual(document.baseline.bytes, Data("original".utf8))
    }

    func testCanonicallyEquivalentEditIsARealByteChange() throws {
        let composed = "é", decomposed = "e\u{301}"
        XCTAssertEqual(composed, decomposed, "Demonstrate why String equality is not the editor guard")
        var document = EditorDocument(baseline: try EditorTextCodec.decode(Data(composed.utf8)))
        XCTAssertTrue(try document.replaceText(decomposed)); XCTAssertTrue(document.isModified)
        XCTAssertEqual(document.revision, 2)
        XCTAssertEqual(document.makeSavePrecondition()?.proposedBytes, Data(decomposed.utf8))
        XCTAssertEqual(Array(document.text.utf8), Array(decomposed.utf8))
        XCTAssertTrue(try document.replaceText(composed)); XCTAssertFalse(document.isModified)
    }

    func testEditingPreservesOriginalBOMFormatAndUnchangedLineEndings() throws {
        let original = Data([0xEF, 0xBB, 0xBF]) + Data("a\r\nb\nc\rd".utf8)
        var document = EditorDocument(baseline: try EditorTextCodec.decode(original))
        XCTAssertFalse(try document.replaceText(document.text))
        try document.replaceText("A\r\nb\nc\rd")
        let precondition = try XCTUnwrap(document.makeSavePrecondition())
        XCTAssertEqual(precondition.baselineBytes, original)
        XCTAssertEqual(precondition.proposedBytes, Data([0xEF, 0xBB, 0xBF]) + Data("A\r\nb\nc\rd".utf8))
        XCTAssertEqual(document.baseline.format, .utf8WithBOM)
    }

    func testInvalidOrOversizedReplacementLeavesEveryDocumentValueUntouched() throws {
        var document = EditorDocument(baseline: try EditorTextCodec.decode(Data("baseline".utf8)))
        try document.replaceText("current")
        let id = document.id, revision = document.revision, intent = document.makeCloseIntent()
        let proposal = try XCTUnwrap(document.makeSavePrecondition())
        for candidate in ["bad\0text", String(repeating: "a", count: EditorTextLimits.maximumFileBytes + 1)] {
            XCTAssertThrowsError(try document.replaceText(candidate))
            XCTAssertEqual(document.id, id); XCTAssertEqual(document.revision, revision)
            XCTAssertEqual(document.text, "current"); XCTAssertTrue(document.isModified)
            XCTAssertTrue(document.matches(intent)); XCTAssertTrue(document.matches(proposal))
            XCTAssertEqual(document.baseline.bytes, Data("baseline".utf8))
        }
    }

    func testRevisionExhaustionFailsClosedButExactNoOpIsAllowed() throws {
        let baseline = try EditorTextCodec.decode(Data("baseline".utf8))
        var document = try EditorDocument(baseline: baseline, revision: UInt64.max - 1)
        try document.replaceText("last")
        XCTAssertEqual(document.revision, UInt64.max)
        let intent = document.makeCloseIntent(), proposal = try XCTUnwrap(document.makeSavePrecondition())
        XCTAssertFalse(try document.replaceText("last"))
        XCTAssertThrowsError(try document.replaceText("too late")) { XCTAssertEqual($0 as? EditorTextError, .revisionExhausted) }
        XCTAssertEqual(document.text, "last"); XCTAssertEqual(document.revision, UInt64.max)
        XCTAssertTrue(document.matches(intent)); XCTAssertTrue(document.matches(proposal))
        XCTAssertEqual(document.baseline, baseline)
        XCTAssertThrowsError(try EditorDocument(baseline: baseline, revision: 0)) {
            XCTAssertEqual($0 as? ProjectError, .invalidRevision)
        }
    }

    func testIndependentDocumentCopiesDoNotShareEdits() throws {
        let baseline = try EditorTextCodec.decode(Data("start".utf8))
        var first = EditorDocument(baseline: baseline)
        let second = EditorDocument(baseline: baseline), copied = first
        XCTAssertNotEqual(first.id, second.id)
        try first.replaceText("first edit")
        XCTAssertEqual(second.text, "start"); XCTAssertFalse(second.isModified)
        XCTAssertEqual(copied.text, "start"); XCTAssertFalse(copied.isModified)
        XCTAssertTrue(first.isModified)
    }

    func testDescriptionsDoNotExposeBaselineOrEditedText() throws {
        var document = EditorDocument(baseline: try EditorTextCodec.decode(Data("secret-original".utf8)))
        try document.replaceText("secret-edited")
        XCTAssertEqual(String(describing: document), "EditorDocument([redacted])")
        XCTAssertEqual(String(reflecting: document), "EditorDocument([redacted])")
    }
}
