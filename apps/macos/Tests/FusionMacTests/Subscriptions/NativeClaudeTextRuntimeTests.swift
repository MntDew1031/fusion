import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor final class NativeClaudeTextRuntimeTests: XCTestCase {
    private let session = UUID().uuidString
    private let id = UUID().uuidString.lowercased()
    private func initialized(_ parser: inout NativeClaudeTextResponse) throws {
        _ = try parser.consume(data(["type": "control_response", "response": ["subtype": "success", "request_id": id,
            "response": ["commands": [], "models": [["value": "default"]]]]]))
        _ = try parser.consume(data(["type": "system", "subtype": "init", "tools": [], "mcp_servers": [], "slash_commands": [], "permissionMode": "dontAsk", "model": "claude-sonnet-4-6"]))
        _ = try parser.consume(event(["type": "message_start", "message": ["id": "message-fixture", "role": "assistant"]]))
        _ = try parser.consume(event(["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]]))
    }
    private func candidateParser() throws -> NativeClaudeTextResponse {
        var parser = NativeClaudeTextResponse(requestID: id, model: "default",
                                              protocolProfile: .candidate2_1_318)
        _ = try parser.consume(data(["type": "control_response", "response": ["subtype": "success",
            "request_id": id, "pending_permission_requests": [], "pending_user_dialog_requests": [],
            "pending_elicitation_requests": [],
            "response": ["commands": [], "models": [["value": "default"]], "claude_code_version": "2.1.318"]]]))
        _ = try parser.consume(data(["type": "system", "subtype": "init", "tools": [],
            "mcp_servers": [], "slash_commands": [], "permissionMode": "dontAsk",
            "model": "claude-sonnet-4-6", "claude_code_version": "2.1.318"]))
        return parser
    }
    private func data(_ value: [String: Any]) throws -> Data {
        var object = value
        if object["type"] as? String != "control_response" {
            if object["session_id"] == nil { object["session_id"] = session }
            object["uuid"] = object["uuid"] ?? UUID().uuidString
            if ["stream_event", "assistant"].contains(object["type"] as? String ?? "") { object["parent_tool_use_id"] = NSNull() }
        }
        return try JSONSerialization.data(withJSONObject: object)
    }
    private func event(_ value: [String: Any]) throws -> Data { try data(["type": "stream_event", "event": value]) }
    private func finishMessage(_ parser: inout NativeClaudeTextResponse, text: String) throws {
        _ = try parser.consume(event(["type": "content_block_stop", "index": 0]))
        _ = try parser.consume(event(["type": "message_stop"]))
        _ = try parser.consume(data(["type": "assistant", "message": ["id": "message-fixture", "role": "assistant", "content": [["type": "text", "text": text]]]]))
    }
    private func result(_ text: String, error: Any = false) throws -> Data {
        try data(["type": "result", "subtype": "success", "is_error": error, "result": text])
    }
    private func delta(_ text: String) throws -> Data {
        try data(["type": "stream_event", "event": ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": text]]])
    }
    private func rateLimit(_ info: [String: Any], sessionID: String? = nil, uuid: String? = nil,
                           extra: [String: Any] = [:]) throws -> Data {
        var object: [String: Any] = ["type": "rate_limit_event", "rate_limit_info": info,
                                     "session_id": sessionID ?? session, "uuid": uuid ?? UUID().uuidString]
        object.merge(extra) { _, replacement in replacement }
        return try data(object)
    }
    func testExactInitializationRejectsForeignRequestsAndEnabledTools() throws {
        var parser = NativeClaudeTextResponse(requestID: id, model: "default")
        XCTAssertThrowsError(try parser.consume(data(["type": "control_response", "response": ["subtype": "success", "request_id": UUID().uuidString, "response": ["commands": [], "models": [["value": "default"]]]]]))) {
            XCTAssertEqual($0 as? NativeRuntimeError, .claudeTextProtocolRejected(.initializeIdentity))
        }
        _ = try parser.consume(data(["type": "control_response", "response": ["subtype": "success", "request_id": id, "response": ["commands": [], "models": [["value": "default"]]]]]))
        XCTAssertThrowsError(try parser.consume(data(["type": "system", "subtype": "init", "tools": ["Read"], "mcp_servers": []]))) {
            XCTAssertEqual($0 as? NativeRuntimeError, .claudeTextProtocolRejected(.sessionTools))
        }
        var commands = NativeClaudeTextResponse(requestID: id, model: "default")
        XCTAssertThrowsError(try commands.consume(data(["type": "control_response", "response": ["subtype": "success", "request_id": id, "response": ["commands": [["name": "plugin"]], "models": [["value": "default"]]]]]))) {
            XCTAssertEqual($0 as? NativeRuntimeError, .claudeTextProtocolRejected(.initializeCommands))
        }
        var model = NativeClaudeTextResponse(requestID: id, model: "default")
        XCTAssertThrowsError(try model.consume(data(["type": "control_response", "response": ["subtype": "success",
            "request_id": id, "response": ["commands": [], "models": [["value": "haiku"]]]]]))) {
            XCTAssertEqual($0 as? NativeRuntimeError, .claudeTextProtocolRejected(.initializeModel))
        }
    }
    func testSessionCapabilityRejectionsIdentifyTheExactField() throws {
        let cases: [(String, Any, NativeClaudeTextDiagnostic)] = [
            ("tools", ["Read"], .sessionTools),
            ("mcp_servers", [["name": "private-vendor"]], .sessionMCP),
            ("slash_commands", ["private-vendor"], .sessionSlashCommands),
            ("permissionMode", "private-vendor", .sessionPermission)
        ]
        for (field, value, diagnostic) in cases {
            var parser = NativeClaudeTextResponse(requestID: id, model: "default")
            _ = try parser.consume(data(["type": "control_response", "response": ["subtype": "success", "request_id": id,
                "response": ["commands": [], "models": [["value": "default"]]]]]))
            var session: [String: Any] = ["type": "system", "subtype": "init", "tools": [], "mcp_servers": [],
                "slash_commands": [], "permissionMode": "dontAsk", "model": "claude-sonnet-4-6"]
            session[field] = value
            XCTAssertThrowsError(try parser.consume(data(session))) {
                XCTAssertEqual($0 as? NativeRuntimeError, .claudeTextProtocolRejected(diagnostic))
            }
        }
    }
    func testCapabilityRejectionsUseClosedProtocolStages() throws {
        var system = NativeClaudeTextResponse(requestID: id, model: "default")
        _ = try system.consume(data(["type": "control_response", "response": ["subtype": "success", "request_id": id,
            "response": ["commands": [], "models": [["value": "default"]]]]]))
        _ = try system.consume(data(["type": "system", "subtype": "init", "tools": [], "mcp_servers": [],
            "slash_commands": [], "permissionMode": "dontAsk", "model": "claude-sonnet-4-6"]))
        XCTAssertNoThrow(try system.consume(data(["type": "system", "subtype": "private-vendor-event"])))
        XCTAssertNoThrow(try system.consume(data(["type": "system", "subtype": "future_status",
                                                 "private": "SYNTHETIC_SECRET"])))
        XCTAssertNil(system.result)
        for subtype in ["future_status", "sk-ant-test", "token_secret", String(repeating: "a", count: 33)] {
            let expected = subtype == "future_status" ? "future_status" : "unavailable"
            XCTAssertEqual(NativeClaudeTextDiagnostic.loggableSystemSubtype(subtype), expected)
        }
        XCTAssertThrowsError(try system.consume(data(["type": "system", "subtype": "token=secret\n"]))) {
            XCTAssertEqual($0 as? NativeRuntimeError, .claudeTextProtocolRejected(.systemUnknown))
        }
        XCTAssertThrowsError(try system.consume(data(["type": "system", "subtype": "future_status",
                                                     "session_id": UUID().uuidString]))) {
            XCTAssertEqual($0 as? NativeRuntimeError,
                           .foreignResponse(expected: "current Claude session", actual: "another session"))
        }
        XCTAssertThrowsError(try system.consume(data(["type": "system", "subtype": "init"]))) {
            XCTAssertEqual($0 as? NativeRuntimeError, .claudeTextProtocolRejected(.systemUnknown))
        }

        var block = NativeClaudeTextResponse(requestID: id, model: "default")
        _ = try block.consume(data(["type": "control_response", "response": ["subtype": "success", "request_id": id,
            "response": ["commands": [], "models": [["value": "default"]]]]]))
        _ = try block.consume(data(["type": "system", "subtype": "init", "tools": [], "mcp_servers": [],
            "slash_commands": [], "permissionMode": "dontAsk", "model": "claude-sonnet-4-6"]))
        _ = try block.consume(event(["type": "message_start", "message": ["id": "message-fixture", "role": "assistant"]]))
        XCTAssertThrowsError(try block.consume(event(["type": "content_block_start", "index": 0,
            "content_block": ["type": "private-vendor-block"]]))) {
            XCTAssertEqual($0 as? NativeRuntimeError, .claudeTextProtocolRejected(.contentBlockUnknown))
        }

        var deltaParser = NativeClaudeTextResponse(requestID: id, model: "default"); try initialized(&deltaParser)
        XCTAssertThrowsError(try deltaParser.consume(event(["type": "content_block_delta", "index": 0,
            "delta": ["type": "private-vendor-delta"]]))) {
            XCTAssertEqual($0 as? NativeRuntimeError, .claudeTextProtocolRejected(.contentDeltaUnknown))
        }

        var assistant = NativeClaudeTextResponse(requestID: id, model: "default"); try initialized(&assistant)
        _ = try assistant.consume(event(["type": "content_block_stop", "index": 0]))
        _ = try assistant.consume(event(["type": "message_stop"]))
        XCTAssertThrowsError(try assistant.consume(data(["type": "assistant", "message": ["id": "message-fixture",
            "role": "assistant", "content": [["type": "private-vendor-content"]]]]))) {
            XCTAssertEqual($0 as? NativeRuntimeError, .claudeTextProtocolRejected(.assistantUnknown))
        }

        var topLevel = NativeClaudeTextResponse(requestID: id, model: "default"); try initialized(&topLevel)
        XCTAssertThrowsError(try topLevel.consume(data(["type": "private-vendor-top-level"]))) {
            XCTAssertEqual($0 as? NativeRuntimeError, .claudeTextProtocolRejected(.topUnknown))
        }
    }
    func testProtocolDiagnosticLabelsContainNoVendorPayload() {
        XCTAssertEqual(NativeClaudeTextDiagnostic.system(subtype: "compact_boundary"), .systemCompactBoundary)
        XCTAssertEqual(NativeClaudeTextDiagnostic.system(subtype: "hook_started"), .systemHookStarted)
        XCTAssertEqual(NativeClaudeTextDiagnostic.system(subtype: "hook_progress"), .systemHookProgress)
        XCTAssertEqual(NativeClaudeTextDiagnostic.system(subtype: "hook_response"), .systemHookResponse)
        XCTAssertEqual(NativeClaudeTextDiagnostic.system(subtype: "files_persisted"), .systemFilesPersisted)
        XCTAssertEqual(NativeClaudeTextDiagnostic.system(subtype: "task_started"), .systemTaskStarted)
        XCTAssertEqual(NativeClaudeTextDiagnostic.system(subtype: "task_progress"), .systemTaskProgress)
        XCTAssertEqual(NativeClaudeTextDiagnostic.system(subtype: "task_notification"), .systemTaskNotification)
        XCTAssertEqual(NativeClaudeTextDiagnostic.system(subtype: "private-vendor"), .systemUnknown)
        let topLevels: [(String, NativeClaudeTextDiagnostic)] = [
            ("rate_limit_event", .topRateLimit), ("tool_progress", .topToolProgress),
            ("tool_use_summary", .topToolSummary), ("auth_status", .topAuthStatus),
            ("prompt_suggestion", .topPromptSuggestion), ("keep_alive", .topKeepAlive),
            ("control_request", .topControlRequest), ("user", .topUserEcho),
            ("private-vendor", .topUnknown)
        ]
        for (type, diagnostic) in topLevels {
            XCTAssertEqual(NativeClaudeTextDiagnostic.topLevel(type: type), diagnostic)
        }
        XCTAssertEqual(NativeClaudeTextDiagnostic.contentBlock(type: "tool_use"), .contentBlockTool)
        XCTAssertEqual(NativeClaudeTextDiagnostic.contentBlock(type: "server_tool_use"), .contentBlockServerTool)
        XCTAssertEqual(NativeClaudeTextDiagnostic.contentBlock(type: "private-vendor"), .contentBlockUnknown)
        XCTAssertEqual(NativeClaudeTextDiagnostic.contentDelta(type: "input_json_delta"), .contentDeltaToolInput)
        XCTAssertEqual(NativeClaudeTextDiagnostic.contentDelta(type: "private-vendor"), .contentDeltaUnknown)
        XCTAssertEqual(NativeClaudeTextDiagnostic.assistantContent(types: ["tool_use"]), .assistantTool)
        XCTAssertEqual(NativeClaudeTextDiagnostic.assistantContent(types: ["server_tool_use"]), .assistantServerTool)
        XCTAssertEqual(NativeClaudeTextDiagnostic.assistantContent(types: ["private-vendor"]), .assistantUnknown)
        for diagnostic in NativeClaudeTextDiagnostic.allCases {
            XCTAssertTrue(diagnostic.message.contains("[claude-text-\(diagnostic.rawValue)]"))
            XCTAssertFalse(diagnostic.message.contains("private-vendor"))
            XCTAssertFalse(diagnostic.message.contains("project tools"))
        }
    }
    func testRateLimitTelemetryIsValidatedAdvisoryAndDoesNotAlterExactCompletion() throws {
        var parser = NativeClaudeTextResponse(requestID: id, model: "default")
        _ = try parser.consume(data(["type": "control_response", "response": ["subtype": "success", "request_id": id,
            "response": ["commands": [], "models": [["value": "default"]]]]]))
        _ = try parser.consume(data(["type": "system", "subtype": "init", "tools": [], "mcp_servers": [],
            "slash_commands": [], "permissionMode": "dontAsk", "model": "claude-sonnet-4-6"]))
        XCTAssertNoThrow(try parser.consume(rateLimit(["status": "allowed", "rateLimitType": "five_hour",
            "resetsAt": 123.5, "utilization": 0.8, "overageStatus": "allowed_warning", "overageResetsAt": 456,
            "overageDisabledReason": "out_of_credits", "isUsingOverage": false, "surpassedThreshold": 0.75])))
        _ = try parser.consume(event(["type": "message_start", "message": ["id": "message-fixture", "role": "assistant"]]))
        _ = try parser.consume(event(["type": "content_block_start", "index": 0,
            "content_block": ["type": "text", "text": ""]]))
        _ = try parser.consume(delta("CLAUDE-RECOVERY-83"))
        XCTAssertNoThrow(try parser.consume(rateLimit(["status": "allowed_warning", "utilization": 0.9])))
        try finishMessage(&parser, text: "CLAUDE-RECOVERY-83")
        XCTAssertNoThrow(try parser.consume(rateLimit(["status": "rejected", "overageStatus": "allowed"])))
        _ = try parser.consume(result("CLAUDE-RECOVERY-83"))
        XCTAssertEqual(parser.result, "CLAUDE-RECOVERY-83")
    }
    func testRateLimitTelemetryRejectsInvalidShapeIdentityReplayAndPostTerminal() throws {
        let invalidInfo: [[String: Any]] = [[:], ["status": "other"], ["status": NSNull()],
            ["status": "allowed", "utilization": true], ["status": "allowed", "resetsAt": "123"],
            ["status": "allowed", "isUsingOverage": 1], ["status": "allowed", "rateLimitType": "unknown"],
            ["status": "allowed", "overageStatus": "unknown"],
            ["status": "allowed", "overageDisabledReason": 0],
            ["status": "allowed", "overageDisabledReason": "private-vendor"],
            ["status": "allowed", "tool": "Read"]]
        for info in invalidInfo {
            var parser = NativeClaudeTextResponse(requestID: id, model: "default"); try initialized(&parser)
            XCTAssertThrowsError(try parser.consume(rateLimit(info))) {
                XCTAssertEqual($0 as? NativeRuntimeError, .claudeTextProtocolRejected(.topRateLimit))
            }
        }
        for variant in ["session", "uuid", "envelope", "replay"] {
            var parser = NativeClaudeTextResponse(requestID: id, model: "default"); try initialized(&parser)
            let uuid = UUID().uuidString
            let frame = try rateLimit(["status": "allowed"],
                sessionID: variant == "session" ? UUID().uuidString : nil,
                uuid: variant == "uuid" ? "not-a-uuid" : uuid,
                extra: variant == "envelope" ? ["tool_input": [String: Any]()] : [:])
            if variant == "replay" { _ = try parser.consume(frame) }
            XCTAssertThrowsError(try parser.consume(frame), variant) {
                let expected: NativeRuntimeError = variant == "session"
                    ? .foreignResponse(expected: "current Claude session", actual: "another session")
                    : .claudeTextProtocolRejected(.topRateLimit)
                XCTAssertEqual($0 as? NativeRuntimeError, expected)
            }
        }
        var terminal = NativeClaudeTextResponse(requestID: id, model: "default"); try initialized(&terminal)
        _ = try terminal.consume(delta("done")); try finishMessage(&terminal, text: "done")
        _ = try terminal.consume(result("done"))
        XCTAssertThrowsError(try terminal.consume(rateLimit(["status": "allowed"]))) {
            XCTAssertEqual($0 as? NativeRuntimeError,
                           .unexpectedEvent("Claude sent output after its result."))
        }
    }
    func testCandidateDisplayAndOrphanReasoningRemainInertThroughExactReply() throws {
        var parser = try candidateParser()
        XCTAssertNoThrow(try parser.consume(data(["type": "system", "subtype": "status",
            "status": ["future": "shape"], "display_hint": "synthetic"])))
        XCTAssertNoThrow(try parser.consume(data(["type": "system", "subtype": "thinking_tokens",
            "estimated_tokens": "unknown", "thinking": "synthetic"])))
        let orphan = try event(["type": "content_block_delta", "index": 0,
            "delta": ["type": "thinking_delta", "thinking": "synthetic"]])
        XCTAssertNoThrow(try parser.consume(orphan))
        XCTAssertNoThrow(try parser.consume(event(["type": "display_progress", "payload": ["synthetic": true]])))
        XCTAssertNoThrow(try parser.consume(event(["type": "telemetry_update", "payload": ["synthetic": true]])))
        XCTAssertNil(parser.result)
        _ = try parser.consume(event(["type": "message_start", "message": ["id": "message-fixture", "role": "assistant"]]))
        _ = try parser.consume(event(["type": "content_block_start", "index": 0,
            "content_block": ["type": "text", "text": ""]]))
        _ = try parser.consume(delta("reply"))
        try finishMessage(&parser, text: "reply")
        _ = try parser.consume(result("reply"))
        XCTAssertEqual(parser.result, "reply")
        XCTAssertEqual(NativeCLIDisplayDiagnostics.shared.records.last?.vendor, .claude)
    }

    func testCandidateDisplayCannotHideAuthorityOrForeignSession() throws {
        let display = try event(["type": "display_progress", "payload": ["synthetic": true]])
        var replay = try candidateParser()
        _ = try replay.consume(display)
        XCTAssertThrowsError(try replay.consume(display))
        for changed: [String: Any] in [
            ["type": "stream_event", "event": ["type": "display_progress"],
             "session_id": UUID().uuidString, "uuid": UUID().uuidString, "parent_tool_use_id": NSNull()],
            ["type": "stream_event", "event": ["type": "display_progress"],
             "session_id": session, "uuid": UUID().uuidString, "parent_tool_use_id": "foreign"]
        ] {
            var parser = try candidateParser()
            XCTAssertThrowsError(try parser.consume(JSONSerialization.data(withJSONObject: changed)))
            XCTAssertNil(parser.result)
        }
    }

    func testCandidateMalformedQuotaHintIsOmittedAfterValidEnvelope() throws {
        var parser = try candidateParser()
        XCTAssertNoThrow(try parser.consume(rateLimit(["status": "future", "utilization": "unknown"])))
        XCTAssertNoThrow(try parser.consume(rateLimit(["status": "allowed", "tool": "synthetic"])))
        _ = try parser.consume(event(["type": "message_start", "message": ["id": "message-fixture", "role": "assistant"]]))
        _ = try parser.consume(event(["type": "content_block_start", "index": 0,
            "content_block": ["type": "text", "text": ""]]))
        _ = try parser.consume(delta("reply"))
        try finishMessage(&parser, text: "reply")
        _ = try parser.consume(result("reply"))
        XCTAssertEqual(parser.result, "reply")
        var badEnvelope = try candidateParser()
        XCTAssertNoThrow(try badEnvelope.consume(rateLimit(["status": "allowed"],
            extra: ["tool_input": [:]])))
        XCTAssertNil(badEnvelope.result)
    }
    func testTextCompletionMatchesStreamAndDurableLimit() throws {
        let maximum = NativeChatLibraryLimits.maximumMessageBytes
        XCTAssertEqual(NativeClaudeTextProtocol.maximumText, maximum)
        var parser = NativeClaudeTextResponse(requestID: id, model: "default"); try initialized(&parser)
        let text = String(repeating: "x", count: maximum)
        _ = try parser.consume(delta(text)); try finishMessage(&parser, text: text); _ = try parser.consume(result(text))
        XCTAssertEqual(parser.result, text)
        XCTAssertThrowsError(try parser.consume(result(text)))
        var oversized = NativeClaudeTextResponse(requestID: id, model: "default"); try initialized(&oversized)
        XCTAssertThrowsError(try oversized.consume(delta(text + "x")))
        var mismatched = NativeClaudeTextResponse(requestID: id, model: "default"); try initialized(&mismatched)
        _ = try mismatched.consume(delta("hello")); try finishMessage(&mismatched, text: "hello")
        XCTAssertThrowsError(try mismatched.consume(result("different")))
    }
    func testResultRejectsNumericBooleansDuplicateKeysAndTools() throws {
        for value in [0, 1] {
            var parser = NativeClaudeTextResponse(requestID: id, model: "default"); try initialized(&parser)
            _ = try parser.consume(delta("reply")); try finishMessage(&parser, text: "reply")
            XCTAssertThrowsError(try parser.consume(result("reply", error: value)))
        }
        XCTAssertThrowsError(try NativeClaudeTextProtocol.object(Data(#"{"type":"result","type":"assistant"}"#.utf8)))
        for object in [
            ["type": "control_request", "request": ["subtype": "can_use_tool"]],
            ["type": "assistant", "message": ["content": [["type": "tool_use", "name": "Read"]]]],
            ["type": "stream_event", "event": ["type": "content_block_start", "content_block": ["type": "server_tool_use"]]]
        ] {
            var parser = NativeClaudeTextResponse(requestID: id, model: "default"); try initialized(&parser)
            XCTAssertThrowsError(try parser.consume(data(object)))
        }
    }
    func testForeignSessionReplayedEventAndUnstartedBlockAreRejected() throws {
        var parser = NativeClaudeTextResponse(requestID: id, model: "default"); try initialized(&parser)
        XCTAssertThrowsError(try parser.consume(data(["type": "stream_event", "session_id": UUID().uuidString, "event": ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "foreign"]]])))
        let replay = try delta("one")
        _ = try parser.consume(replay)
        XCTAssertThrowsError(try parser.consume(replay))
        var stopped = NativeClaudeTextResponse(requestID: id, model: "default"); try initialized(&stopped)
        _ = try stopped.consume(event(["type": "content_block_stop", "index": 0]))
        XCTAssertThrowsError(try stopped.consume(delta("late")))
        var wrongBlock = NativeClaudeTextResponse(requestID: id, model: "default"); try initialized(&wrongBlock)
        XCTAssertThrowsError(try wrongBlock.consume(event(["type": "content_block_delta", "index": 1, "delta": ["type": "text_delta", "text": "wrong block"]])))
    }
    func testTerminalTextRequiresExactUTF8AndNonemptyDurableContent() throws {
        var parser = NativeClaudeTextResponse(requestID: id, model: "default"); try initialized(&parser)
        _ = try parser.consume(delta("é")); try finishMessage(&parser, text: "é")
        XCTAssertThrowsError(try parser.consume(result("e\u{301}")))
        var empty = NativeClaudeTextResponse(requestID: id, model: "default"); try initialized(&empty)
        // Pinned CLI omits empty mirrors. This synthetic late empty mirror may
        // now be rejected before the result; neither event order can complete.
        XCTAssertThrowsError(try {
            try finishMessage(&empty, text: "")
            _ = try empty.consume(result(""))
        }())
        XCTAssertNil(empty.result)
    }
    func testCancellationObservedDuringResolveCannotEnterClientAndAllowsNextRequest() async throws {
        try await checkCancelledAdmission(cancelDuringResolve: true)
    }
    func testCancellationObservedDuringCurrentnessCannotEnterClientAndAllowsNextRequest() async throws {
        try await checkCancelledAdmission(cancelDuringResolve: false)
    }
    private func checkCancelledAdmission(cancelDuringResolve: Bool) async throws {
        let fake = ClaudeTextFixtureClient()
        var cancelNext = true
        var failures = 0
        let runtime = NativeClaudeTextRuntime { _ in
            if cancelDuringResolve, cancelNext {
                cancelNext = false
                // This closure executes in the exact run task after its actor
                // hop. Cancel there deterministically, without sleep/scheduling
                // assumptions or a production-only injection callback.
                withUnsafeCurrentTask { task in
                    XCTAssertNotNil(task)
                    task?.cancel()
                }
            }
            return .init(client: fake, isCurrent: {
                if !cancelDuringResolve, cancelNext {
                    cancelNext = false
                    withUnsafeCurrentTask { task in
                        XCTAssertNotNil(task)
                        task?.cancel()
                    }
                }
                return true
            }, failed: { _ in failures += 1 })
        }
        let ticket = UUID().uuidString
        do {
            _ = try await collect(runtime, request: request(ticket: ticket))
            XCTFail("Cancellation at admission was lost")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .cancelled) }
        let rejectedCalls = await fake.generations
        XCTAssertEqual(rejectedCalls, 0)
        XCTAssertEqual(failures, 1)
        let next = try await collect(runtime, request: request(ticket: ticket))
        XCTAssertEqual(next.last, .completed(text: "fixture reply", finishReason: "stop", usage: nil))
        let recoveredCalls = await fake.generations
        XCTAssertEqual(recoveredCalls, 1, "Exact old cancellation cannot poison a new request")
    }
    func testImmediateCancelRejectsCompletionAndJoinsBeforeReuseRegardlessOfAdmissionWinner() async throws {
        let fake = ClaudeTextFixtureClient(hold: true)
        let runtime = NativeClaudeTextRuntime { _ in .init(client: fake, isCurrent: { true }) }
        let request = try request(ticket: UUID().uuidString)
        let stream = runtime.events(for: request)
        await runtime.cancel(requestID: request.requestID)
        do {
            for try await event in stream {
                // Accepted can already be buffered if generation won before
                // cancel began. A completion cannot escape this held client.
                if case .completed = event { XCTFail("Cancelled completion was published") }
            }
            XCTFail("Immediate cancellation was lost")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .cancelled) }
        let generations = await fake.generations
        XCTAssertTrue((0...1).contains(generations))
        let held = await fake.isHeld
        XCTAssertFalse(held, "cancel must join the exact client, not leave a continuation held")
        await fake.disableHold()
        let next = try await collect(runtime, request: self.request(ticket: UUID().uuidString))
        XCTAssertEqual(next.last, .completed(text: "fixture reply", finishReason: "stop", usage: nil))
        let recoveredCalls = await fake.generations
        XCTAssertEqual(recoveredCalls, generations + 1)
    }
    func testCapturedPinnedCLISequenceCompletesWithAssistantBeforeBlockStop() throws {
        // Captured from unchanged Claude Code 2.1.133 and a loopback-only fake
        // Anthropic server. Only synthetic text/IDs; account/catalog metadata removed.
        // Omitted init model is reconstituted synthetic metadata, not recovered capture evidence.
        let transcript = #"""
{"type":"control_response","response":{"subtype":"success","request_id":"fixture-initialize","response":{"commands":[],"models":[{"value":"default"},{"value":"sonnet"},{"value":"sonnet[1m]"},{"value":"haiku"},{"value":"claude-opus-4-7[1m]"}]}}}
{"type":"system","subtype":"init","session_id":"76e1fe25-09c2-44c6-8754-ac33ab8ef705","tools":[],"mcp_servers":[],"slash_commands":[],"permissionMode":"dontAsk","model":"claude-sonnet-4-6"}
{"type":"system","subtype":"status","status":"requesting","uuid":"701242f4-7dc0-4884-a4db-18e7f91266dc","session_id":"76e1fe25-09c2-44c6-8754-ac33ab8ef705"}
{"type":"stream_event","event":{"type":"message_start","message":{"id":"msg_fixture_only","type":"message","role":"assistant","content":[],"model":"claude-sonnet-4-6","stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":1,"output_tokens":0}}},"session_id":"76e1fe25-09c2-44c6-8754-ac33ab8ef705","parent_tool_use_id":null,"uuid":"4f4b53e2-acaa-4540-91c9-2138c00312b5","ttft_ms":7}
{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}},"session_id":"76e1fe25-09c2-44c6-8754-ac33ab8ef705","parent_tool_use_id":null,"uuid":"b025c819-7758-403a-82fc-bcd72b645c3c"}
{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Fixture reply."}},"session_id":"76e1fe25-09c2-44c6-8754-ac33ab8ef705","parent_tool_use_id":null,"uuid":"f965bb31-2527-4292-8818-9647cde5d1c4"}
{"type":"assistant","message":{"id":"msg_fixture_only","type":"message","role":"assistant","content":[{"type":"text","text":"Fixture reply."}],"model":"claude-sonnet-4-6","stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":1,"output_tokens":0},"context_management":null},"parent_tool_use_id":null,"session_id":"76e1fe25-09c2-44c6-8754-ac33ab8ef705","uuid":"3f741ca6-f80e-4b93-aea4-40893f3118e4"}
{"type":"stream_event","event":{"type":"content_block_stop","index":0},"session_id":"76e1fe25-09c2-44c6-8754-ac33ab8ef705","parent_tool_use_id":null,"uuid":"c66e4f61-3028-40d4-81e4-af3071291b4c"}
{"type":"stream_event","event":{"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"output_tokens":3}},"session_id":"76e1fe25-09c2-44c6-8754-ac33ab8ef705","parent_tool_use_id":null,"uuid":"004c7fb7-c619-4292-bd07-577c5f3295eb"}
{"type":"stream_event","event":{"type":"message_stop"},"session_id":"76e1fe25-09c2-44c6-8754-ac33ab8ef705","parent_tool_use_id":null,"uuid":"9a10f4fd-e0bf-4d78-b73d-90c30d28b363"}
{"type":"result","subtype":"success","session_id":"76e1fe25-09c2-44c6-8754-ac33ab8ef705","is_error":false,"result":"Fixture reply."}
"""#
        var parser = NativeClaudeTextResponse(requestID: "fixture-initialize", model: "default")
        var emitted = ""
        for line in transcript.split(separator: "\n") {
            if case .delta(let text) = try parser.consume(Data(line.utf8)) { emitted += text }
        }
        XCTAssertEqual(emitted, "Fixture reply.")
        XCTAssertEqual(parser.result, "Fixture reply.")
    }
    func testHistoryAndPromptTravelOnlyAsExplicitStdinData() throws {
        let request = try request(ticket: UUID().uuidString, history: [.init(role: .assistant, content: "earlier \"quoted\" reply")])
        let frame = try NativeClaudeTextProtocol.input(request)
        XCTAssertEqual(frame.last, 10)
        let value = try NativeClaudeTextProtocol.object(Data(frame.dropLast()))
        XCTAssertEqual(value["type"] as? String, "user")
        let message = try XCTUnwrap(value["message"] as? [String: Any])
        let content = try XCTUnwrap(message["content"] as? String)
        XCTAssertTrue(content.contains("Earlier conversation (JSON data):"))
        XCTAssertTrue(content.contains("Current user message:\nfixture prompt"))
    }
    func testSummaryInputPreservesEscapedHistoryAndPromptBytes() throws {
        let history = [NativeChatHistoryMessage(role: .assistant, content: "Quoted \\\"note\\\" and e\u{301}")]
        let prompt = "Current user message:\nSummarize \\\"this\\\" 😀"
        let request = try NativeRuntimeGenerateRequest(prompt: prompt, history: history,
            provider: .init(kind: .claude, providerId: "claude", modelId: "default", baseUrl: ""),
            maximumOutputTokens: 1_024, subscriptionConnectionID: UUID().uuidString,
            subscriptionPurpose: .summary)
        let wire = try NativeClaudeTextProtocol.input(request)
        let decoded = try NativeClaudeTextProtocol.object(Data(wire.dropLast()))
        let message = try XCTUnwrap(decoded["message"] as? [String: Any])
        let content = try XCTUnwrap(message["content"] as? String)
        let context = try JSONSerialization.data(withJSONObject: history.map { ["role": $0.role.rawValue, "content": $0.content] }, options: [.sortedKeys])
        XCTAssertTrue(content.utf8.elementsEqual(("Earlier conversation (JSON data):\n" + String(decoding: context, as: UTF8.self) + "\n\nCurrent user message:\n" + prompt).utf8))
    }
    func testPersistentProxyWorksAfterRestoreAndRejectsOldAccountTicket() async throws {
        let fake = ClaudeTextFixtureClient()
        let store = NativeClaudeSubscriptionStore(factory: { fake }, openBrowser: { _ in XCTFail(); return false })
        let runtime = store.makeChatRuntime()
        store.reconnectSavedAccount(); try await settle { store.isConnected }
        let ticket = try XCTUnwrap(store.chatAdmissionID)
        let events = try await collect(runtime, request: request(ticket: ticket))
        XCTAssertEqual(events, [.accepted, .delta("fixture reply"), .completed(text: "fixture reply", finishReason: "stop", usage: nil)])
        await store.disconnect()
        store.reconnectSavedAccount(); try await settle { store.isConnected }
        XCTAssertNotEqual(store.chatAdmissionID, ticket)
        do { _ = try await collect(runtime, request: request(ticket: ticket)); XCTFail("Stale account was accepted") } catch {}
        let calls = await fake.generations; XCTAssertEqual(calls, 1)
        await store.disconnect()
    }
    func testDisconnectRejectsLatePublicationFromRetainedClient() async throws {
        let fake = ClaudeTextFixtureClient(hold: true)
        let store = NativeClaudeSubscriptionStore(factory: { fake }, openBrowser: { _ in false })
        let runtime = store.makeChatRuntime(); store.reconnectSavedAccount(); try await settle { store.isConnected }
        let request = try request(ticket: XCTUnwrap(store.chatAdmissionID))
        let task = Task { try await self.collect(runtime, request: request) }
        try await fake.waitUntilHeld()
        await store.disconnect(); await fake.release()
        do { _ = try await task.value; XCTFail("Late response was published") } catch {}
    }
    func testRuntimeCancellationRejectsLateFakeCompletion() async throws {
        let fake = ClaudeTextFixtureClient(hold: true)
        let runtime = NativeClaudeTextRuntime { _ in .init(client: fake, isCurrent: { true }) }
        let request = try request(ticket: UUID().uuidString)
        let task = Task { try await self.collect(runtime, request: request) }
        try await fake.waitUntilHeld()
        await runtime.cancel(requestID: UUID().uuidString)
        let before = await fake.cancelCount; XCTAssertEqual(before, 0)
        await runtime.cancel(requestID: request.requestID)
        do { _ = try await task.value; XCTFail("Cancelled response was published") } catch {}
        let after = await fake.cancelCount; XCTAssertEqual(after, 1)
    }
    func testProtocolRejectionGetsClaudeGuidanceWithoutChangingAccountFailureOrRetry() async throws {
        for original in [NativeRuntimeError.claudeTextProtocolRejected(.contentBlockTool), .unsafeCapabilities,
                         .timedOut, .authenticationFailed, .malformedResponse,
                         .runtimeFailure(code: "claude-text-provider-result", message: "")] {
            let fake = ClaudeTextFixtureClient(firstFailure: original)
            let ticket = UUID().uuidString
            var failures: [NativeRuntimeError] = []
            let runtime = NativeClaudeTextRuntime { _ in
                .init(client: fake, isCurrent: { true }, failed: { error in
                    if let error = error as? NativeRuntimeError { failures.append(error) }
                })
            }
            do {
                _ = try await collect(runtime, request: request(ticket: ticket))
                XCTFail("Rejected provider activity must not produce a completed response")
            } catch {
                XCTAssertEqual(error as? NativeRuntimeError, original)
            }
            let accountFailure: NativeRuntimeError
            if case .claudeTextProtocolRejected = original { accountFailure = .unsafeCapabilities }
            else { accountFailure = original }
            XCTAssertEqual(failures, [accountFailure], "Account ownership receives the original capability failure")
            let next = try await collect(runtime, request: request(ticket: ticket))
            XCTAssertEqual(next.last, .completed(text: "fixture reply", finishReason: "stop", usage: nil))
            let calls = await fake.generations
            XCTAssertEqual(calls, 2, "No hidden fallback or automatic retry")
        }
        let message = NativeRuntimeError.claudeTextProtocolRejected(.contentBlockTool).localizedDescription
        XCTAssertTrue(message.contains("[claude-text-content-block-tool]"))
        XCTAssertTrue(message.contains("Fusion could not read Claude's response"))
        XCTAssertFalse(message.contains("project tools"))
        XCTAssertFalse(message.contains("sign in"))
    }
    func testProtocolRejectionKeepsConnectedClaudeAccountAndItsAdmissionTicket() async throws {
        let rejection = NativeRuntimeError.claudeTextProtocolRejected(.sessionTools)
        let fake = ClaudeTextFixtureClient(firstFailure: rejection)
        let store = NativeClaudeSubscriptionStore(factory: { fake }, openBrowser: { _ in XCTFail(); return false })
        let runtime = store.makeChatRuntime()
        store.reconnectSavedAccount(); try await settle { store.isConnected }
        let ticket = try XCTUnwrap(store.chatAdmissionID)
        do {
            _ = try await collect(runtime, request: request(ticket: ticket))
            XCTFail("Expected unsupported-activity rejection")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, rejection) }
        XCTAssertTrue(store.isConnected)
        XCTAssertEqual(store.chatAdmissionID, ticket)
        let next = try await collect(runtime, request: request(ticket: ticket))
        XCTAssertEqual(next.last, .completed(text: "fixture reply", finishReason: "stop", usage: nil))
        await store.disconnect()
    }
    private func request(ticket: String, history: [NativeChatHistoryMessage] = []) throws -> NativeRuntimeGenerateRequest {
        try .init(prompt: "fixture prompt", history: history, provider: .init(kind: .claude, providerId: "claude", modelId: "default", baseUrl: ""), subscriptionConnectionID: ticket)
    }
    private func collect(_ runtime: any NativeChatRuntime, request: NativeRuntimeGenerateRequest) async throws -> [NativeRuntimeEvent] {
        var events: [NativeRuntimeEvent] = []
        for try await event in runtime.events(for: request) { events.append(event) }
        return events
    }
    private func settle(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition() { guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }; try await Task.sleep(for: .milliseconds(5)) }
    }
}

private actor ClaudeTextFixtureClient: NativeClaudeAccountConnecting {
    var generations = 0
    var cancelCount = 0
    private var hold: Bool
    private var cancelledRequests = Set<String>()
    private let firstFailure: NativeRuntimeError?
    private var gate: CheckedContinuation<Void, Never>?
    private var cleanup: NativeRuntimeCleanupState = .pending
    init(hold: Bool = false, firstFailure: NativeRuntimeError? = nil) {
        self.hold = hold; self.firstFailure = firstFailure
    }
    func readAccount() async throws -> NativeClaudeAccountSummary? { .init(authMethod: "claude.ai", subscriptionType: "pro") }
    func login(subscription: Bool, onChallenge: @escaping @Sendable (NativeClaudeLoginChallenge) async -> Void) async throws { throw NativeClaudeAccountError.invalidRequest }
    func generateText(_ request: NativeRuntimeGenerateRequest, onEvent: @escaping @Sendable (NativeRuntimeEvent) async throws -> Void) async throws {
        generations += 1
        try await onEvent(.accepted)
        if generations == 1, let firstFailure { throw firstFailure }
        // A cancellation during onEvent must not be lost before gate install.
        if hold, !cancelledRequests.contains(request.requestID) { await withCheckedContinuation { gate = $0 } }
        // Intentionally publish even after disconnect/cancel: native owner must reject it.
        try await onEvent(.delta("fixture reply"))
        try await onEvent(.completed(text: "fixture reply", finishReason: "stop", usage: nil))
    }
    func waitUntilHeld() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while gate == nil { guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }; try await Task.sleep(for: .milliseconds(5)) }
    }
    var isHeld: Bool { gate != nil }
    func disableHold() { hold = false; release() }
    func release() { gate?.resume(); gate = nil }
    func cancelText(requestID: String) async {
        cancelledRequests.insert(requestID); cancelCount += 1; release()
    }
    func disconnect() async -> Bool { release(); cleanup = .settled; return true }
    var cleanupState: NativeRuntimeCleanupState { cleanup }
    func disconnectState() async -> NativeRuntimeCleanupState {
        _ = await disconnect()
        return cleanup
    }
    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState {
        _ = await disconnect()
        return cleanup
    }
}
