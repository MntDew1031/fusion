import Foundation
import XCTest
@testable import FusionCore

final class EditorUndoHistoryTests: XCTestCase {

    func testBitmapRestoresAllOrderedRangesAndAffinityWithoutSelectionCountCap() throws {
        let text = "a_b_c_d_" + String(repeating: "x_", count: 5_000)
        let ranges = stride(from: 0, to: text.utf16.count, by: 2).map { $0..<($0 + 1) }
        let selected = try EditorRecoverySelection.capture(ranges: ranges, affinity: .upstream, text: text)
        XCTAssertGreaterThan(ranges.count, 4_096)
        XCTAssertEqual(try selected.ranges(in: text), ranges)
        XCTAssertEqual(selected.affinity, .upstream)
        XCTAssertEqual(selected.bitmap?.count, (text.utf16.count + 7) / 8)
        XCTAssertEqual(try JSONDecoder().decode(EditorRecoverySelection.self, from: JSONEncoder().encode(selected)), selected)
    }

    func testCaretEmptyTextPaddingAndSurrogateBoundariesAreStrict() throws {
        XCTAssertEqual(try selection("").ranges(in: ""), [0..<0])
        XCTAssertThrowsError(try EditorRecoverySelection(utf16Count: 1, affinity: .downstream, caret: nil, bitmap: Data([0x81])))
        XCTAssertThrowsError(try EditorRecoverySelection(utf16Count: 8, affinity: .downstream, caret: nil, bitmap: Data([0])))
        XCTAssertThrowsError(try EditorRecoverySelection(utf16Count: 0, affinity: .downstream, caret: 0, bitmap: Data()))
        XCTAssertThrowsError(try EditorRecoverySelection.capture(ranges: [1..<1], affinity: .upstream, text: "😀"))
        let split = try EditorRecoverySelection(utf16Count: 2, affinity: .downstream, caret: nil, bitmap: Data([1]))
        XCTAssertThrowsError(try split.ranges(in: "😀"))
        XCTAssertThrowsError(try EditorRecoverySelection.capture(ranges: [0..<1, 1..<2], affinity: .downstream, text: "ab"))
    }

    func testUndoRedoCursorIsIndependentOfSavedBaselineAndCurrentSelection() throws {
        let first = try edit("one", "two"), second = try edit("two", "three")
        let history = try EditorRecoveryHistory(edits: [first, second], cursor: 1,
            logicalCharge: first.logicalCharge + second.logicalCharge)
        var document = EditorDocument(baseline: try snapshot("saved independently"))
        try document.replaceText("two")
        XCTAssertTrue(document.isModified)
        XCTAssertEqual(try first.applying(to: document.text, format: .utf8, forward: false), "one")
        XCTAssertEqual(try second.applying(to: document.text, format: .utf8, forward: true), "three")
        XCTAssertNoThrow(try history.validated(current: snapshot(document.text)))
        XCTAssertEqual(history.cursor, 1)
    }

    func testHistoryRejectsWrongCurrentTextForgedReplacementAndUnderchargedPayload() throws {
        let edit = try edit("before", "after")
        XCTAssertThrowsError(try EditorRecoveryHistory(edits: [edit], cursor: 1, logicalCharge: edit.logicalCharge - 1))
        let history = try EditorRecoveryHistory(edits: [edit], cursor: 1, logicalCharge: edit.logicalCharge)
        XCTAssertThrowsError(try history.validated(current: snapshot("wrong")))
        XCTAssertThrowsError(try EditorRecoveryHistory(edits: [edit], cursor: 2, logicalCharge: edit.logicalCharge))
        let forged = try EditorRecoveryEdit(action: .edit, location: 0, removedUTF8: Data("WRONG!".utf8),
            insertedUTF8: Data("after".utf8), beforeSelection: selection("before"), afterSelection: selection("after"))
        XCTAssertThrowsError(try forged.applying(to: "before", format: .utf8, forward: true))
        XCTAssertThrowsError(try EditorRecoveryEdit(action: .edit, location: Int.max, removedUTF8: Data([0x61]),
            insertedUTF8: Data([0x62]), beforeSelection: selection("a"), afterSelection: selection("b")))
    }

    func testDescriptionsDoNotExposeUndoPayload() throws {
        let change = try edit("PRIVATE_OLD", "PRIVATE_NEW")
        let history = try EditorRecoveryHistory(edits: [change], cursor: 1, logicalCharge: change.logicalCharge)
        for description in [String(reflecting: history), String(reflecting: change), String(reflecting: change.beforeSelection)] {
            XCTAssertFalse(description.contains("PRIVATE_"))
        }
    }

    private func snapshot(_ text: String, format: EditorTextFormat = .utf8) throws -> EditorTextSnapshot {
        try EditorTextCodec.decodeOwnedSubmittedBytes(EditorTextCodec.encode(text, format: format), format: format)
    }
    private func selection(_ text: String) throws -> EditorRecoverySelection {
        try .capture(ranges: [text.utf16.count..<text.utf16.count], affinity: .downstream, text: text)
    }
    private func edit(_ before: String, _ after: String) throws -> EditorRecoveryEdit {
        try .capture(action: .edit, before: before, after: after, beforeSelection: selection(before), afterSelection: selection(after))
    }
}
