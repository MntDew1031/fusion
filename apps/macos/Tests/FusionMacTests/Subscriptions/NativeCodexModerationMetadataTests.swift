import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexModerationMetadataTests: XCTestCase {
    func testPinnedSchemaAcceptsEveryJSONMetadataTypeWithoutInventingShape() throws {
        for value: Any in [NSNull(), true, 1, "opaque", [], ["nested": ["approval": "not authority"]]] {
            try validate(frame(["metadata": value]))
        }
        // The released params schema allows additional fields; they are discarded too.
        try validate(frame(["metadata": NSNull(), "future": ["model": "not a selection"]]))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: frame()) as? [String: Any])
        object["emittedAtMs"] = Int64.max
        try validate(JSONSerialization.data(withJSONObject: object))
    }

    func testDisplayEnvelopeAdditionsAndTimestampShapesAreDiscarded() throws {
        for fields: [String: Any] in [["emittedAtMs": true], ["emittedAtMs": 1.5], ["unexpected": true]] {
            var outer = try XCTUnwrap(JSONSerialization.jsonObject(with: frame()) as? [String: Any])
            outer.merge(fields) { _, new in new }
            XCTAssertNoThrow(try validate(JSONSerialization.data(withJSONObject: outer)))
        }
    }

    func testRequiredFieldsEnvelopeAndExactOwnedIdentitiesFailClosed() throws {
        for key in ["metadata", "threadId", "turnId"] {
            var params: [String: Any] = ["metadata": NSNull(), "threadId": "thread", "turnId": "turn"]
            params[key] = nil
            XCTAssertThrowsError(try validate(JSONSerialization.data(withJSONObject: ["method": "turn/moderationMetadata", "params": params])), key)
        }
        for fields: [String: Any] in [["threadId": "foreign"], ["turnId": "old"], ["threadId": NSNull()], ["turnId": 1]] {
            XCTAssertThrowsError(try validate(frame(fields)))
        }
        let unicode = try frame(["threadId": "e\u{301}", "turnId": "u"])
        XCTAssertThrowsError(try NativeCodexProtocol.validateTurnModerationMetadata(unicode, threadID: "é", turnID: "u"))
        for fields: [String: Any] in [["method": "other"], ["id": 1], ["id": NSNull()]] {
            var outer = try XCTUnwrap(JSONSerialization.jsonObject(with: frame()) as? [String: Any])
            outer.merge(fields) { _, new in new }
            XCTAssertThrowsError(try validate(JSONSerialization.data(withJSONObject: outer)))
        }
    }

    func testDuplicateMalformedDeepAndOversizedFramesRemainRejected() throws {
        for raw in [#"{"method":"turn/moderationMetadata","params":{"threadId":"thread","turnId":"turn","metadata":null,"metadata":true}}"#,
                    #"{"method":"turn/moderationMetadata","method":"other","params":{"threadId":"thread","turnId":"turn","metadata":null}}"#,
                    #"{"method":"turn/moderationMetadata","params":{"threadId":"thread","turnId":"turn","metadata":NaN}}"#] {
            XCTAssertThrowsError(try validate(Data(raw.utf8)))
        }
        let deep = "{\"method\":\"turn/moderationMetadata\",\"params\":{\"threadId\":\"thread\",\"turnId\":\"turn\",\"metadata\":" + String(repeating: "[", count: 65) + "null" + String(repeating: "]", count: 65) + "}}"
        XCTAssertThrowsError(try validate(Data(deep.utf8)))
        XCTAssertThrowsError(try validate(frame(["metadata": String(repeating: "x", count: NativeCodexProtocol.maximumFrameBytes)])))
    }

    private func frame(_ fields: [String: Any] = [:]) throws -> Data {
        var params: [String: Any] = ["threadId": "thread", "turnId": "turn", "metadata": NSNull()]
        params.merge(fields) { _, new in new }
        return try JSONSerialization.data(withJSONObject: ["method": "turn/moderationMetadata", "params": params])
    }
    private func validate(_ frame: Data) throws {
        try NativeCodexProtocol.validateTurnModerationMetadata(frame, threadID: "thread", turnID: "turn")
    }
}
