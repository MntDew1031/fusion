import XCTest
@testable import FusionMac

final class NativeGitConflictDocumentTests: XCTestCase {
    func testAcceptChoicesReplaceOnlySelectedRegionAndKeepLineEndings() throws {
        let source = "head\r\n<<<<<<< ours\r\nA\r\n=======\r\nB\r\n>>>>>>> theirs\r\nmid\r\n<<<<<<< ours\r\nC\r\n=======\r\nD\r\n>>>>>>> theirs\r\ntail\r\n"
        let document = try XCTUnwrap(NativeGitConflictDocument(source))
        XCTAssertEqual(document.regions.count, 2)
        XCTAssertEqual(document.accept(.ours, region: 0), "head\r\nA\r\nmid\r\n<<<<<<< ours\r\nC\r\n=======\r\nD\r\n>>>>>>> theirs\r\ntail\r\n")
        XCTAssertEqual(document.accept(.theirs, region: 1), "head\r\n<<<<<<< ours\r\nA\r\n=======\r\nB\r\n>>>>>>> theirs\r\nmid\r\nD\r\ntail\r\n")
        XCTAssertEqual(document.accept(.both, region: 0), "head\r\nA\r\nB\r\nmid\r\n<<<<<<< ours\r\nC\r\n=======\r\nD\r\n>>>>>>> theirs\r\ntail\r\n")
    }

    func testMarkerGateRejectsMalformedAndRemainingLineStartMarkers() {
        XCTAssertTrue(NativeGitConflictDocument.hasMarkers("<<<<<<< orphan\ntext\n"))
        XCTAssertTrue(NativeGitConflictDocument.hasMarkers("text\n=======\n"))
        XCTAssertTrue(NativeGitConflictDocument.hasMarkers("text\n>>>>>>> orphan\n"))
        XCTAssertFalse(NativeGitConflictDocument.hasMarkers("prefix <<<<<<< inline\n"))
        XCTAssertNil(NativeGitConflictDocument("<<<<<<< ours\n=======\n<<<<<<< nested\n>>>>>>> theirs\n"))
        let diff3 = NativeGitConflictDocument("<<<<<<< ours\nA\n||||||| base\nbase\n=======\nB\n>>>>>>> theirs\n")
        XCTAssertEqual(diff3?.accept(.ours, region: 0), "A\n")
    }
}
