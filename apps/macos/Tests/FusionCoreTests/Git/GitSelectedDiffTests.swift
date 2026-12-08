import Foundation
import XCTest
@testable import FusionCore

final class GitSelectedDiffTests: XCTestCase {
    private let path = Data("file.txt".utf8)
    private func record(_ counts: String, _ path: Data) -> Data {
        var data = Data(counts.utf8); data.append(path); data.append(0); return data
    }
    private func text(_ data: Data, isPatch: Bool = false, file: StaticString = #filePath,
                      line: UInt = #line) throws -> GitSelectedDiffText {
        guard case .text(let result) = GitSelectedDiff.classifyText(data, isPatch: isPatch) else {
            XCTFail("Expected complete text", file: file, line: line)
            throw GitSelectedDiffError.malformed
        }
        return result
    }
    private func rejects(_ data: Data, expected: Data? = nil, error: GitSelectedDiffError = .malformed,
                         file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try GitSelectedDiff.parseNumstat(data, expectedPath: expected ?? path), file: file, line: line) {
            XCTAssertEqual($0 as? GitSelectedDiffError, error, file: file, line: line)
        }
    }

    func testSummaryEmptyTextBinaryAndUInt64Boundary() throws {
        XCTAssertEqual(try GitSelectedDiff.parseNumstat(Data(), expectedPath: path), .none)
        XCTAssertEqual(try GitSelectedDiff.parseNumstat(record("0\t0\t", path), expectedPath: path), .text(added: 0, deleted: 0))
        XCTAssertEqual(try GitSelectedDiff.parseNumstat(record("18446744073709551615\t12\t", path), expectedPath: path),
                       .text(added: UInt64.max, deleted: 12))
        XCTAssertEqual(try GitSelectedDiff.parseNumstat(record("-\t-\t", path), expectedPath: path), .binary)
        XCTAssertEqual(try GitSelectedDiff.parseNumstat(record("0001\t02\t", path), expectedPath: path), .text(added: 1, deleted: 2))
    }
    func testPathConsumesAllRemainingTabsAndNewlinesAsExactBytes() throws {
        for bytes in [Data("\tname\tline\nend\t".utf8), Data([255, 9, 10, 254]), Data("--:(glob)*".utf8)] {
            XCTAssertEqual(try GitSelectedDiff.parseNumstat(record("2\t3\t", bytes), expectedPath: bytes), .text(added: 2, deleted: 3))
        }
        let decomposed = Data("e\u{301}".utf8), composed = Data("é".utf8)
        rejects(record("1\t2\t", decomposed), expected: composed)
        rejects(record("1\t2\t", path), expected: Data("FILE.txt".utf8))
    }
    func testMalformedCountsFramingRenameAndDuplicateNeverBecomeEmpty() {
        for counts in ["\t1\t", "1\t\t", "-\t1\t", "1\t-\t", "+1\t0\t", " 1\t0\t", "1.0\t0\t",
                       "18446744073709551616\t0\t", "0\t18446744073709551616\t", "1\n\t0\t"] {
            rejects(record(counts, path))
        }
        for bytes in [Data([0]), Data("1\t2\tfile.txt".utf8), Data("1\t2\t\0".utf8),
                      Data("1\t2\t\0old\0new\0".utf8), Data("1\t2\tfile.txt\0trailing".utf8),
                      record("1\t2\t", path) + record("1\t2\t", path)] { rejects(bytes) }
        rejects(Data(), expected: Data())
        rejects(Data(), expected: Data([1, 0, 2]))
    }
    func testSummaryLimitIsExactAndDataSlicesDoNotChangeIndexing() throws {
        let longest = Data(repeating: 120, count: GitSelectedDiff.maximumSummaryBytes - 5)
        XCTAssertEqual(try GitSelectedDiff.parseNumstat(record("1\t2\t", longest), expectedPath: longest), .text(added: 1, deleted: 2))
        rejects(record("1\t2\t", longest + Data([120])), expected: longest + Data([120]), error: .tooLarge)
        let wrapped = Data([99]) + record("1\t2\t", path)
        XCTAssertEqual(try GitSelectedDiff.parseNumstat(wrapped.dropFirst(), expectedPath: path), .text(added: 1, deleted: 2))
    }
    func testStrictUTF8NulAndRawLimitNeverProduceLossyText() throws {
        for bytes in [Data([0]), Data([0xc0, 0xaf]), Data([0xed, 0xa0, 0x80]), Data([0xf4, 0x90, 0x80, 0x80]),
                      Data([0xe2, 0x82]), Data([255])] {
            XCTAssertEqual(GitSelectedDiff.classifyText(bytes, isPatch: false), .nonText)
        }
        XCTAssertEqual(try text(Data()).displayText, "")
        let exact = Data(repeating: 120, count: GitSelectedDiff.maximumRawBytes)
        XCTAssertEqual(try text(exact).rawBytes, exact)
        XCTAssertEqual(GitSelectedDiff.classifyText(exact + Data([120]), isPatch: false), .tooLarge)
    }
    func testControlsBidiUnicodeSeparatorsAndEscapeLiteralsAreInert() throws {
        let source = Data("a\u{1b}[31m\r\u{7f}\u{85}\u{202e}b\u{2066}c\u{2069}\u{2028}\u{2029}\\u{1B}\n".utf8)
        let result = try text(source)
        XCTAssertEqual(result.rawBytes, source)
        XCTAssertEqual(result.displayText, "a\\u{1B}[31m\\u{D}\\u{7F}\\u{85}\\u{202E}b\\u{2066}c\\u{2069}\\u{2028}\\u{2029}\\\\u{1B}\n")
        XCTAssertFalse(result.displayText.unicodeScalars.contains { $0.value == 27 || $0.value == 0x202e })
        // BOM and joiners are valid UTF-8 format scalars, visibly escaped.
        XCTAssertEqual(try text(Data("\u{feff}a\u{200d}b".utf8)).displayText, "\\u{FEFF}a\\u{200D}b")
    }
    func testTabStopsUseProjectedScalarColumnsAndNewlineResets() throws {
        let source = Data("\ta\tbcd\t\né\t\u{1b}\tz\n".utf8)
        XCTAssertEqual(try text(source).displayText, "    a   bcd \né   \\u{1B}  z\n")
        XCTAssertEqual(try text(Data("界\tx\n".utf8)).displayText, "界   x\n", "Scalar columns deliberately do not guess font cell width")
    }
    func testRawUnicodeAndCanonicalDifferencesArePreserved() throws {
        let composed = Data("café 😀".utf8), decomposed = Data("cafe\u{301} 😀".utf8)
        let a = try text(composed), b = try text(decomposed)
        XCTAssertEqual(a.rawBytes, composed); XCTAssertEqual(b.rawBytes, decomposed)
        XCTAssertNotEqual(a, b, "Raw byte identity prevents Swift String canonical-equivalence from merging results")
        XCTAssertEqual(Data(a.displayText.utf8), composed)
        XCTAssertEqual(Data(b.displayText.utf8), decomposed)
    }
    func testDisplayByteLimitIncludesBackslashAndTabExpansion() throws {
        let exact = Data(repeating: 92, count: GitSelectedDiff.maximumRawBytes)
        XCTAssertEqual(try text(exact).displayText.utf8.count, GitSelectedDiff.maximumDisplayBytes)
        var overflow = exact; overflow[0] = 27
        XCTAssertEqual(GitSelectedDiff.classifyText(overflow, isPatch: false), .tooLarge)
        let tabs = Data(repeating: 9, count: GitSelectedDiff.maximumDisplayBytes / 4)
        XCTAssertEqual(try text(tabs).displayText.utf8.count, GitSelectedDiff.maximumDisplayBytes)
        XCTAssertEqual(GitSelectedDiff.classifyText(tabs + Data([9]), isPatch: false), .tooLarge)
    }
    func testLineBoundCountsTrailingEmptyLineAndCannotBeBypassedWithControls() throws {
        let exact = Data(repeating: 10, count: GitSelectedDiff.maximumDisplayLines - 1)
        XCTAssertEqual(try text(exact).displayText.utf8.count, exact.count)
        XCTAssertEqual(GitSelectedDiff.classifyText(exact + Data([10]), isPatch: false), .tooLarge)
        XCTAssertEqual(try text(Data("a\rb\u{85}c\u{2028}d".utf8)).displayText, "a\\u{D}b\\u{85}c\\u{2028}d")
    }
    func testHunkIndicesAreRawOrdinaryMarkersOnlyAndUntrackedHasNone() throws {
        let bytes = Data("diff --git a/f b/f\n@@ -1 +1 @@\n-old\n+new\n+@@ data\n@@@ combined\n @@ context\n@@ -8 +8 @@\n".utf8)
        XCTAssertEqual(try text(bytes, isPatch: true).hunkLineIndices, [1, 7])
        XCTAssertEqual(try text(bytes).hunkLineIndices, [])
        XCTAssertEqual(try text(Data("\u{1b}@@ hidden\n@@ \tmarker".utf8), isPatch: true).hunkLineIndices, [1])
    }
    func testHunkLimitRefusesWholeProjectionRatherThanPartialResult() throws {
        let exact = Data(String(repeating: "@@ -1 +1 @@\n", count: GitSelectedDiff.maximumHunks).utf8)
        XCTAssertEqual(try text(exact, isPatch: true).hunkLineIndices.count, GitSelectedDiff.maximumHunks)
        let over = exact + Data("@@ -1 +1 @@".utf8)
        XCTAssertEqual(GitSelectedDiff.classifyText(over, isPatch: true), .tooLarge)
        XCTAssertNotNil(try text(over, isPatch: false), "Untracked content is never interpreted as hunk metadata")
    }
}
