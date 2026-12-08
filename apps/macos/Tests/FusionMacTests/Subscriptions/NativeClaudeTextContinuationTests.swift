import Foundation
import XCTest
@testable import FusionMac

final class NativeClaudeTextContinuationTests: XCTestCase {
    private let session = "6D8779CD-0E8A-423D-A069-D5682DDC410E"
    private func frame(_ value: [String: Any]) throws -> Data {
        var value = value
        if value["type"] as? String != "control_response" {
            value["session_id"] = value["session_id"] ?? session
            value["uuid"] = UUID().uuidString
            value["parent_tool_use_id"] = NSNull()
        }
        return try JSONSerialization.data(withJSONObject: value)
    }
    private func event(_ value: [String: Any]) throws -> Data { try frame(["type": "stream_event", "event": value]) }
    private func parser(requiresCompleteStop: Bool = false,
                        profile: NativeClaudeProtocolProfile = .pinned2_1_133) throws -> NativeClaudeTextResponse {
        var p = NativeClaudeTextResponse(requestID: "request", model: "sonnet",
                                         protocolProfile: profile, requiresCompleteStop: requiresCompleteStop)
        var response: [String: Any] = ["request_id": "request", "subtype": "success",
            "response": ["commands": [], "models": [["value": "sonnet"]],
                         "claude_code_version": profile.rawValue]]
        if profile.isCandidate {
            response["pending_permission_requests"] = [Any]()
            response["pending_user_dialog_requests"] = [Any]()
            if profile == .candidate2_1_318 { response["pending_elicitation_requests"] = [Any]() }
        }
        _ = try p.consume(frame(["type": "control_response", "response": response]))
        _ = try p.consume(frame(["type": "system", "subtype": "init", "tools": [], "mcp_servers": [],
            "slash_commands": [], "permissionMode": "dontAsk", "model": "claude-sonnet-4-6",
            "claude_code_version": profile.rawValue]))
        return p
    }
    private func start(_ p: inout NativeClaudeTextResponse, id: String) throws {
        _ = try p.consume(event(["type": "message_start", "message": ["id": id, "role": "assistant"]]))
    }
    private func open(_ p: inout NativeClaudeTextResponse, index: Int, text: String) throws {
        let action = try p.consume(event(["type": "content_block_start", "index": index,
            "content_block": ["type": "text", "text": text]]))
        if !text.isEmpty {
            guard case .delta(let actual) = action else { return XCTFail("Lost initial text") }
            XCTAssertEqual(actual, text)
        }
    }
    private func mirror(_ p: inout NativeClaudeTextResponse, id: String, text: String) throws {
        _ = try p.consume(frame(["type": "assistant", "message": ["id": id, "role": "assistant",
            "content": [["type": "text", "text": text]]]]))
    }
    private func close(_ p: inout NativeClaudeTextResponse, index: Int) throws {
        _ = try p.consume(event(["type": "content_block_stop", "index": index]))
    }
    private func stop(_ p: inout NativeClaudeTextResponse, reason: String) throws {
        _ = try p.consume(event(["type": "message_delta", "delta": ["stop_reason": reason, "stop_sequence": NSNull()]]))
        _ = try p.consume(event(["type": "message_stop"]))
    }
    private func message(_ p: inout NativeClaudeTextResponse, id: String, text: String, reason: String) throws {
        try start(&p, id: id); try open(&p, index: 0, text: text)
        try mirror(&p, id: id, text: text); try close(&p, index: 0); try stop(&p, reason: reason)
    }
    private func result(_ p: inout NativeClaudeTextResponse, text: String, error: Bool = false) throws {
        _ = try p.consume(frame(["type": "result", "subtype": "success", "is_error": error, "result": text]))
    }

    func test75LUnknownTopLevelNotificationIsInertBeforeInitialize() throws {
        var p = NativeClaudeTextResponse(requestID: "request", model: "sonnet", protocolProfile: .candidate2_1_318)
        XCTAssertNoThrow(try p.consume(JSONSerialization.data(withJSONObject: ["type": "future_notification", "session_id": ["future": true]])))
        XCTAssertNil(p.result)
    }

    func test75LCurrentResultUsesStreamedTextWithoutVendorSummary() throws {
        for summary: Any? in [nil, NSNull(), "different summary", ["future": true]] {
            var p = try parser(profile: .candidate2_1_318)
            try message(&p, id: "one", text: "Verified streamed answer", reason: "end_turn")
            var terminal: [String: Any] = ["type": "result", "subtype": "success", "is_error": false]
            terminal["result"] = summary
            _ = try p.consume(frame(terminal))
            XCTAssertEqual(p.result, "Verified streamed answer")
        }
    }

    func test75LCurrentUnknownNotificationCannotCompleteOrAlterAnswer() throws {
        var p = try parser(profile: .candidate2_1_318)
        _ = try p.consume(frame(["type": "future_notification", "permission_report": ["granted": true]]))
        XCTAssertNil(p.result)
        try message(&p, id: "one", text: "Verified streamed answer", reason: "end_turn")
        try result(&p, text: "Verified streamed answer")
        XCTAssertEqual(p.result, "Verified streamed answer")
    }

    func testActualPinnedCLIMaxTokensRecoveryTranscript() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("script/fixtures/claude_text_continuation_2_1_133.jsonl")
        let wire = try Data(contentsOf: fixture)
        var p = NativeClaudeTextResponse(requestID: "request", model: "sonnet")
        var deltas = ""
        for line in wire.split(separator: 10) {
            if case .delta(let text) = try p.consume(Data(line)) { deltas += text }
        }
        XCTAssertEqual(deltas, "Synthetic prefix. Synthetic completion.")
        XCTAssertEqual(p.result, deltas)
    }
    func testPinnedCLIWhitespaceMirrorOmissionPreservesLeadingAndTrailingBytes() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("script/fixtures/claude_text_whitespace_continuation_2_1_133.jsonl")
        var p = NativeClaudeTextResponse(requestID: "request", model: "sonnet")
        var deltas = ""
        for line in try Data(contentsOf: fixture).split(separator: 10) {
            if case .delta(let text) = try p.consume(Data(line)) { deltas += text }
        }
        XCTAssertEqual(deltas, " \n\tSynthetic prefix. Synthetic completion. \n\t")
        XCTAssertEqual(p.result, deltas)
    }
    func testPinnedCLIEmptyTrailingBlockKeepsVerifiedNonemptyReply() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("script/fixtures/claude_text_empty_tail_2_1_133.jsonl")
        var p = NativeClaudeTextResponse(requestID: "request", model: "sonnet")
        for line in try Data(contentsOf: fixture).split(separator: 10) { _ = try p.consume(Data(line)) }
        XCTAssertEqual(p.result, " \n\tSynthetic prefix. Synthetic completion.")
        var empty = try parser(); try start(&empty, id: "one"); try open(&empty, index: 0, text: "")
        try close(&empty, index: 0); try stop(&empty, reason: "end_turn")
        XCTAssertThrowsError(try result(&empty, text: "")); XCTAssertNil(empty.result)
    }
    func testOnlyExactCLIWhitespaceCanOmitMirrorAfterClosingBlock() throws {
        let spaces = "\u{0009}\u{000A}\u{000B}\u{000C}\u{000D} \u{00A0}\u{1680}\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}\u{2008}\u{2009}\u{200A}\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}\u{FEFF}"
        for omitted in ["", spaces] {
            var p = try parser(); try start(&p, id: "one")
            try open(&p, index: 0, text: omitted); try close(&p, index: 0)
            try open(&p, index: 1, text: "reply"); try mirror(&p, id: "one", text: "reply"); try close(&p, index: 1)
            try stop(&p, reason: "end_turn"); try result(&p, text: "reply")
            XCTAssertEqual(p.result, omitted + "reply")
        }
        for unverified in ["x", "\u{0085}", "\u{180E}", "\u{200B}"] {
            var p = try parser(); try start(&p, id: "one")
            try open(&p, index: 0, text: unverified); try close(&p, index: 0)
            try open(&p, index: 1, text: "reply")
            XCTAssertThrowsError(try mirror(&p, id: "one", text: "reply"))
            XCTAssertNil(p.result)
        }
    }
    func testWhitespaceOmissionCannotAuthorizeUnfinishedBlockOrMissingFinalMirror() throws {
        var p = try parser(); try start(&p, id: "one"); try open(&p, index: 0, text: " ")
        XCTAssertThrowsError(try stop(&p, reason: "end_turn"))
        XCTAssertThrowsError(try result(&p, text: " "))
        try close(&p, index: 0)
        try open(&p, index: 1, text: "reply"); try close(&p, index: 1); try stop(&p, reason: "end_turn")
        XCTAssertThrowsError(try result(&p, text: "reply")); XCTAssertNil(p.result)
    }
    func testMirrorAndTerminalFailureCodesAreClosedAndDistinct() throws {
        func check(_ expected: String, _ action: () throws -> Void) {
            XCTAssertThrowsError(try action()) {
                XCTAssertEqual($0 as? NativeRuntimeError, .runtimeFailure(code: expected, message: ""))
            }
        }
        var p = try parser(); try start(&p, id: "one"); try open(&p, index: 0, text: "reply")
        check("claude-text-mirror-mismatch") { try mirror(&p, id: "one", text: "wrong") }
        check("claude-text-result-state") { try result(&p, text: "reply") }
        try mirror(&p, id: "one", text: "reply")
        check("claude-text-mirror-shape") { try mirror(&p, id: "one", text: "reply") }
        try close(&p, index: 0); try stop(&p, reason: "end_turn")
        check("claude-text-provider-result") { try result(&p, text: "reply", error: true) }
        check("claude-text-result-mismatch") { try result(&p, text: "wrong") }
        XCTAssertNil(p.result)
    }
    func testMaxTokensContinuationPreservesAllVisibleBytesAndValidatesLastBlock() throws {
        var p = try parser()
        try message(&p, id: "one", text: "Prefix 👩🏽‍💻 e\u{301}\n", reason: "max_tokens")
        try message(&p, id: "two", text: "continued.\n", reason: "end_turn")
        try result(&p, text: "continued.\n")
        XCTAssertEqual(p.result, "Prefix 👩🏽‍💻 e\u{301}\ncontinued.\n")
    }
    func testMultipleBlocksUseLastMirrorForResultWithoutLosingEarlierBlock() throws {
        var p = try parser(); try start(&p, id: "one")
        for (index, text) in ["first\n", "second"].enumerated() {
            try open(&p, index: index, text: text); try mirror(&p, id: "one", text: text); try close(&p, index: index)
        }
        try stop(&p, reason: "end_turn"); try result(&p, text: "second")
        XCTAssertEqual(p.result, "first\nsecond")
    }
    func testFourMessagesAllowedButFifthRejected() throws {
        var p = try parser()
        for i in 0..<4 { try message(&p, id: "message-\(i)", text: "\(i)", reason: i == 3 ? "end_turn" : "max_tokens") }
        try result(&p, text: "3"); XCTAssertEqual(p.result, "0123")
        var exhausted = try parser()
        for i in 0..<4 { try message(&exhausted, id: "message-\(i)", text: "\(i)", reason: "max_tokens") }
        XCTAssertThrowsError(try start(&exhausted, id: "fifth"))
        XCTAssertNil(exhausted.result)
    }
    func testContinuationRequiresStoppedMirroredMessageAndFreshID() throws {
        for variant in ["open", "missing-mirror", "missing-stop", "replay", "end_turn", "refusal", "stop_sequence"] {
            var p = try parser(); try start(&p, id: "one"); try open(&p, index: 0, text: "prefix")
            if variant != "missing-mirror" { try mirror(&p, id: "one", text: "prefix") }
            if variant != "open" { try close(&p, index: 0) }
            if variant != "open" && variant != "missing-stop" {
                try stop(&p, reason: ["end_turn", "refusal", "stop_sequence"].contains(variant) ? variant : "max_tokens")
            }
            XCTAssertThrowsError(try start(&p, id: variant == "replay" ? "one" : "two"), variant)
            XCTAssertNil(p.result)
        }
    }
    func testMismatchedAndDuplicateMirrorsAreRejected() throws {
        var p = try parser(); try start(&p, id: "one"); try open(&p, index: 0, text: "prefix")
        XCTAssertThrowsError(try mirror(&p, id: "one", text: "different"))
        try mirror(&p, id: "one", text: "prefix")
        XCTAssertThrowsError(try mirror(&p, id: "one", text: "prefix"))
        XCTAssertNil(p.result)
    }
    func testPostMirrorDeltaCannotChangeVerifiedText() throws {
        var p = try parser(); try start(&p, id: "one"); try open(&p, index: 0, text: "prefix")
        try mirror(&p, id: "one", text: "prefix")
        XCTAssertThrowsError(try p.consume(event(["type": "content_block_delta", "index": 0,
            "delta": ["type": "text_delta", "text": "injected"]])))
    }
    func testResultCannotSubstituteAggregateOrUnverifiedFinalText() throws {
        for supplied in ["firstsecond", "first", "wrong"] {
            var p = try parser()
            try message(&p, id: "one", text: "first", reason: "max_tokens")
            try message(&p, id: "two", text: "second", reason: "end_turn")
            XCTAssertThrowsError(try result(&p, text: supplied)); XCTAssertNil(p.result)
        }
    }
    func testMissingMirrorAndErrorResultNeverComplete() throws {
        var p = try parser(); try start(&p, id: "one"); try open(&p, index: 0, text: "prefix")
        try close(&p, index: 0); try stop(&p, reason: "end_turn")
        XCTAssertThrowsError(try result(&p, text: "prefix")); XCTAssertNil(p.result)
        var q = try parser(); try message(&q, id: "one", text: "prefix", reason: "end_turn")
        XCTAssertThrowsError(try result(&q, text: "prefix", error: true)); XCTAssertNil(q.result)
    }
    func testRefusalAndStopSequenceRemainTerminalTextResponses() throws {
        for reason in ["refusal", "stop_sequence"] {
            var p = try parser(); try message(&p, id: "one", text: "reply", reason: reason)
            try result(&p, text: "reply"); XCTAssertEqual(p.result, "reply")
        }
    }
    func testSummaryRequiresOneVerifiedEndTurnBeforeResult() throws {
        for profile in NativeClaudeProtocolProfile.allCases {
            var complete = try parser(requiresCompleteStop: true, profile: profile)
            try message(&complete, id: "one", text: "summary", reason: "end_turn")
            try result(&complete, text: "summary")
            XCTAssertEqual(complete.result, "summary")
        }

        var missing = try parser(requiresCompleteStop: true)
        try start(&missing, id: "one"); try open(&missing, index: 0, text: "partial")
        try mirror(&missing, id: "one", text: "partial"); try close(&missing, index: 0)
        _ = try missing.consume(event(["type": "message_stop"]))
        XCTAssertThrowsError(try result(&missing, text: "partial")) {
            XCTAssertEqual($0 as? NativeRuntimeError,
                           .runtimeFailure(code: "claude-text-summary-terminal", message: ""))
        }
        XCTAssertNil(missing.result)
    }
    func testSummaryRejectsLengthRecoveryRefusalAndOtherStops() throws {
        for reason in ["max_tokens", "refusal", "stop_sequence"] {
            var p = try parser(requiresCompleteStop: true)
            try start(&p, id: "one"); try open(&p, index: 0, text: "partial")
            try mirror(&p, id: "one", text: "partial"); try close(&p, index: 0)
            XCTAssertThrowsError(try stop(&p, reason: reason), reason) {
                XCTAssertEqual($0 as? NativeRuntimeError,
                               .runtimeFailure(code: "claude-text-summary-terminal", message: ""))
            }
            XCTAssertThrowsError(try start(&p, id: "two"), reason)
            XCTAssertNil(p.result)
        }
    }
    func testSummaryRejectsProviderRetryAndSecondAssistantMessage() throws {
        var ordinary = try parser()
        _ = try ordinary.consume(frame(["type": "system", "subtype": "api_retry"]))
        try message(&ordinary, id: "one", text: "reply", reason: "end_turn")
        try result(&ordinary, text: "reply")
        XCTAssertEqual(ordinary.result, "reply")

        var summary = try parser(requiresCompleteStop: true)
        XCTAssertThrowsError(try summary.consume(frame(["type": "system", "subtype": "api_retry"]))) {
            XCTAssertEqual($0 as? NativeRuntimeError,
                           .runtimeFailure(code: "claude-text-summary-retry", message: ""))
        }
        XCTAssertNil(summary.result)

        var second = try parser(requiresCompleteStop: true)
        try message(&second, id: "one", text: "reply", reason: "end_turn")
        XCTAssertThrowsError(try start(&second, id: "two"))
        XCTAssertNil(second.result)
    }
    func testForeignSessionAndToolsStillRejectedInContinuation() throws {
        var p = try parser(); try message(&p, id: "one", text: "prefix", reason: "max_tokens")
        XCTAssertThrowsError(try p.consume(frame(["type": "stream_event", "session_id": UUID().uuidString,
            "event": ["type": "message_start", "message": ["id": "two", "role": "assistant"]]])))
        try start(&p, id: "two")
        XCTAssertThrowsError(try p.consume(event(["type": "content_block_start", "index": 0,
            "content_block": ["type": "tool_use", "name": "Write", "input": [:]]])))
    }
    func testUsageOnlyMessageDeltasPreserveRecordedReasonAndConflictsFail() throws {
        var p = try parser(); try start(&p, id: "one"); try open(&p, index: 0, text: "reply")
        try mirror(&p, id: "one", text: "reply"); try close(&p, index: 0)
        let updates: [[String: Any]] = [[:], ["stop_reason": NSNull()], ["stop_reason": "end_turn"], [:], ["stop_reason": NSNull()], ["stop_reason": "end_turn"]]
        for delta in updates {
            _ = try p.consume(event(["type": "message_delta", "delta": delta, "usage": ["output_tokens": 5]]))
        }
        XCTAssertThrowsError(try p.consume(event(["type": "message_delta", "delta": ["stop_reason": "max_tokens"]])))
        _ = try p.consume(event(["type": "message_stop"]))
        try result(&p, text: "reply"); XCTAssertEqual(p.result, "reply")
    }
    func testOutputBudgetRemainsCumulativeAcrossMessages() throws {
        var p = try parser()
        let text = String(repeating: "a", count: NativeClaudeTextProtocol.maximumText / 2 + 1)
        try message(&p, id: "one", text: text, reason: "max_tokens")
        try start(&p, id: "two")
        XCTAssertThrowsError(try open(&p, index: 0, text: text)) {
            XCTAssertEqual($0 as? NativeRuntimeError, .outputTooLarge)
        }
    }
}
