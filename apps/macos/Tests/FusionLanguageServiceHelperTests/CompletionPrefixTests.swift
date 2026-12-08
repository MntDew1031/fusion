import XCTest
@testable import FusionLanguageServiceHelper

final class CompletionPrefixTests: XCTestCase {
    func testPrefixUsesOriginalUTF8Coordinates() {
        let source = "let emoji = \"👋\"; let value = fusionGre\n"
        let bytes = Array(source.utf8)
        let caret = bytes.count - 1
        XCTAssertEqual(SourceKitSession.completionPrefixStart(offset: caret, bytes: bytes), caret - 9)
    }

    func testIdentifierAtEndAndMemberPrefix() {
        for (source, start) in [("fusionGre", 0), ("value.up", 6), ("_name123", 0), ("let x = A", 8)] {
            XCTAssertEqual(SourceKitSession.completionPrefixStart(offset: source.utf8.count, bytes: Array(source.utf8)), start, source)
        }
    }

    func testRejectsMidwordAndAdjacentExtendedIdentifiers() {
        for (source, caret) in [("fusionGreSuffix", 9), ("fusionGreé", 9), ("éfusionGre", 11),
                                ("`fusionGre`", 10), ("`fusionGre", 10), ("$fusionGre", 10), ("123name", 7)] {
            XCTAssertNil(SourceKitSession.completionPrefixStart(offset: caret, bytes: Array(source.utf8)), source)
        }
    }

    func testRejectsEmptyWhitespaceAndInvalidOffsets() {
        for (source, caret) in [("", 0), ("name ", 5), ("value.", 6), ("name", -1), ("name", 5), ("👋", 2)] {
            XCTAssertNil(SourceKitSession.completionPrefixStart(offset: caret, bytes: Array(source.utf8)), source)
        }
    }

    func testBoundedScanDoesNotAcceptTruncatedIdentifier() {
        let maximum = Array(String(repeating: "a", count: 128).utf8)
        XCTAssertEqual(SourceKitSession.completionPrefixStart(offset: maximum.count, bytes: maximum), 0)
        let overlong = maximum + [97]
        XCTAssertNil(SourceKitSession.completionPrefixStart(offset: overlong.count, bytes: overlong))
        let prefixed = [UInt8(32)] + maximum
        XCTAssertEqual(SourceKitSession.completionPrefixStart(offset: prefixed.count, bytes: prefixed), 1)
    }

    func testFallbackCannotEraseBeforePrefixOrAcceptUnrelatedCandidates() {
        let prefix = Array("fusionGre".utf8)[...]
        XCTAssertTrue(SourceKitSession.admitsPrefixCompletion(insertion: "fusionGreet(name: value)", erase: 0, prefix: prefix))
        for erase in [-1, 1, 9] {
            XCTAssertFalse(SourceKitSession.admitsPrefixCompletion(insertion: "fusionGreet(name: value)", erase: erase, prefix: prefix))
        }
        for insertion in ["FusionGreet()", "otherName()", "fusion", ""] {
            XCTAssertFalse(SourceKitSession.admitsPrefixCompletion(insertion: insertion, erase: 0, prefix: prefix))
        }
        XCTAssertFalse(SourceKitSession.admitsPrefixCompletion(insertion: "anything", erase: 0, prefix: []))
    }
}
