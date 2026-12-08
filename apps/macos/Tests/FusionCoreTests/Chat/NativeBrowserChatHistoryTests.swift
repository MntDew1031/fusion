import CryptoKit
import Foundation
import XCTest
@testable import FusionCore

final class NativeBrowserChatHistoryTests: XCTestCase {
    func testBrowserReceiptRetainsExactFullPayloadAcrossDecode() throws {
        let text = String(repeating: "🦅", count: 16_384)
        let record = try JSONDecoder().decode(NativeChatToolRecord.self, from: recordJSON(text: text))
        XCTAssertEqual(record.outcome?.output?.excerpt, text)
        XCTAssertEqual(record.outcome?.output?.isTruncated, false)
        XCTAssertNil(record.relativePath)
        XCTAssertEqual(try JSONDecoder().decode(NativeChatToolRecord.self, from: JSONEncoder().encode(record)), record)
    }

    func testExpandedReceiptIsOnlyAdmittedForKnownBrowserTools() throws {
        for name in ["readFile", "browser_invented", "other"] {
            XCTAssertThrowsError(try JSONDecoder().decode(NativeChatToolRecord.self,
                from: recordJSON(text: String(repeating: "a", count: 2_049), toolName: name)))
        }
        XCTAssertThrowsError(try JSONDecoder().decode(NativeChatToolRecord.self,
            from: recordJSON(text: String(repeating: "a", count: 65_537))))
        XCTAssertEqual(NativeChatToolOutput(observedUTF8: String(repeating: "a", count: 3_000)).excerpt.utf8.count, 2_048)
    }

    func testBrowserTurnRetainedOutputHasAggregateLimit() throws {
        let records = try (1...9).map { index in
            try JSONDecoder().decode(NativeChatToolRecord.self,
                from: recordJSON(text: String(repeating: "a", count: 65_536), sequence: index))
        }
        XCTAssertNoThrow(try NativeChatToolHistory(records: Array(records.prefix(8))))
        XCTAssertThrowsError(try NativeChatToolHistory(records: records))
    }

    func testNextIntentReservesMaximumWhileCompletedCallsUseActualBytes() throws {
        let completed = try (1...8).map { index in
            try JSONDecoder().decode(NativeChatToolRecord.self,
                from: recordJSON(text: String(repeating: "a", count: 60_000), sequence: index))
        }
        let intent = try NativeChatToolRecord(executionID: "browser-history", callID: "next", sequence: 9,
            toolName: "browser_take_screenshot", requestedAtMilliseconds: 2)
        XCTAssertNoThrow(try NativeChatToolHistory(records: completed))
        XCTAssertThrowsError(try NativeChatToolHistory(records: completed + [intent]))
        let small = try intent.recording(outcome: .init(status: .completed, observedAtMilliseconds: 2,
            output: .init(browserObservedUTF8: "small")))
        XCTAssertNoThrow(try NativeChatToolHistory(records: completed + [small]))
    }

    func testThreadReceiptCapRemains512() throws {
        let records = try (0..<513).map { index in
            try NativeChatToolRecord(executionID: "execution-\(index / 100)", callID: "call-\(index)",
                sequence: index % 100 + 1, toolName: "readFile", requestedAtMilliseconds: 1)
        }
        XCTAssertEqual(NativeChatToolHistory.maximumRecordsPerThread, 512)
        XCTAssertNoThrow(try NativeChatToolHistory(records: Array(records.prefix(512))))
        XCTAssertThrowsError(try NativeChatToolHistory(records: records))
    }

    private func recordJSON(text: String, toolName: String = "browser_snapshot", sequence: Int = 1) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "executionID": "browser-history", "callID": "call-\(sequence)", "sequence": sequence,
            "toolName": toolName, "requestedAtMilliseconds": 1, "delivery": "delivered",
            "outcome": ["status": "completed", "observedAtMilliseconds": 2,
                "output": ["excerpt": text, "sha256": Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString(),
                           "totalByteCount": text.utf8.count, "sourceTruncated": false]]])
    }
}
