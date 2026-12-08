import XCTest
@testable import FusionMac

final class NativeSSHPTYCursorTests: XCTestCase {
    private let id = String(repeating: "ab", count: 16)

    func testReattachSkipsReplayOverlapAndPreservesRawByteOffsets() throws {
        var cursor = NativeSSHPTYCursor()
        XCTAssertEqual(try cursor.consume(frame(["type": "ready", "id": id, "offset": 0])), .ready(id))
        XCTAssertEqual(try cursor.consume(data([0xC3, 0xA9], at: 0)), .output(Data([0xC3, 0xA9])))
        cursor.beginAttachment()
        XCTAssertEqual(try cursor.consume(frame(["type": "ready", "id": id, "offset": 2])), .ready(id))
        XCTAssertEqual(try cursor.consume(data([0xC3, 0xA9], at: 0)), .output(Data()))
        XCTAssertEqual(try cursor.consume(data([0xA9, 0x00, 0xFF], at: 1)), .output(Data([0x00, 0xFF])))
        XCTAssertEqual(cursor.offset, 4)
    }

    func testRequiresGapNoticeAndRefusesWrongSession() throws {
        var cursor = NativeSSHPTYCursor()
        _ = try cursor.consume(frame(["type": "ready", "id": id, "offset": 0]))
        XCTAssertThrowsError(try cursor.consume(data([1], at: 10)))
        XCTAssertEqual(cursor.offset, 0)
        XCTAssertEqual(try cursor.consume(frame(["type": "gap", "offset": 10])), .gap)
        XCTAssertEqual(try cursor.consume(data([1], at: 10)), .output(Data([1])))
        cursor.beginAttachment()
        XCTAssertThrowsError(try cursor.consume(frame(["type": "ready", "id": String(repeating: "f", count: 32), "offset": 11])))
        XCTAssertEqual(cursor.offset, 11)
    }

    func testReviewedRootRefusalCannotBecomeReady() throws {
        var cursor = NativeSSHPTYCursor()
        let refusal = try Data([7, 0, 0, 0, 1]) + JSONSerialization.data(withJSONObject:
            ["type": "refused", "reason": "reviewed remote project root changed"])
        XCTAssertThrowsError(try cursor.consume(refusal)) { error in
            guard case NativeSSHPTYCursor.Failure.rootChanged = error else { return XCTFail("wrong refusal: \(error)") }
        }
        XCTAssertNil(cursor.id)
    }

    private func data(_ bytes: [UInt8], at offset: Int) throws -> Data {
        try frame(["type": "data", "offset": offset, "data": Data(bytes).base64EncodedString()])
    }

    private func frame(_ object: [String: Any]) throws -> Data {
        try Data([0, 0, 0, 0, 1]) + JSONSerialization.data(withJSONObject: object)
    }
}
