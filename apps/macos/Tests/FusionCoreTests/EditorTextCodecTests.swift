import Foundation
import XCTest
@testable import FusionCore

final class EditorTextCodecTests: XCTestCase {
    func testEmptyAndBOMOnlyInputsAreValidWithoutInventedText() throws {
        let empty = try EditorTextCodec.decode(Data())
        XCTAssertEqual(empty.format, .utf8); XCTAssertTrue(empty.text.isEmpty)
        XCTAssertEqual(try EditorTextCodec.encode(empty.text, format: empty.format), Data())
        let bom = Data([0xEF, 0xBB, 0xBF]), snapshot = try EditorTextCodec.decode(bom)
        XCTAssertEqual(snapshot.format, .utf8WithBOM); XCTAssertTrue(snapshot.text.isEmpty)
        XCTAssertEqual(try EditorTextCodec.encode(snapshot.text, format: snapshot.format), bom)
    }

    func testOnlyOneLeadingBOMIsFormatAndFurtherBOMScalarsRemainText() throws {
        for count in 1...4 {
            let bytes = Data(Array(repeating: [UInt8(0xEF), 0xBB, 0xBF], count: count).flatMap { $0 } + [0x61])
            let snapshot = try EditorTextCodec.decode(bytes)
            XCTAssertEqual(Array(snapshot.text.unicodeScalars.map(\.value)), Array(repeating: UInt32(0xFEFF), count: count - 1) + [0x61])
            XCTAssertEqual(try EditorTextCodec.encode(snapshot.text, format: snapshot.format), bytes)
        }
        let interior = Data("a\u{FEFF}b".utf8)
        let plain = try EditorTextCodec.decode(interior)
        XCTAssertEqual(plain.format, .utf8)
        XCTAssertEqual(try EditorTextCodec.encode(plain.text, format: plain.format), interior)
    }

    func testLineEndingsAndFinalNewlineArePreservedByteForByte() throws {
        for text in ["a\nb\n", "a\rb\r", "a\r\nb\r\n", "a\r\nb\nc\rd", "a", "\r\n", "\n\n"] {
            for format in [EditorTextFormat.utf8, .utf8WithBOM] {
                let bytes = try EditorTextCodec.encode(text, format: format)
                let snapshot = try EditorTextCodec.decode(bytes)
                XCTAssertEqual(Array(snapshot.text.utf8), Array(text.utf8))
                XCTAssertEqual(snapshot.format, format)
                XCTAssertEqual(try EditorTextCodec.encode(snapshot.text, format: snapshot.format), bytes)
            }
        }
    }

    func testUnicodeScalarsAndLegitimateReplacementCharacterAreNotNormalized() throws {
        for text in ["ASCII", "café", "cafe\u{301}", "🧑🏽‍💻", "\u{FFFD}", "\t\u{1B}\u{202E}literal"] {
            let bytes = Data(text.utf8), snapshot = try EditorTextCodec.decode(bytes)
            XCTAssertEqual(Array(snapshot.text.unicodeScalars), Array(text.unicodeScalars))
            XCTAssertEqual(try EditorTextCodec.encode(snapshot.text, format: snapshot.format), bytes)
        }
        XCTAssertNotEqual(try EditorTextCodec.decode(Data("é".utf8)),
                          try EditorTextCodec.decode(Data("e\u{301}".utf8)))
    }

    func testMalformedUTF8IsRejectedRatherThanReplacementDecoded() {
        let malformed: [[UInt8]] = [
            [0x80], [0xC0, 0xAF], [0xC1, 0xBF], [0xC2], [0xE2, 0x82],
            [0xE0, 0x80, 0xAF], [0xED, 0xA0, 0x80], [0xF4, 0x90, 0x80, 0x80],
            [0xF5, 0x80, 0x80, 0x80], [0xFF], [0xEF, 0xBB], [0xE9]
        ]
        for bytes in malformed {
            XCTAssertThrowsError(try EditorTextCodec.decode(Data(bytes))) {
                XCTAssertEqual($0 as? EditorTextError, .invalidUTF8)
            }
            XCTAssertThrowsError(try EditorTextCodec.decode(Data([0xEF, 0xBB, 0xBF]) + Data(bytes))) {
                XCTAssertEqual($0 as? EditorTextError, .invalidUTF8)
            }
        }
    }

    func testUTF16AndUTF32BOMsAreExplicitlyUnsupported() {
        for bytes: [UInt8] in [[0xFF, 0xFE], [0xFE, 0xFF], [0xFF, 0xFE, 0, 0], [0, 0, 0xFE, 0xFF]] {
            XCTAssertThrowsError(try EditorTextCodec.decode(Data(bytes))) {
                XCTAssertEqual($0 as? EditorTextError, .unsupportedEncoding)
            }
        }
    }

    func testNULIsRejectedOnBothDecodeAndEncode() {
        for bytes in [Data([0]), Data([0x61, 0, 0x62]), Data([0xEF, 0xBB, 0xBF, 0])] {
            XCTAssertThrowsError(try EditorTextCodec.decode(bytes)) { XCTAssertEqual($0 as? EditorTextError, .binaryContent) }
        }
        for format in [EditorTextFormat.utf8, .utf8WithBOM] {
            XCTAssertThrowsError(try EditorTextCodec.encode("a\0b", format: format)) {
                XCTAssertEqual($0 as? EditorTextError, .binaryContent)
            }
        }
    }

    func testInputByteLimitAcceptsExactBoundaryAndRejectsOneMore() throws {
        XCTAssertEqual(EditorTextLimits.maximumFileBytes, 1_048_576)
        let limit = EditorTextLimits.maximumFileBytes
        for count in [limit - 1, limit] {
            XCTAssertEqual(try EditorTextCodec.decode(Data(repeating: 0x61, count: count)).bytes.count, count)
        }
        XCTAssertThrowsError(try EditorTextCodec.decode(Data(repeating: 0x61, count: limit + 1))) {
            XCTAssertEqual($0 as? EditorTextError, .byteLimit)
        }
    }

    func testOutputByteLimitIncludesBOMAndCountsUTF8BytesNotCharacters() throws {
        let limit = EditorTextLimits.maximumFileBytes
        for format in [EditorTextFormat.utf8, .utf8WithBOM] {
            let prefix = format == .utf8WithBOM ? 3 : 0
            let text = String(repeating: "a", count: limit - prefix)
            let bytes = try EditorTextCodec.encode(text, format: format)
            XCTAssertEqual(bytes.count, limit)
            XCTAssertEqual(try EditorTextCodec.decode(bytes).format, format)
            XCTAssertThrowsError(try EditorTextCodec.encode(text + "a", format: format)) {
                XCTAssertEqual($0 as? EditorTextError, .byteLimit)
            }
        }
        XCTAssertEqual(try EditorTextCodec.encode(String(repeating: "😀", count: limit / 4), format: .utf8).count, limit)
        XCTAssertThrowsError(try EditorTextCodec.encode(String(repeating: "😀", count: limit / 4 + 1), format: .utf8)) {
            XCTAssertEqual($0 as? EditorTextError, .byteLimit)
        }
    }

    func testSnapshotOwnsBytesEvenWhenInputAliasesMutableFoundationData() throws {
        let mutable = NSMutableData(data: Data("original".utf8))
        let snapshot = try EditorTextCodec.decode(Data(referencing: mutable))
        mutable.mutableBytes.assumingMemoryBound(to: UInt8.self)[0] = 0x58
        XCTAssertEqual(snapshot.bytes, Data("original".utf8)); XCTAssertEqual(snapshot.text, "original")
        var exposed = snapshot.bytes
        exposed[0] = 0x59
        XCTAssertEqual(snapshot.bytes, Data("original".utf8))
    }

    func testSnapshotDescriptionsDoNotExposeSuppliedText() throws {
        let snapshot = try EditorTextCodec.decode(Data("private-source-canary".utf8))
        XCTAssertEqual(String(describing: snapshot), "EditorTextSnapshot([redacted])")
        XCTAssertEqual(String(reflecting: snapshot), "EditorTextSnapshot([redacted])")
    }
}
