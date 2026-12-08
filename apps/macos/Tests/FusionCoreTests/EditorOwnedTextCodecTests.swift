import Foundation
import XCTest
@testable import FusionCore

final class EditorOwnedTextCodecTests: XCTestCase {
    private let bom = Data([0xEF, 0xBB, 0xBF])

    func testExplicitUTF8PreservesEveryLeadingFEFFAsText() throws {
        for count in 0...4 {
            let text = String(repeating: "\u{FEFF}", count: count) + "literal"
            let bytes = Data(text.utf8)
            let snapshot = try EditorTextCodec.decodeOwnedSubmittedBytes(bytes, format: .utf8)
            XCTAssertEqual(snapshot.format, .utf8)
            XCTAssertEqual(Array(snapshot.text.utf8), Array(text.utf8))
            XCTAssertEqual(try EditorTextCodec.encode(snapshot.text, format: snapshot.format), bytes)
        }
    }

    func testExplicitBOMFormatRemovesExactlyOneRequiredPrefix() throws {
        for count in 0...4 {
            let text = String(repeating: "\u{FEFF}", count: count) + "literal"
            let bytes = bom + Data(text.utf8)
            let snapshot = try EditorTextCodec.decodeOwnedSubmittedBytes(bytes, format: .utf8WithBOM)
            XCTAssertEqual(snapshot.format, .utf8WithBOM)
            XCTAssertEqual(Array(snapshot.text.unicodeScalars), Array(text.unicodeScalars))
            XCTAssertEqual(try EditorTextCodec.encode(snapshot.text, format: snapshot.format), bytes)
        }
        for bytes in [Data(), Data("missing prefix".utf8), Data([0xEF, 0xBB])] {
            XCTAssertThrowsError(try EditorTextCodec.decodeOwnedSubmittedBytes(bytes, format: .utf8WithBOM)) {
                XCTAssertEqual($0 as? EditorTextError, .unsupportedEncoding)
            }
        }
    }

    func testEmptyAndBOMOnlySubmissionsRespectExplicitFormat() throws {
        let empty = try EditorTextCodec.decodeOwnedSubmittedBytes(Data(), format: .utf8)
        XCTAssertEqual(empty.text, "")
        XCTAssertEqual(empty.bytes, Data())
        let literal = try EditorTextCodec.decodeOwnedSubmittedBytes(bom, format: .utf8)
        XCTAssertEqual(literal.text.unicodeScalars.map(\.value), [0xFEFF])
        let prefixedEmpty = try EditorTextCodec.decodeOwnedSubmittedBytes(bom, format: .utf8WithBOM)
        XCTAssertEqual(prefixedEmpty.text, "")
        XCTAssertEqual(prefixedEmpty.bytes, bom)
    }

    func testMalformedUTF8AndNULRemainRejectedWithoutRepair() {
        for format in [EditorTextFormat.utf8, .utf8WithBOM] {
            let prefix = format == .utf8WithBOM ? bom : Data()
            for malformed: [UInt8] in [[0x80], [0xC0, 0xAF], [0xC2], [0xE2, 0x82],
                                      [0xED, 0xA0, 0x80], [0xF4, 0x90, 0x80, 0x80], [0xEF, 0xBB]] {
                XCTAssertThrowsError(try EditorTextCodec.decodeOwnedSubmittedBytes(prefix + Data(malformed), format: format)) {
                    XCTAssertEqual($0 as? EditorTextError, .invalidUTF8)
                }
            }
            for body in [Data([0]), Data([0x61, 0, 0x62]), bom + Data([0])] {
                XCTAssertThrowsError(try EditorTextCodec.decodeOwnedSubmittedBytes(prefix + body, format: format)) {
                    XCTAssertEqual($0 as? EditorTextError, .binaryContent)
                }
            }
        }
    }

    func testUnsupportedEncodingPrefixesAreRejectedForEitherRequestedFormat() {
        for format in [EditorTextFormat.utf8, .utf8WithBOM] {
            for bytes: [UInt8] in [[0xFF, 0xFE], [0xFE, 0xFF], [0xFF, 0xFE, 0, 0], [0, 0, 0xFE, 0xFF]] {
                XCTAssertThrowsError(try EditorTextCodec.decodeOwnedSubmittedBytes(Data(bytes), format: format)) {
                    XCTAssertEqual($0 as? EditorTextError, .unsupportedEncoding)
                }
            }
        }
    }

    func testMixedLineEndingsAndCanonicalEquivalentSpellingsRoundTripExactly() throws {
        for text in ["a\r\nb\nc\rd", "e\u{301}\r\né\n", "\u{FEFF}é\r\ne\u{301}\r", "🧑🏽‍💻\n", "\u{FFFD}"] {
            for format in [EditorTextFormat.utf8, .utf8WithBOM] {
                let bytes = try EditorTextCodec.encode(text, format: format)
                let snapshot = try EditorTextCodec.decodeOwnedSubmittedBytes(bytes, format: format)
                XCTAssertEqual(Array(snapshot.text.utf8), Array(text.utf8))
                XCTAssertEqual(snapshot.bytes, bytes)
                XCTAssertEqual(try EditorTextCodec.encode(snapshot.text, format: snapshot.format), bytes)
            }
        }
    }

    func testFullByteLimitIncludesFormatPrefix() throws {
        let limit = EditorTextLimits.maximumFileBytes
        XCTAssertEqual(limit, 1_048_576)
        for format in [EditorTextFormat.utf8, .utf8WithBOM] {
            let prefix = format == .utf8WithBOM ? bom : Data()
            let exact = prefix + Data(repeating: 0x61, count: limit - prefix.count)
            let snapshot = try EditorTextCodec.decodeOwnedSubmittedBytes(exact, format: format)
            XCTAssertEqual(snapshot.bytes.count, limit)
            XCTAssertEqual(try EditorTextCodec.encode(snapshot.text, format: format), exact)
            XCTAssertThrowsError(try EditorTextCodec.decodeOwnedSubmittedBytes(exact + Data([0x61]), format: format)) {
                XCTAssertEqual($0 as? EditorTextError, .byteLimit)
            }
        }
    }

    func testOwnedLargeSubmissionSharesStorageAndRetainsSwiftCopyOnWriteIsolation() throws {
        // This API requires already-owned Swift Data, never NSMutableData aliases.
        var bytes = Data(repeating: 0x61, count: 4_096)
        let snapshot = try EditorTextCodec.decodeOwnedSubmittedBytes(bytes, format: .utf8)
        bytes.withUnsafeBytes { source in
            snapshot.bytes.withUnsafeBytes { retained in
                XCTAssertEqual(source.baseAddress, retained.baseAddress,
                               "Adopting owned submission bytes must not allocate another full payload")
            }
        }
        bytes[0] = 0x62
        XCTAssertEqual(snapshot.bytes.first, 0x61)
        XCTAssertEqual(snapshot.text.utf8.first, 0x61)
    }

    func testExistingHeuristicDecoderStillTreatsFirstBOMAsFormat() throws {
        let bytes = bom + bom + Data("text".utf8)
        let heuristic = try EditorTextCodec.decode(bytes)
        let explicit = try EditorTextCodec.decodeOwnedSubmittedBytes(bytes, format: .utf8)
        XCTAssertEqual(heuristic.format, .utf8WithBOM)
        XCTAssertEqual(heuristic.text.unicodeScalars.filter { $0.value == 0xFEFF }.count, 1)
        XCTAssertEqual(explicit.format, .utf8)
        XCTAssertEqual(explicit.text.unicodeScalars.filter { $0.value == 0xFEFF }.count, 2)
    }
}
