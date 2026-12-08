import Foundation
import XCTest
@testable import FusionCore

final class NativeChatFileAssistanceMarkerTests: XCTestCase {
    func testMarkerRoundTripsWithoutContextOrProposalAndLegacyBytesRemainUnchanged() throws {
        let id = UUID()
        let plain = try NativeChatMessageRecord(id: id, role: .assistant, content: "summary", createdAtMilliseconds: 1)
        let marked = try NativeChatMessageRecord(id: id, role: .assistant, content: "summary", createdAtMilliseconds: 1,
            fileAssistance: .proposalGenerated)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let plainBytes = try encoder.encode(plain), markedBytes = try encoder.encode(marked)
        XCTAssertFalse(String(decoding: plainBytes, as: UTF8.self).contains("fileAssistance"))
        XCTAssertEqual(try JSONDecoder().decode(NativeChatMessageRecord.self, from: plainBytes), plain)
        XCTAssertEqual(try JSONDecoder().decode(NativeChatMessageRecord.self, from: markedBytes), marked)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: markedBytes) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["id", "role", "content", "createdAt", "fileAssistance"])
        XCTAssertEqual(object["fileAssistance"] as? String, "proposalGenerated")
    }

    func testNullUnknownValuesExtraPayloadAndUserMarkerAreRejected() throws {
        let marker = try NativeChatMessageRecord(role: .assistant, content: "summary", fileAssistance: .proposalGenerated)
        let bytes = try JSONEncoder().encode(marker)
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        for value: Any in [NSNull(), "applied", ["text": "proposal"], 1] {
            var object = original; object["fileAssistance"] = value
            XCTAssertThrowsError(try JSONDecoder().decode(NativeChatMessageRecord.self, from: JSONSerialization.data(withJSONObject: object)))
        }
        var extra = original; extra["contextId"] = UUID().uuidString
        XCTAssertThrowsError(try JSONDecoder().decode(NativeChatMessageRecord.self, from: JSONSerialization.data(withJSONObject: extra)))
        XCTAssertThrowsError(try NativeChatMessageRecord(role: .user, content: "prompt", fileAssistance: .proposalGenerated))
    }
}
