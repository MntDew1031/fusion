import Foundation
import XCTest
@testable import FusionMac

final class NativeClaudeWorkspaceRejectionDiagnosticTests: XCTestCase {
    func test75IThinkingDeltaCopiesOnlyBoundedStructuralSlots() throws {
        let canary = "PRIVATE/path/id"
        let frame = try JSONSerialization.data(withJSONObject: [
            "type": "stream_event", "api_message_id": "/private/\(canary)",
            "thinking_display": "summarized", "uuid": "uuid-\(canary)",
            "event": ["type": "content_block_delta", "index": 2,
                      "delta": ["type": "thinking_delta", "thinking": canary,
                                "estimated_tokens": 7]]
        ], options: [.sortedKeys])
        let record = NativeClaudeWorkspaceRejectionDiagnostic.capture(frame: frame, sequence: 7)
        XCTAssertTrue(record.copyText.contains("index=2"))
        XCTAssertTrue(record.copyText.contains("delta-type=thinking_delta"))
        XCTAssertTrue(record.copyText.contains("thinking-display=summarized"))
        XCTAssertTrue(record.fields.first?.knownKeys.contains("api_message_id") == true)
        XCTAssertTrue(record.fields.contains { $0.location == "event.delta" && $0.knownKeys.contains("estimated_tokens") })
        XCTAssertFalse(record.copyText.contains(canary))
        XCTAssertFalse(record.copyText.contains("/private/"))
        XCTAssertLessThan(record.copyText.utf8.count, 3_000)
    }

    func test75IStructuralLabelsRequireStrictASCII() throws {
        for (type, subtype, display, expectedType, expectedSubtype, expectedDisplay) in [
            ("stream_event", "message_delta", "updates", "stream_event", "message_delta", "updates"),
            ("future_event", "future_subtype", "future_display", "future_event", "future_subtype", "future_display"),
            ("stream_event\nPRIVATE", "message_delta/private", "updatés", "redacted", "redacted", "redacted")
        ] {
            let frame = try JSONSerialization.data(withJSONObject: [
                "type": type, "subtype": subtype, "thinking_display": display,
                "event": ["type": "content_block_delta", "index": -1,
                          "delta": ["type": "private_delta"]]
            ])
            let record = NativeClaudeWorkspaceRejectionDiagnostic.capture(frame: frame, sequence: 1)
            XCTAssertEqual(record.type, expectedType)
            XCTAssertEqual(record.subtype, expectedSubtype)
            XCTAssertTrue(record.copyText.contains("thinking-display=\(expectedDisplay)"))
            XCTAssertTrue(record.copyText.contains("index=unavailable"))
            XCTAssertTrue(record.copyText.contains("delta-type=private_delta"))
            XCTAssertFalse(record.copyText.contains("PRIVATE"))
        }
    }

    func test75IReasonCheckAndActiveBlockRequireExactParsedIndex() throws {
        let frame = try JSONSerialization.data(withJSONObject: [
            "type": "stream_event", "event": ["type": "content_block_delta", "index": 2,
                "delta": ["type": "thinking_delta", "thinking": "PRIVATE reasoning"]]
        ])
        let matched = NativeClaudeWorkspaceRejectionDiagnostic.capture(
            frame: frame, sequence: 3, error: NativeSubscriptionToolError.invalidPhase,
            stage: .stream, activeBlock: .thinking, activeBlockIndex: 2, check: .streamActiveBlock)
        XCTAssertEqual(matched.reason, "tool-phase")
        XCTAssertEqual(matched.stage, "stream")
        XCTAssertEqual(matched.check, "stream-active-block")
        XCTAssertEqual(matched.deltaIndex, 2)
        XCTAssertEqual(matched.activeBlock, "thinking")
        XCTAssertTrue(matched.copyText.contains("reason=tool-phase stage=stream check=stream-active-block"))
        XCTAssertFalse(matched.copyText.contains("PRIVATE"))

        let wrongIndex = NativeClaudeWorkspaceRejectionDiagnostic.capture(
            frame: frame, sequence: 3, error: NativeSubscriptionToolError.invalidPhase,
            stage: .stream, activeBlock: .thinking, activeBlockIndex: 1, check: .streamActiveBlock)
        XCTAssertEqual(wrongIndex.activeBlock, "none")
    }

    func test75INonstringLabelsAndNoncanonicalIndexAreRedacted() {
        let frame = Data(#"{"type":7,"subtype":false,"thinking_display":{"text":"PRIVATE"},"event":{"type":"content_block_delta","index":2.0,"delta":{"type":"future_delta","estimated_tokens":4}}}"#.utf8)
        let record = NativeClaudeWorkspaceRejectionDiagnostic.capture(frame: frame, sequence: 4)
        XCTAssertEqual(record.type, "redacted")
        XCTAssertEqual(record.subtype, "redacted")
        XCTAssertNil(record.deltaIndex)
        XCTAssertEqual(record.thinkingDisplay, "redacted")
        XCTAssertEqual(record.deltaType, "future_delta")
        XCTAssertEqual(record.fields.first { $0.location == "event" }?.typeLabel, "content_block_delta")
        XCTAssertEqual(record.fields.first { $0.location == "event.delta" }?.typeLabel, "future_delta")
        XCTAssertFalse(record.copyText.contains("PRIVATE"))
    }

    func testAdversarialFrameHasOnlyAllowlistedShapeAndBoundedCounts() throws {
        let canary = "PRIVATE-CANARY-75G"
        let frame = try JSONSerialization.data(withJSONObject: [
            "type": "stream_event", "session_id": "session-\(canary)", "uuid": "uuid-\(canary)",
            "unknown-\(canary)": ["path-\(canary)": "/private/\(canary)"],
            "event": ["type": "content_block_start", "index": 0,
                "content_block": ["type": "tool_use", "id": "tool-\(canary)",
                    "name": "tool-\(canary)", "input": ["secret": canary],
                    "unknown-\(canary)": [["nested-\(canary)": canary]]],
                "unknown-\(canary)": [canary, ["nested-\(canary)": canary]]]
        ], options: [.sortedKeys])
        let record = NativeClaudeWorkspaceRejectionDiagnostic.capture(frame: frame, sequence: 2)
        let copy = record.copyText
        XCTAssertEqual(record.sequence, 2)
        XCTAssertEqual(record.rawByteLength, frame.count)
        XCTAssertTrue(copy.contains("type=stream_event"))
        XCTAssertTrue(copy.contains("content-block-types=tool_use"))
        XCTAssertTrue(copy.contains("unknown="))
        XCTAssertLessThan(copy.utf8.count, 3_000)
        for forbidden in [canary, "session-", "uuid-", "tool-", "/private/", "input:", "secret"] {
            XCTAssertFalse(copy.contains(forbidden), "Diagnostic copied private content: \(forbidden)")
        }
    }

    func testMalformedAndVendorLabelsNeverCopyRawFrame() {
        let raw = Data("{\"type\":\"PRIVATE-TYPE\",\"subtype\":\"PRIVATE-SUBTYPE\",\"text\":\"PRIVATE-CANARY\"".utf8)
        let record = NativeClaudeWorkspaceRejectionDiagnostic.capture(frame: raw, sequence: 1)
        XCTAssertEqual(record.type, "unknown")
        XCTAssertEqual(record.subtype, "unknown")
        XCTAssertTrue(record.copyText.contains("parse=invalid-json"))
        XCTAssertFalse(record.copyText.contains("PRIVATE"))
        XCTAssertEqual(record.rawByteLength, raw.count)
    }

    func testStoreRetainsOnlyBoundedRecordsAndCopiesNewest() {
        let store = NativeClaudeWorkspaceRejectionStore()
        let frame = Data("{\"type\":\"result\"}".utf8)
        for sequence in 1...20 {
            store.append(NativeClaudeWorkspaceRejectionDiagnostic.capture(frame: frame, sequence: sequence))
        }
        XCTAssertLessThanOrEqual(store.records.count, 8)
        XCTAssertEqual(store.records.last?.sequence, 20)
        XCTAssertEqual(store.copyText, store.records.map(\.copyText).joined(separator: "\n\n"))
        XCTAssertLessThan(store.copyText.utf8.count, 25_000)
    }

    func testParserRejectionCapturesOnlyClosedShapeOnce() throws {
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(),
            tools: NativeSubscriptionToolCatalog.readNames)
        let catalog = try NativeSubscriptionToolCatalog(configuration: configuration, capability: .reads)
        var session = try NativeClaudeWorkspaceSession(runID: UUID(),
            initializeID: NativeSubscriptionOpaqueID("fixture-init"), selectedModel: "default", catalog: catalog)
        let canary = "PRIVATE-PARSER-CANARY"
        let frame = try JSONSerialization.data(withJSONObject: [
            "type": "unknown-\(canary)", "session_id": "session-\(canary)",
            "unknown-\(canary)": ["nested-\(canary)": canary]
        ])
        XCTAssertThrowsError(try session.receive(frame)) {
            XCTAssertTrue($0 is NativeSubscriptionToolError)
        }
        let record = try XCTUnwrap(NativeClaudeWorkspaceRejectionStore.shared.records.last)
        XCTAssertEqual(record.sequence, 1)
        XCTAssertEqual(record.rawByteLength, frame.count)
        XCTAssertEqual(record.type, "redacted")
        XCTAssertEqual(record.fields.first?.knownKeys, ["session_id", "type"])
        XCTAssertEqual(record.fields.first?.unknownCount, 1)
        XCTAssertFalse(record.copyText.contains(canary))
        XCTAssertFalse(record.copyText.contains("session-"))
    }
}
