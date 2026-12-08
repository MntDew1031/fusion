import Foundation
import XCTest
@testable import FusionMac

final class NativeSourceTextCoordinatesTests: XCTestCase {
    func testSourceKitEmojiFixtureUsesUTF8ThirteenAndUTF16Eleven() throws {
        let source = "\"Hello 👋\".\n"
        let coordinates = try XCTUnwrap(NativeSourceTextCoordinates(source))

        XCTAssertEqual(coordinates.text, source)
        XCTAssertEqual(coordinates.utf8Count, 14)
        XCTAssertEqual(coordinates.utf16Count, 12)
        XCTAssertEqual(coordinates.utf8Offset(forUTF16Offset: 11), 13)
        XCTAssertEqual(coordinates.utf16Offset(forUTF8Offset: 13), 11)
    }

    func testASCIIBMPCombiningZWJAndCRLFPreserveScalarBoundaries() throws {
        let ascii = try XCTUnwrap(NativeSourceTextCoordinates("abc"))
        XCTAssertEqual(ascii.utf8Count, 3)
        XCTAssertEqual(ascii.utf16Count, 3)
        XCTAssertEqual(ascii.utf8Offset(forUTF16Offset: 2), 2)

        let bmp = try XCTUnwrap(NativeSourceTextCoordinates("Aλ中"))
        XCTAssertEqual(bmp.utf8Offset(forUTF16Offset: 1), 1)
        XCTAssertEqual(bmp.utf8Offset(forUTF16Offset: 2), 3)
        XCTAssertEqual(bmp.utf16Offset(forUTF8Offset: 6), 3)

        let combining = try XCTUnwrap(NativeSourceTextCoordinates("e\u{301}"))
        XCTAssertEqual(combining.utf8Offset(forUTF16Offset: 1), 1)
        XCTAssertEqual(combining.utf16Offset(forUTF8Offset: 1), 1)
        XCTAssertEqual(combining.utf8Offset(forUTF16Offset: 2), 3)

        let zwj = try XCTUnwrap(NativeSourceTextCoordinates("👩‍💻"))
        XCTAssertEqual(zwj.utf8Offset(forUTF16Offset: 2), 4)
        XCTAssertEqual(zwj.utf8Offset(forUTF16Offset: 3), 7)
        XCTAssertEqual(zwj.utf16Offset(forUTF8Offset: 7), 3)

        let crlf = try XCTUnwrap(NativeSourceTextCoordinates("a\r\nb"))
        XCTAssertEqual(crlf.utf8Count, 4)
        XCTAssertEqual(crlf.utf16Count, 4)
        XCTAssertEqual(crlf.utf8Offset(forUTF16Offset: 2), 2)
        XCTAssertEqual(crlf.utf16Offset(forUTF8Offset: 3), 3)
    }

    func testEveryScalarBoundaryRoundTripsWithoutChangingSource() throws {
        let source = "A😀e\u{301}👩‍💻\r\nZ"
        let coordinates = try XCTUnwrap(NativeSourceTextCoordinates(source))
        let expected = scalarBoundaryPairs(for: source)

        for (utf16Offset, utf8Offset) in expected {
            XCTAssertEqual(coordinates.utf8Offset(forUTF16Offset: utf16Offset), utf8Offset)
            XCTAssertEqual(coordinates.utf16Offset(forUTF8Offset: utf8Offset), utf16Offset)
        }
        let validUTF16Offsets = Set(expected.map { $0.0 })
        let validUTF8Offsets = Set(expected.map { $0.1 })
        for offset in 0...coordinates.utf16Count where !validUTF16Offsets.contains(offset) {
            XCTAssertNil(coordinates.utf8Offset(forUTF16Offset: offset))
        }
        for offset in 0...coordinates.utf8Count where !validUTF8Offsets.contains(offset) {
            XCTAssertNil(coordinates.utf16Offset(forUTF8Offset: offset))
        }
        XCTAssertEqual(coordinates.text, source)
        XCTAssertEqual(Array(coordinates.text.utf8), Array(source.utf8))
    }

    func testRejectsInvalidOffsetsSequenceInteriorsAndRanges() throws {
        let coordinates = try XCTUnwrap(NativeSourceTextCoordinates("😀"))

        for offset in [-1, NSNotFound, 3] {
            XCTAssertNil(coordinates.utf8Offset(forUTF16Offset: offset))
            XCTAssertNil(coordinates.utf16Offset(forUTF8Offset: offset))
        }
        XCTAssertNil(coordinates.utf8Offset(forUTF16Offset: 1))
        XCTAssertNil(coordinates.utf8Offset(forUTF16Offset: 3))
        XCTAssertNil(coordinates.utf16Offset(forUTF8Offset: 1))
        XCTAssertNil(coordinates.utf16Offset(forUTF8Offset: 2))
        XCTAssertNil(coordinates.utf16Offset(forUTF8Offset: 3))
        XCTAssertNil(coordinates.utf16Offset(forUTF8Offset: 5))
        XCTAssertNil(coordinates.utf16Range(forUTF8Offset: 1, length: 0))
        XCTAssertNil(coordinates.utf16Range(forUTF8Offset: 0, length: 1))
        XCTAssertEqual(coordinates.utf16Range(forUTF8Offset: 0, length: 4), NSRange(location: 0, length: 2))
        XCTAssertNil(coordinates.utf16Range(forUTF8Offset: 4, length: 1))
        XCTAssertNil(coordinates.utf16Range(forUTF8Offset: 0, length: -1))
        XCTAssertNil(coordinates.utf16Range(forUTF8Offset: NSNotFound, length: 0))
        XCTAssertNil(coordinates.utf16Range(forUTF8Offset: 0, length: NSNotFound))
        XCTAssertNil(coordinates.utf16Range(forUTF8Offset: 4, length: Int.max - 1))
    }

    func testAllowsEmptyEOFRangeAndEnforcesMaximumUTF8Size() throws {
        let empty = try XCTUnwrap(NativeSourceTextCoordinates(""))
        XCTAssertEqual(empty.utf8Count, 0)
        XCTAssertEqual(empty.utf16Count, 0)
        XCTAssertEqual(empty.utf8Offset(forUTF16Offset: 0), 0)
        XCTAssertEqual(empty.utf16Offset(forUTF8Offset: 0), 0)
        XCTAssertEqual(empty.utf16Range(forUTF8Offset: 0, length: 0), NSRange(location: 0, length: 0))
        XCTAssertNil(empty.utf8Offset(forUTF16Offset: 1))
        XCTAssertNil(empty.utf16Offset(forUTF8Offset: 1))
        XCTAssertNil(empty.utf16Range(forUTF8Offset: 0, length: 1))

        let coordinates = try XCTUnwrap(NativeSourceTextCoordinates("😀"))
        XCTAssertEqual(
            coordinates.utf16Range(forUTF8Offset: coordinates.utf8Count, length: 0),
            NSRange(location: coordinates.utf16Count, length: 0)
        )

        let maximum = String(
            repeating: "😀",
            count: NativeSourceTextCoordinates.maximumUTF8Bytes / "😀".utf8.count
        )
        XCTAssertEqual(maximum.utf8.count, NativeSourceTextCoordinates.maximumUTF8Bytes)
        XCTAssertNotNil(NativeSourceTextCoordinates(maximum))
        XCTAssertNil(NativeSourceTextCoordinates(maximum + "a"))
    }

    private func scalarBoundaryPairs(for source: String) -> [(Int, Int)] {
        var prefix = ""
        var result = [(0, 0)]
        for scalar in source.unicodeScalars {
            prefix.append(contentsOf: String(scalar))
            result.append((prefix.utf16.count, prefix.utf8.count))
        }
        return result
    }
}
