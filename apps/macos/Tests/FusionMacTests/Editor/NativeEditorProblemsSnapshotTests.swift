import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class NativeEditorProblemsSnapshotTests: XCTestCase {
    func testRowsPreserveReportOrderAndMapCRLFEmojiAndEndOfFile() {
        let source = "😀x\r\nnext\n"
        let report = NativeLanguageServiceDocuments.DiagnosticReport(items: [
            .init(message: "End", severity: .note, range: NSRange(location: 10, length: 0)),
            .init(message: "Emoji", severity: .error, range: NSRange(location: 0, length: 2)),
            .init(message: "Next", severity: .warning, range: NSRange(location: 5, length: 4)),
            .init(message: "After emoji", severity: .note, range: NSRange(location: 2, length: 1))
        ], truncated: true)
        let value = NativeEditorProblemsSnapshot(report: report, source: source)
        XCTAssertEqual(value.reportID, report.id)
        XCTAssertEqual(value.rows.map(\.id), [0, 1, 2, 3])
        XCTAssertEqual(value.rows.map(\.line), [3, 1, 2, 1])
        XCTAssertEqual(value.rows.map(\.column), [1, 1, 1, 2])
        XCTAssertEqual(value.errorCount, 1); XCTAssertEqual(value.warningCount, 1)
        XCTAssertTrue(value.truncated)
    }

    func testInvalidPresentationRangeDoesNotInventCleanOrClampedReport() {
        let report = NativeLanguageServiceDocuments.DiagnosticReport(items: [
            .init(message: "Outside", severity: .error, range: NSRange(location: 8, length: 3))
        ], truncated: false)
        let value = NativeEditorProblemsSnapshot(report: report, source: "text")
        XCTAssertEqual(value.state, .unavailable)
        XCTAssertNil(value.reportID); XCTAssertTrue(value.rows.isEmpty)
    }

    func testEmptyReportRemainsDifferentFromPendingOrUnavailable() {
        let report = NativeLanguageServiceDocuments.DiagnosticReport(items: [], truncated: false)
        let ready = NativeEditorProblemsSnapshot(report: report, source: "")
        XCTAssertEqual(ready.state, .ready)
        XCTAssertNotEqual(ready, .init(state: .checking))
        XCTAssertNotEqual(ready, .init(state: .unavailable))
    }

    func testPositionsMatchEditorForEveryUnicodeScalarBoundary() {
        let source = "😀x\r\nnext\ra\u{85}b\u{2028}c\u{2029}e\u{301}\n"
        let text = source as NSString
        let lineIndex = NativeEditorLineIndex(text)
        var offsets = [0], offset = 0
        for scalar in source.unicodeScalars {
            offset += scalar.utf16.count
            offsets.append(offset)
        }
        let report = NativeLanguageServiceDocuments.DiagnosticReport(items: offsets.map {
            .init(message: "Boundary", severity: .note, range: NSRange(location: $0, length: 0))
        }, truncated: false)
        let value = NativeEditorProblemsSnapshot(report: report, source: source)
        for (row, location) in zip(value.rows, offsets) {
            let line = lineIndex.line(at: location)
            XCTAssertEqual(row.line, line + 1, "Offset \(location)")
            XCTAssertEqual(row.column, text.substring(with: NSRange(location: lineIndex.starts[line],
                length: location - lineIndex.starts[line])).unicodeScalars.count + 1, "Offset \(location)")
        }
    }
}
