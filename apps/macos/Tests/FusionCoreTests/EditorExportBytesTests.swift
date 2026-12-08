import Foundation
import XCTest
@testable import FusionCore

final class EditorExportBytesTests: XCTestCase {
    func testExportBytesPreserveCurrentUTF8BOMAndMixedLineEndings() throws {
        let baseline = try EditorTextCodec.decode(Data([0xEF, 0xBB, 0xBF]) + Data("one\r\ntwo\rthree\n".utf8))
        var document = EditorDocument(baseline: baseline)
        try document.replaceText("updated\r\ntwo\rthree\n")

        XCTAssertEqual(document.bytesForExportedCopy(),
                       Data([0xEF, 0xBB, 0xBF]) + Data("updated\r\ntwo\rthree\n".utf8))
    }

    func testExportBytesAreAnOwnedCopy() throws {
        let baseline = try EditorTextCodec.decode(Data("before".utf8))
        var document = EditorDocument(baseline: baseline)
        try document.replaceText("after")

        var exported = document.bytesForExportedCopy()
        exported[0] = Character("x").asciiValue!

        XCTAssertEqual(document.bytesForExportedCopy(), Data("after".utf8))
    }
}
