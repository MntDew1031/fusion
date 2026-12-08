import Foundation
import XCTest
@testable import FusionCore

final class NativeChatArchiveMessageScalarChunkerTests: XCTestCase {
    func testASCIIBoundaryAt32768And32769Bytes() throws {
        let exact = try message(String(repeating: "x", count: 32_768))
        let exactFragments = try NativeChatArchiveMessageScalarChunker.split(
            exact, maximumPayloadUTF8Bytes: 32_768)
        XCTAssertEqual(exactFragments.map(\.byteRange), [0..<32_768])
        assertExactCoverage(exactFragments, of: exact, capacity: 32_768)

        let overflow = try message(String(repeating: "x", count: 32_769))
        let overflowFragments = try NativeChatArchiveMessageScalarChunker.split(
            overflow, maximumPayloadUTF8Bytes: 32_768)
        XCTAssertEqual(overflowFragments.map(\.byteRange), [0..<32_768, 32_768..<32_769])
        assertExactCoverage(overflowFragments, of: overflow, capacity: 32_768)
    }

    func testWideLegalPromptsAt50_200And512KiB() throws {
        for byteCount in [50, 200, 512].map({ $0 * 1_024 }) {
            let source = try message(String(repeating: "a", count: byteCount))
            let fragments = try NativeChatArchiveMessageScalarChunker.split(
                source, maximumPayloadUTF8Bytes: 32_768)
            XCTAssertEqual(fragments.count, (byteCount + 32_767) / 32_768)
            assertExactCoverage(fragments, of: source, capacity: 32_768)
        }
    }

    func testEmojiAndDecomposedScalarsStayExactAcrossBoundaries() throws {
        let content = "A😀e\u{301}🙂Z"
        let source = try message(content, role: .user)
        let fragments = try NativeChatArchiveMessageScalarChunker.split(
            source, maximumPayloadUTF8Bytes: 4)
        XCTAssertEqual(fragments.map(\.byteRange), [0..<1, 1..<5, 5..<8, 8..<12, 12..<13])
        XCTAssertEqual(fragments.map { Array($0.content.unicodeScalars.map(\.value)) },
                       [[65], [0x1F600], [101, 0x301], [0x1F642], [90]])
        assertExactCoverage(fragments, of: source, capacity: 4)
    }

    func testLongCombiningRunMaySplitWithinGraphemeWithoutChangingBytes() throws {
        let content = "e" + String(repeating: "\u{301}", count: 16_384)
        let source = try message(content)
        let fragments = try NativeChatArchiveMessageScalarChunker.split(
            source, maximumPayloadUTF8Bytes: 1_023)
        XCTAssertGreaterThan(fragments.count, 2)
        XCTAssertEqual(fragments.first?.byteRange, 0..<1_023)
        assertExactCoverage(fragments, of: source, capacity: 1_023)
    }

    func testInvalidCapacityAndSingleScalarRefuseWithTypedErrors() throws {
        let source = try message("a😀")
        for capacity in [0, -1, Int.min] {
            XCTAssertThrowsError(try NativeChatArchiveMessageScalarChunker.split(
                source, maximumPayloadUTF8Bytes: capacity)) { error in
                XCTAssertEqual(error as? NativeChatArchiveMessageScalarChunkerError,
                               .invalidPayloadCapacity)
            }
        }
        XCTAssertThrowsError(try NativeChatArchiveMessageScalarChunker.split(
            source, maximumPayloadUTF8Bytes: 3)) { error in
            XCTAssertEqual(error as? NativeChatArchiveMessageScalarChunkerError,
                           .scalarExceedsPayloadCapacity(byteOffset: 1, scalarUTF8Bytes: 4))
        }
    }

    func testSplitIsDeterministicAndRetainsMessageIdentityAndRole() throws {
        let source = try message("ab😀e\u{301}xyz", role: .assistant)
        let first = try NativeChatArchiveMessageScalarChunker.split(
            source, maximumPayloadUTF8Bytes: 5)
        let second = try NativeChatArchiveMessageScalarChunker.split(
            source, maximumPayloadUTF8Bytes: 5)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.map(\.ordinal), Array(first.indices))
        XCTAssertTrue(first.allSatisfy { $0.messageID == source.id && $0.role == .assistant })
        assertExactCoverage(first, of: source, capacity: 5)
    }

    private func message(_ content: String, role: NativeChatMessageRole = .user) throws -> NativeChatMessageRecord {
        try NativeChatMessageRecord(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000123")!,
            role: role, content: content, createdAtMilliseconds: 1)
    }

    private func assertExactCoverage(_ fragments: [NativeChatArchiveMessageFragment],
                                     of source: NativeChatMessageRecord, capacity: Int,
                                     file: StaticString = #filePath, line: UInt = #line) {
        let original = Data(source.content.utf8)
        var reconstructed = Data()
        var nextOffset = 0
        for (ordinal, fragment) in fragments.enumerated() {
            let bytes = Data(fragment.content.utf8)
            XCTAssertEqual(fragment.messageID, source.id, file: file, line: line)
            XCTAssertEqual(fragment.role, source.role, file: file, line: line)
            XCTAssertEqual(fragment.ordinal, ordinal, file: file, line: line)
            XCTAssertEqual(fragment.byteRange, nextOffset..<(nextOffset + bytes.count), file: file, line: line)
            XCTAssertFalse(bytes.isEmpty, file: file, line: line)
            XCTAssertLessThanOrEqual(bytes.count, capacity, file: file, line: line)
            XCTAssertEqual(bytes, original.subdata(in: fragment.byteRange), file: file, line: line)
            reconstructed.append(bytes)
            nextOffset += bytes.count
        }
        XCTAssertEqual(nextOffset, original.count, file: file, line: line)
        XCTAssertEqual(reconstructed, original, file: file, line: line)
    }
}
