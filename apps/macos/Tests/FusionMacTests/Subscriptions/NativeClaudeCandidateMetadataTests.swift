import Foundation
import XCTest
@testable import FusionMac

/// The synthetic trace comes from the exact retained 2.1.301 with both builtin
/// plugins disabled. Only the initialize catalog/request ID and neutral cwd were
/// replaced. This replay exercises native projection/echo, not a vendor process.
@MainActor
final class NativeClaudeCandidateMetadataTests: XCTestCase {
    func test75LResultSignalUsesStreamedAnswerDespite26KeyTelemetry() async throws {
        let fixture = try fixture()
        try await fixture.replay(until: 23)
        var result = fixture.frames[23]
        XCTAssertEqual(result.count, 26)
        // Same complete key shape as result #89; only informational enum/schema drift.
        result["fast_mode_state"] = "disabled"
        result["subagent_stats"] = ["spawned": 0, "future_counts": ["finished": 0]]
        try await fixture.handle(fixture.session.receive(data(result)))
        XCTAssertEqual(fixture.session.terminalCandidate?.text, "Candidate native read completed.")
        XCTAssertTrue(fixture.session.readyToCloseInput)
        XCTAssertEqual(fixture.nativeCalls, 1)
    }

    func test75LResultSignalDoesNotRequireResultTextOrTelemetry() async throws {
        let fixture = try fixture()
        try await fixture.replay(until: 23)
        let source = fixture.frames[23]
        let result = source.filter { ["type", "subtype", "is_error", "session_id", "uuid"].contains($0.key) }
        try await fixture.handle(fixture.session.receive(data(result)))
        XCTAssertEqual(fixture.session.terminalCandidate?.text, fixture.text)
        XCTAssertTrue(fixture.session.readyToCloseInput)
    }

    func test75LUnknownNotificationsAndUnactionedKeysContinueTurn() async throws {
        let fixture = try fixture()
        try await fixture.replay(until: 5)
        let session = try XCTUnwrap(fixture.frames[4]["session_id"] as? String)
        for type in ["future_notification", "system"] {
            XCTAssertTrue(try fixture.session.receive(data([
                "type": type, "subtype": "future_status", "session_id": session,
                "uuid": UUID().uuidString, "permission_telemetry": ["future": true],
                "tool_report": ["name": "unoffered_tool"],
            ])).isEmpty)
        }
        try await fixture.replay(until: fixture.frames.count)
        XCTAssertEqual(fixture.nativeCalls, 1)
        XCTAssertTrue(fixture.session.readyToCloseInput)
    }

    func test75LResultSignalStillRejectsForeignIdentityAndExplicitFailure() async throws {
        let fixture = try fixture()
        try await fixture.replay(until: 23)
        let result = fixture.frames[23]
        reject([changing(result, key: "session_id", value: "foreign-session"),
                changing(result, key: "is_error", value: true),
                changing(result, key: "subtype", value: "error_during_execution"),
                changing(result, key: "subtype", value: "cancelled")],
               from: fixture.session, original: try fixture.bytes(at: 23))
    }

    func test75LUnofferedCallbackReceivesToolErrorWithoutNativeDispatch() async throws {
        let fixture = try fixture()
        try await fixture.replay(until: 5)
        let actions = try fixture.session.receive(data([
            "type": "control_request", "request_id": "synthetic-unoffered-call",
            "request": ["subtype": "mcp_message", "server_name": "fusion", "message": [
                "jsonrpc": "2.0", "id": "synthetic-rpc", "method": "tools/call",
                "params": ["name": "unoffered_tool", "arguments": [:],
                           "_meta": ["claudecode/toolUseId": "synthetic-tool", "progressToken": "synthetic-rpc"]],
            ]],
        ]))
        guard case .sendControl(_, let reply) = try XCTUnwrap(actions.first) else {
            return XCTFail("Expected a correlated tool refusal")
        }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: reply.bytes) as? [String: Any])
        let response = try XCTUnwrap(object["response"] as? [String: Any])
        let payload = try XCTUnwrap(response["response"] as? [String: Any])
        let rpc = try XCTUnwrap(payload["mcp_response"] as? [String: Any])
        let result = try XCTUnwrap(rpc["result"] as? [String: Any])
        XCTAssertEqual(rpc["id"] as? String, "synthetic-rpc")
        XCTAssertEqual(result["isError"] as? Bool, true)
        XCTAssertEqual(fixture.nativeCalls, 0)
        try await fixture.handle(actions)
        try await fixture.replay(until: fixture.frames.count)
        XCTAssertEqual(fixture.nativeCalls, 1)
        XCTAssertTrue(fixture.session.readyToCloseInput)
    }

    func test75LStreamedUnofferedToolIsRefusedWithoutEnteringNativeLedger() async throws {
        let fixture = try fixture()
        var event = try XCTUnwrap(fixture.frames[7]["event"] as? [String: Any])
        var block = try XCTUnwrap(event["content_block"] as? [String: Any])
        block["name"] = "mcp__fusion__unoffered_tool"; event["content_block"] = block
        fixture.frames[7]["event"] = event
        var message = try XCTUnwrap(fixture.frames[9]["message"] as? [String: Any])
        var content = try XCTUnwrap((message["content"] as? [[String: Any]])?.first)
        content["name"] = "mcp__fusion__unoffered_tool"; message["content"] = [content]
        fixture.frames[9]["message"] = message
        var metadata = try XCTUnwrap((fixture.frames[9]["tool_use_meta"] as? [[String: Any]])?.first)
        metadata["tool_name"] = "unoffered_tool"; fixture.frames[9]["tool_use_meta"] = [metadata]
        var request = try XCTUnwrap(fixture.frames[10]["request"] as? [String: Any])
        var rpc = try XCTUnwrap(request["message"] as? [String: Any])
        var params = try XCTUnwrap(rpc["params"] as? [String: Any])
        params["name"] = "unoffered_tool"; rpc["params"] = params
        request["message"] = rpc; fixture.frames[10]["request"] = request
        try await fixture.replay(until: fixture.frames.count)
        XCTAssertEqual(fixture.nativeCalls, 0)
        XCTAssertTrue(fixture.publishedReplies.isEmpty)
        XCTAssertTrue(fixture.session.readyToCloseInput)
    }

    func test75LInvalidOfferedArgumentsRefuseOnlyTheCallAndFinishStreamedAnswer() async throws {
        for invalidSource in ["all", "stream", "mirror", "callback"] {
            let fixture = try fixture()
            if invalidSource == "all" || invalidSource == "stream" {
                var event = try XCTUnwrap(fixture.frames[8]["event"] as? [String: Any])
                var delta = try XCTUnwrap(event["delta"] as? [String: Any])
                delta["partial_json"] = #"{"path":42}"#
                event["delta"] = delta; fixture.frames[8]["event"] = event
            }
            if invalidSource == "all" || invalidSource == "mirror" {
                var message = try XCTUnwrap(fixture.frames[9]["message"] as? [String: Any])
                var content = try XCTUnwrap((message["content"] as? [[String: Any]])?.first)
                content["input"] = ["path": 42]; message["content"] = [content]
                fixture.frames[9]["message"] = message
            }
            if invalidSource == "all" || invalidSource == "callback" {
                var request = try XCTUnwrap(fixture.frames[10]["request"] as? [String: Any])
                var rpc = try XCTUnwrap(request["message"] as? [String: Any])
                var params = try XCTUnwrap(rpc["params"] as? [String: Any])
                params["arguments"] = ["path": 42]; rpc["params"] = params
                request["message"] = rpc; fixture.frames[10]["request"] = request
            }
            try await fixture.replay(until: fixture.frames.count)
            XCTAssertEqual(fixture.nativeCalls, 0, invalidSource)
            XCTAssertTrue(fixture.publishedReplies.isEmpty, invalidSource)
            XCTAssertEqual(fixture.refusalWrites, 1, invalidSource)
            XCTAssertEqual(fixture.session.terminalCandidate?.text, "Candidate native read completed.")
            XCTAssertTrue(fixture.session.readyToCloseInput)
        }
    }

    func test75LUnknownTopLevelNotificationNeedsNoSessionIdentityOrConsumer() async throws {
        let fixture = try fixture()
        XCTAssertTrue(try fixture.session.receive(data(["type": "future_notification", "session_id": ["future": true]])).isEmpty)
        try await fixture.replay(until: fixture.frames.count)
        XCTAssertTrue(try fixture.session.receive(data(["type": "future_notification", "permission_report": true])).isEmpty)
        XCTAssertTrue(fixture.session.readyToCloseInput)
        XCTAssertEqual(fixture.nativeCalls, 1)
    }

    func test75LInvalidBrowserArgumentsRefuseWithoutNativeDispatch() async throws {
        for arguments: [String: Any] in [["documentId": 42], ["documentId": "synthetic", "ref": "invalid"]] {
            let browser = try NativeBrowserConfiguration(grantID: UUID().uuidString.lowercased(),
                origin: "https://example.invalid", tools: ["browser_click"])
            let fixture = try fixture(browser: browser)
            var event = try XCTUnwrap(fixture.frames[7]["event"] as? [String: Any])
            var block = try XCTUnwrap(event["content_block"] as? [String: Any])
            block["name"] = "mcp__fusion__browser_click"; event["content_block"] = block
            fixture.frames[7]["event"] = event
            event = try XCTUnwrap(fixture.frames[8]["event"] as? [String: Any])
            event["delta"] = ["type": "input_json_delta", "partial_json": String(decoding: try data(arguments), as: UTF8.self)]
            fixture.frames[8]["event"] = event
            var message = try XCTUnwrap(fixture.frames[9]["message"] as? [String: Any])
            var content = try XCTUnwrap((message["content"] as? [[String: Any]])?.first)
            content["name"] = "mcp__fusion__browser_click"; content["input"] = arguments
            message["content"] = [content]; fixture.frames[9]["message"] = message
            var metadata = try XCTUnwrap((fixture.frames[9]["tool_use_meta"] as? [[String: Any]])?.first)
            metadata["tool_name"] = "browser_click"; fixture.frames[9]["tool_use_meta"] = [metadata]
            var request = try XCTUnwrap(fixture.frames[10]["request"] as? [String: Any])
            var rpc = try XCTUnwrap(request["message"] as? [String: Any])
            var params = try XCTUnwrap(rpc["params"] as? [String: Any])
            params["name"] = "browser_click"; params["arguments"] = arguments
            rpc["params"] = params; request["message"] = rpc; fixture.frames[10]["request"] = request
            try await fixture.replay(until: fixture.frames.count)
            XCTAssertEqual(fixture.nativeCalls, 0)
            XCTAssertEqual(fixture.refusalWrites, 1)
            XCTAssertTrue(fixture.session.readyToCloseInput)
        }
    }

    func test75LSuccessfulMixedFinalMessageWaitsForItsNativePublication() async throws {
        let fixture = try fixture(holdWrite: true)
        let original = fixture.frames
        let firstMessage = try XCTUnwrap((original[6]["event"] as? [String: Any])?["message"] as? [String: Any])
        let messageID = try XCTUnwrap(firstMessage["id"] as? String)
        var textFrames = Array(original[17...20])
        for index in textFrames.indices {
            textFrames[index]["uuid"] = UUID().uuidString
            if textFrames[index]["type"] as? String == "stream_event" { textFrames[index]["api_message_id"] = messageID }
            else {
                var message = try XCTUnwrap(textFrames[index]["message"] as? [String: Any])
                message["id"] = messageID; textFrames[index]["message"] = message
            }
        }
        var toolFrames = Array(original[7...15])
        for index in toolFrames.indices {
            if var event = toolFrames[index]["event"] as? [String: Any], event["index"] != nil {
                event["index"] = 1; toolFrames[index]["event"] = event
            }
        }
        fixture.frames = Array(original[0...6]) + textFrames + toolFrames + [original[23]]
        try await fixture.replay(until: fixture.frames.count)
        XCTAssertEqual(fixture.session.terminalCandidate?.text, "Candidate native read completed.")
        XCTAssertFalse(fixture.session.readyToCloseInput)
        _ = try fixture.session.publicationSucceeded(XCTUnwrap(fixture.heldWrite))
        XCTAssertTrue(fixture.session.readyToCloseInput)
        XCTAssertEqual(fixture.nativeCalls, 1)
    }

    func test75LKnownPermissionRequestAlwaysReceivesDenial() async throws {
        let fixture = try fixture()
        try await fixture.replay(until: 5)
        let actions = try fixture.session.receive(data([
            "type": "control_request", "request_id": "synthetic-permission",
            "request": ["subtype": "can_use_tool", "tool_name": "readFile", "input": ["path": "sample.txt"]],
        ]))
        guard case .sendControl(_, let reply) = try XCTUnwrap(actions.first) else { return XCTFail("Expected denial") }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: reply.bytes) as? [String: Any])
        let response = try XCTUnwrap(object["response"] as? [String: Any])
        let decision = try XCTUnwrap(response["response"] as? [String: Any])
        XCTAssertEqual(response["request_id"] as? String, "synthetic-permission")
        XCTAssertEqual(decision["behavior"] as? String, "deny")
        XCTAssertEqual(fixture.nativeCalls, 0)
        try await fixture.handle(actions)
        try await fixture.replay(until: fixture.frames.count)
        XCTAssertTrue(fixture.session.readyToCloseInput)
    }

    func test75LInvalidArgumentsCannotHideChangedCallbackIdentity() async throws {
        let fixture = try fixture()
        try await fixture.replay(until: 10)
        var frame = fixture.frames[10]
        var request = try XCTUnwrap(frame["request"] as? [String: Any])
        var message = try XCTUnwrap(request["message"] as? [String: Any])
        var params = try XCTUnwrap(message["params"] as? [String: Any])
        var metadata = try XCTUnwrap(params["_meta"] as? [String: Any])
        metadata["progressToken"] = "foreign-rpc"
        params["arguments"] = ["path": 42]; params["_meta"] = metadata
        message["params"] = params; request["message"] = message; frame["request"] = request
        XCTAssertThrowsError(try fixture.session.receive(data(frame)))
        XCTAssertEqual(fixture.nativeCalls, 0)
        XCTAssertTrue(fixture.session.failed)
    }

    func test75LUnknownApprovalReceivesRefusalAndTurnContinues() async throws {
        let fixture = try fixture()
        try await fixture.replay(until: 5)
        let actions = try fixture.session.receive(data([
            "type": "control_request", "request_id": "synthetic-unknown-approval",
            "request": ["subtype": "future_approval", "tool_name": "dangerous_tool"],
        ]))
        XCTAssertEqual(actions.count, 1)
        guard case .sendControl(_, let reply) = try XCTUnwrap(actions.first) else {
            return XCTFail("Expected a correlated refusal")
        }
        let response = try XCTUnwrap((JSONSerialization.jsonObject(with: reply.bytes) as? [String: Any])?["response"] as? [String: Any])
        XCTAssertEqual(response["request_id"] as? String, "synthetic-unknown-approval")
        XCTAssertEqual(response["subtype"] as? String, "error")
        try await fixture.handle(actions)
        try await fixture.replay(until: fixture.frames.count)
        XCTAssertEqual(fixture.nativeCalls, 1)
        XCTAssertTrue(fixture.session.readyToCloseInput)
    }

    func test75KFamilyAcceptsNewDisplayMessagesAfterWorkspaceHandshake() async throws {
        let fixture = try fixture()
        try await fixture.replay(until: 5)
        let initialize = fixture.frames[4]
        let session = try XCTUnwrap(initialize["session_id"] as? String)
        XCTAssertTrue(try fixture.session.receive(data([
            "type": "system", "subtype": "status", "status": "thinking",
            "session_id": session, "uuid": UUID().uuidString,
            "future_hint": ["style": "minimal"],
        ])).isEmpty)
        XCTAssertTrue(try fixture.session.receive(data([
            "type": "system", "subtype": "display_progress",
            "session_id": session, "uuid": UUID().uuidString,
            "phase": "reading",
        ])).isEmpty)
        try await fixture.replay(until: fixture.frames.count)
        XCTAssertEqual(fixture.nativeCalls, 1)
        XCTAssertTrue(fixture.session.readyToCloseInput)
    }

    func test75KFamilyStillRefusesAnUnknownToolControl() async throws {
        try await test75LUnknownApprovalReceivesRefusalAndTurnContinues()
    }

    func testCapturedCandidateReadRequiresNativeReplyEchoAndLocalWriteSettlement() async throws {
        let fixture = try fixture(holdWrite: true)
        try await fixture.replay(until: fixture.frames.count)
        XCTAssertEqual(fixture.accepted, 1)
        XCTAssertEqual(fixture.nativeCalls, 1)
        XCTAssertEqual(fixture.publishedReplies.count, 1)
        XCTAssertEqual(fixture.text, "Candidate native read completed.")
        XCTAssertEqual(fixture.session.terminalCandidate?.model, "claude-opus-5-5")
        XCTAssertFalse(fixture.session.readyToCloseInput, "Vendor success must not settle the native write")
        _ = try fixture.session.publicationSucceeded(XCTUnwrap(fixture.heldWrite))
        XCTAssertTrue(fixture.session.readyToCloseInput)
        XCTAssertThrowsError(try fixture.session.receive(fixture.bytes(at: 23)))
    }

    func testCandidateAssistantRequestIDAllowsTextMirrorWithoutSettlingPendingNativeWrite() async throws {
        let fixture = try fixture(holdWrite: true)
        try await fixture.replay(until: 19)
        var frame = fixture.frames[19]
        // The live diagnostic established the optional key and string kind,
        // never its value. This is synthetic correlation metadata, not identity.
        frame["request_id"] = "PRIVATE-SYNTHETIC-API-REQUEST"
        var message = try XCTUnwrap(frame["message"] as? [String: Any])
        message["input_transformations"] = [Any]()
        frame["message"] = message
        do {
            try await fixture.handle(fixture.session.receiveForRuntime(data(frame)))
        } catch {
            XCTFail("Documented candidate assistant request_id incorrectly refused: \(NativeClaudeWorkspaceDiagnostic.code(for: error))")
            return
        }
        fixture.index += 1
        try await fixture.replay(until: fixture.frames.count)
        XCTAssertEqual(fixture.accepted, 1)
        XCTAssertEqual(fixture.nativeCalls, 1)
        XCTAssertEqual(fixture.publishedReplies.count, 1)
        XCTAssertEqual(fixture.text, "Candidate native read completed.")
        XCTAssertFalse(fixture.session.readyToCloseInput, "Metadata cannot settle the local native write")
        XCTAssertFalse(String(reflecting: fixture.session.ignoredMetadata).contains("PRIVATE-SYNTHETIC"))
        _ = try fixture.session.publicationSucceeded(XCTUnwrap(fixture.heldWrite))
        XCTAssertTrue(fixture.session.readyToCloseInput)
    }

    func testCandidateAssistantRequestIDIsInertWhileCoreIdentityStillMatches() async throws {
        let fixture = try fixture()
        try await fixture.replay(until: 19)
        let original = fixture.frames[19]
        for value: Any in [NSNull(), true, 42, [Any](), ["PRIVATE": "PRIVATE"]] {
            var session = fixture.session
            XCTAssertNoThrow(try session.receive(data(changing(original, key: "request_id", value: value))))
        }
        reject([changing(original, key: "session_id", value: "foreign-session"),
                changing(original, key: "parent_tool_use_id", value: "foreign-tool")],
               from: fixture.session, original: try fixture.bytes(at: 19))
        for duplicateKey in ["request_id", #"\u0072equest_id"#] {
            var session = fixture.session
            let valid = changing(original, key: "request_id", value: "PRIVATE")
            let duplicate = Data(("{\"" + duplicateKey + "\":\"PRIVATE-DUPLICATE\",").utf8) + (try data(valid)).dropFirst()
            XCTAssertThrowsError(try session.receive(duplicate))
        }
    }

    func testCandidateAssistantRequestIDIsInertAndCountsOnlyAcrossMirrorKinds() async throws {
        let cases = [("claude_2_1_301_workspace_read.ndjson", 9, 1, "Candidate native read completed."),
                     ("claude_2_1_301_workspace_read.ndjson", 19, 1, "Candidate native read completed."),
                     ("claude_2_1_301_workspace_thinking.ndjson", 11, 0, "Thinking block completed.")]
        for (file, index, calls, answer) in cases {
            let fixture = try fixture(file: file)
            try await fixture.replay(until: index)
            let frame = changing(fixture.frames[index], key: "request_id", value: "PRIVATE-SYNTHETIC-API-REQUEST")
            try await fixture.handle(fixture.session.receiveForRuntime(data(frame)))
            XCTAssertGreaterThanOrEqual(fixture.session.ignoredMetadata.frameCount, 1)
            XCTAssertFalse(String(reflecting: fixture.session.ignoredMetadata).contains("PRIVATE-SYNTHETIC"))
            fixture.index += 1
            try await fixture.replay(until: fixture.frames.count)
            XCTAssertEqual(fixture.accepted, 1)
            XCTAssertEqual(fixture.nativeCalls, calls)
            XCTAssertEqual(fixture.text, answer)
            XCTAssertTrue(fixture.session.readyToCloseInput)
        }
    }

    func testUnknownMessageMetadataAtAllFourSitesAllowsNormalToolContinuation() async throws {
        let values: [(String, Any)] = [("input_transformations", []), ("future_object", ["PRIVATE-VALUE": "PRIVATE-CREDENTIAL"]),
                                      ("future_number", 314159), ("future_string", "PRIVATE-TEXT")]
        for site in 0..<4 {
            for (name, value) in values {
                let fixture = try fixture()
                let index = [6, 12, 12, 9][site]
                try await fixture.replay(until: index)
                var frame = fixture.frames[index]
                if site == 3 {
                    var message = try XCTUnwrap(frame["message"] as? [String: Any])
                    message[name] = value
                    frame["message"] = message
                } else {
                    var event = try XCTUnwrap(frame["event"] as? [String: Any])
                    if site == 1 { event[name] = value }
                    else {
                        let key = site == 0 ? "message" : "delta"
                        var metadata = try XCTUnwrap(event[key] as? [String: Any])
                        metadata[name] = value
                        event[key] = metadata
                    }
                    frame["event"] = event
                }
                try await fixture.handle(fixture.session.receiveForRuntime(data(frame)))
                XCTAssertGreaterThanOrEqual(fixture.session.ignoredMetadata.frameCount, 1)
                let summary = String(reflecting: fixture.session.ignoredMetadata)
                for privateValue in ["PRIVATE-VALUE", "PRIVATE-CREDENTIAL", "314159", "PRIVATE-TEXT"] {
                    XCTAssertFalse(summary.contains(privateValue))
                }
                fixture.index += 1
                try await fixture.replay(until: fixture.frames.count)
                XCTAssertEqual(fixture.nativeCalls, 1)
                XCTAssertEqual(fixture.publishedReplies.count, 1)
                XCTAssertEqual(fixture.text, "Candidate native read completed.")
                XCTAssertTrue(fixture.session.readyToCloseInput)
            }
        }
    }

    func testUnexpectedMessageStartMetadataDoesNotGrantNativeAuthority() async throws {
        let fixture = try fixture()
        try await fixture.replay(until: 6)
        var frame = fixture.frames[6]
        var event = try XCTUnwrap(frame["event"] as? [String: Any])
        var message = try XCTUnwrap(event["message"] as? [String: Any])
        message["diagnostics"] = ["PRIVATE-VALUE", "PRIVATE-REPLY"]
        event["message"] = message; frame["event"] = event
        try await fixture.handle(fixture.session.receiveForRuntime(data(frame)))
        XCTAssertEqual(fixture.nativeCalls, 0)
        fixture.index += 1
        try await fixture.replay(until: fixture.frames.count)
        XCTAssertEqual(fixture.nativeCalls, 1)
        XCTAssertTrue(fixture.session.readyToCloseInput)
    }

    func testMetadataToleranceDoesNotRelaxContentToolsEventsOrCoreIdentity() async throws {
        let cases: [(Int, [String], String, Any?)] = [
            (6, ["event", "message"], "id", nil),
            (6, ["event", "message"], "content", [["type": "text", "text": "PRIVATE"]]),
            (7, ["event", "content_block", "input"], "future", [:]),
            (9, ["message"], "id", "foreign-message"),
            (9, ["message"], "role", "user"),
        ]
        for (index, path, key, value) in cases {
            let fixture = try fixture()
            try await fixture.replay(until: index)
            func edit(_ object: [String: Any], _ path: ArraySlice<String>) throws -> [String: Any] {
                var object = object
                if let first = path.first { object[first] = try edit(XCTUnwrap(object[first] as? [String: Any]), path.dropFirst()) }
                else { object[key] = value }
                return object
            }
            reject([try edit(fixture.frames[index], path[...])], from: fixture.session, original: try fixture.bytes(at: index))
        }
        let fixture = try fixture()
        try await fixture.replay(until: 9)
        var frame = fixture.frames[9]
        var message = try XCTUnwrap(frame["message"] as? [String: Any])
        var content = try XCTUnwrap((message["content"] as? [[String: Any]])?.first)
        for inputOnly in [true] {
            if inputOnly {
                var input = try XCTUnwrap(content["input"] as? [String: Any])
                input["future"] = "PRIVATE"
                content["input"] = input
            } else { content["future"] = "PRIVATE" }
            message["content"] = [content]; frame["message"] = message
            XCTAssertTrue(try fixture.session.receive(data(frame)).isEmpty)
            XCTAssertEqual(fixture.nativeCalls, 0)
            content.removeValue(forKey: "future")
        }
    }

    func testIgnoredMetadataNumbersNeverEnterFoundationSemanticDecoding() async throws {
        let fixture = try fixture()
        try await fixture.replay(until: 6)
        let original = String(decoding: try fixture.bytes(at: 6), as: UTF8.self)
        let wire = original.replacingOccurrences(of: "\"message\":{", with: "\"message\":{\"future_number\":1e999,")
        XCTAssertNotEqual(original, wire)
        try await fixture.handle(fixture.session.receive(Data(wire.utf8)))
        XCTAssertGreaterThanOrEqual(fixture.session.ignoredMetadata.frameCount, 1)
        fixture.index += 1
        try await fixture.replay(until: fixture.frames.count)
        XCTAssertTrue(fixture.session.readyToCloseInput)
        XCTAssertEqual(fixture.nativeCalls, 1)
    }

    func testCountsIncludeIgnoredMetadataFromBothDeltaObjects() async throws {
        let fixture = try fixture()
        try await fixture.replay(until: 12)
        var frame = fixture.frames[12]
        var event = try XCTUnwrap(frame["event"] as? [String: Any])
        var delta = try XCTUnwrap(event["delta"] as? [String: Any])
        for index in 0..<12 {
            event["event_\(index)"] = "PRIVATE EVENT"
            delta["delta_\(index)"] = "PRIVATE DELTA"
        }
        event["delta"] = delta; frame["event"] = event
        try await fixture.handle(fixture.session.receive(data(frame)))
        XCTAssertEqual(fixture.session.ignoredMetadata.frameCount, 30)
        fixture.index += 1
        try await fixture.replay(until: fixture.frames.count)
        XCTAssertTrue(fixture.session.readyToCloseInput)
        XCTAssertEqual(fixture.nativeCalls, 1)
    }

    func testFamilySystemMetadataIgnoresLabelsAndPreservesAuthority() async throws {
        let fixture = try fixture()
        try await fixture.replay(until: 4)
        let original = fixture.frames[4]
        for key in NativeClaudeProtocolProfile.candidateSystemMetadataKeys + ["cwd", "fast_mode_state"] {
            for value: Any? in [nil, NSNull(), "future", ["future": true]] {
                var session = fixture.session
                XCTAssertNoThrow(try session.receive(data(changing(original, key: key, value: value))))
                XCTAssertTrue(session.handshakeAccepted)
            }
        }
        reject([changing(original, key: "permissionMode", value: "bypassPermissions"),
                changing(original, key: "tools", value: ["mcp__fusion__unoffered_tool"]),
                changing(original, key: "claude_code_version", value: "2.1.133")],
               from: fixture.session, original: try fixture.bytes(at: 4))
    }

    func testFamilyStreamRequiresMessageIdentityAndIgnoresDisplayHints() async throws {
        for index in [6, 7, 8, 11, 12, 13, 16, 17, 18, 20, 21, 22] {
            let fixture = try fixture()
            try await fixture.replay(until: index)
            let original = fixture.frames[index]
            let variants = [changing(original, key: "api_message_id", value: "foreign"),
                            changing(original, key: "api_message_id", value: nil),
                            changing(original, key: "api_message_id", value: 1)]
            reject(variants, from: fixture.session, original: try fixture.bytes(at: index))
            var tolerant = fixture.session
            var display = original
            display["thinking_display"] = "operator_style"
            display["future_hint"] = true
            if index == 6 || index == 16 { display.removeValue(forKey: "ttft_ms") }
            XCTAssertNoThrow(try tolerant.receive(data(display)))
        }
        // Swift's canonical-equivalence comparison must not join distinct wire IDs.
        let fixture = try fixture()
        try await fixture.replay(until: 6)
        var frame = fixture.frames[6]
        var event = try XCTUnwrap(frame["event"] as? [String: Any])
        var message = try XCTUnwrap(event["message"] as? [String: Any])
        message["id"] = "msg-é"; event["message"] = message; frame["event"] = event
        frame["api_message_id"] = "msg-e\u{301}"
        reject([frame], from: fixture.session, original: try fixture.bytes(at: 6))
    }

    func testCandidateToolMirrorMetadataCannotChangeIdentityOrArguments() async throws {
        let fixture = try fixture()
        try await fixture.replay(until: 9)
        let original = fixture.frames[9]
        let meta = try XCTUnwrap((original["tool_use_meta"] as? [[String: Any]])?.first)
        var variants = [changing(original, key: "tool_use_meta", value: nil),
                        changing(original, key: "tool_use_meta", value: [] as [Any]),
                        changing(original, key: "tool_use_meta", value: [meta, meta])]
        for key in ["id", "tool_name"] {
            for value: Any? in [nil, NSNull(), "foreign"] {
                variants.append(changing(original, key: "tool_use_meta", value: [changing(meta, key: key, value: value)]))
            }
        }
        for (name, label) in [("listDirectory", "ListDirectory"), ("readFileRange", "ReadFileRange"),
                              ("searchFiles", "SearchFiles"), ("createFile", "CreateFile"), ("replaceFile", "ReplaceFile"),
                              ("editFile", "EditFile"), ("createDirectory", "CreateDirectory"), ("movePath", "MovePath"),
                              ("runCommand", "RunCommand"), ("writeFile", "WriteFile")] {
            var crossed = meta
            crossed["tool_name"] = name; crossed["display_name"] = label
            variants.append(changing(original, key: "tool_use_meta", value: [crossed]))
        }
        var display = fixture.session
        let displayMeta = changing(meta, key: "display_name", value: NSNull())
        XCTAssertTrue(try display.receive(data(changing(original, key: "tool_use_meta", value: [displayMeta]))).isEmpty)
        var badArguments = original
        var message = try XCTUnwrap(original["message"] as? [String: Any])
        var content = try XCTUnwrap((message["content"] as? [[String: Any]])?.first)
        content["input"] = ["path": "different.txt"]; message["content"] = [content]; badArguments["message"] = message
        reject(variants, from: fixture.session, original: try fixture.bytes(at: 9))
        // The mirror precedes the completed argument stream in this capture.
        // Its mismatch must prevent reservation at the next corroborating fact.
        var mismatched = fixture.session
        XCTAssertTrue(try mismatched.receive(data(badArguments)).isEmpty)
        XCTAssertNoThrow(try mismatched.receive(fixture.bytes(at: 10)))
        XCTAssertThrowsError(try mismatched.receive(fixture.bytes(at: 11)))
        XCTAssertTrue(mismatched.failed)
        var duplicate = fixture.session
        let duplicateJSON = Data(#"{"tool_use_meta":[],"#.utf8) + (try fixture.bytes(at: 9)).dropFirst()
        XCTAssertThrowsError(try duplicate.receive(duplicateJSON))
        XCTAssertTrue(duplicate.failed)
        XCTAssertEqual(fixture.nativeCalls, 0)
    }

    func testCandidateMutationAndCommandLabelsCannotExpandReadCatalog() async throws {
        for name in NativeSubscriptionToolCatalog.mutationNames + NativeSubscriptionToolCatalog.commandNames {
            let fixture = try fixture()
            try await fixture.replay(until: 7)
            var frame = fixture.frames[7]
            var event = try XCTUnwrap(frame["event"] as? [String: Any])
            var block = try XCTUnwrap(event["content_block"] as? [String: Any])
            block["name"] = "mcp__fusion__" + name
            event["content_block"] = block; frame["event"] = event
            XCTAssertNoThrow(try fixture.session.receive(data(frame)))
            XCTAssertEqual(fixture.nativeCalls, 0)
            XCTAssertTrue(fixture.publishedReplies.isEmpty)
        }
    }

    func testCandidateTextMirrorStillRequiresExactBytesAndNoToolMetadata() async throws {
        let fixture = try fixture()
        try await fixture.replay(until: 19)
        let original = fixture.frames[19]
        var changed = original
        var message = try XCTUnwrap(original["message"] as? [String: Any])
        message["content"] = [["type": "text", "text": "Changed answer"]]; changed["message"] = message
        reject([changed],
               from: fixture.session, original: try fixture.bytes(at: 19))
    }

    func testCandidatePermissionMetadataCannotAuthorizeMissingNativeReplyOrChangeEcho() async throws {
        let noNative = try fixture(prepareReply: false)
        try await noNative.replay(until: 14)
        XCTAssertThrowsError(try noNative.session.receive(noNative.bytes(at: 14)))
        XCTAssertEqual(noNative.nativeCalls, 0)
        let fixture = try fixture()
        try await fixture.replay(until: 14)
        let original = fixture.frames[14]
        for value: Any? in [nil, NSNull(), [Any](), ["permission_decision": "future"]] {
            var session = fixture.session
            XCTAssertNoThrow(try session.receive(data(changing(original, key: "tool_result_meta", value: value))))
        }
        reject([changing(original, key: "tool_use_result", value: [["type": "text", "text": "Changed receipt"]])],
               from: fixture.session, original: try fixture.bytes(at: 14))
        XCTAssertEqual(fixture.nativeCalls, 1)
    }

    func testFamilyResultIgnoresTelemetryAndPreservesStreamedAnswer() async throws {
        let fixture = try fixture()
        try await fixture.replay(until: 23)
        let original = fixture.frames[23]
        for key in NativeClaudeProtocolProfile.candidateResultMetadataKeys + ["fast_mode_state", "result", "modelUsage", "permission_denials", "terminal_reason", "api_error_status"] {
            for value: Any? in [nil, NSNull(), true, "future", ["future": 1]] {
                var session = fixture.session
                XCTAssertNoThrow(try session.receive(data(changing(original, key: key, value: value))))
                XCTAssertEqual(session.terminalCandidate?.text, fixture.text)
                XCTAssertTrue(session.readyToCloseInput)
            }
        }
    }

    func testCandidateMetadataIsRejectedByPinnedProfileAndStillChargedToBudget() throws {
        let frames = try capturedFrames()
        let config = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: NativeSubscriptionToolCatalog.readNames)
        let catalog = try NativeSubscriptionToolCatalog(configuration: config)
        var pinned = try NativeClaudeWorkspaceSession(runID: UUID(), initializeID: .init("candidate-fixture-initialize"), selectedModel: "opus", catalog: catalog)
        XCTAssertThrowsError(try pinned.receive(data(frames[4])))
        var limited = try NativeClaudeWorkspaceSession(runID: UUID(), initializeID: .init("candidate-fixture-initialize"), selectedModel: "opus", catalog: catalog,
            limits: .init(maximumFrameBytesIncludingLF: 4_194_304, maximumCalls: 24, maximumArgumentBytesPerSource: 8_388_608,
                          maximumOtherOutputBytes: try data(frames[4]).count - 1), protocolProfile: .candidate2_1_301)
        XCTAssertThrowsError(try limited.receive(data(frames[4]))) { XCTAssertEqual($0 as? NativeSubscriptionToolError, .limit) }
        XCTAssertTrue(limited.failed)
    }

    func testCapturedCandidateThinkingKeepsReasoningOutOfAnswerAndToolAuthority() async throws {
        let fixture = try fixture(file: "claude_2_1_301_workspace_thinking.ndjson")
        try await fixture.replay(until: fixture.frames.count)
        XCTAssertEqual(fixture.accepted, 1)
        XCTAssertEqual(fixture.nativeCalls, 0)
        XCTAssertTrue(fixture.publishedReplies.isEmpty)
        XCTAssertEqual(fixture.text, "Thinking block completed.")
        XCTAssertEqual(fixture.session.terminalCandidate?.text, fixture.text)
        XCTAssertTrue(fixture.session.readyToCloseInput)
    }

    func testFamilyThinkingDisplayMayChangeOutsideReasoningDeltas() async throws {
        for index in [6, 7, 12, 13, 14, 16, 17, 18] {
            let fixture = try fixture(file: "claude_2_1_301_workspace_thinking.ndjson")
            try await fixture.replay(until: index)
            for value: Any? in [nil, "future_style", NSNull()] {
                var session = fixture.session
                let frame = changing(fixture.frames[index], key: "thinking_display", value: value)
                XCTAssertNoThrow(try session.receive(data(frame)))
            }
        }
    }

    func testCandidateThinkingDeltasWithoutMessageIdentityMatchOpenThinkingBlock() async throws {
        let fixture = try fixture(file: "claude_2_1_301_workspace_thinking.ndjson")
        try await fixture.replay(until: 9)
        for index in [9, 10] {
            var delta = changing(fixture.frames[index], key: "api_message_id", value: nil)
            delta["thinking_display"] = "future_style"
            XCTAssertTrue(try fixture.session.receive(data(delta)).isEmpty)
            fixture.index += 1
        }
        // The full assistant mirror still has to match both accumulated fields.
        try await fixture.replay(until: fixture.frames.count)
        XCTAssertEqual(fixture.session.terminalCandidate?.text, "Thinking block completed.")
        XCTAssertTrue(fixture.session.readyToCloseInput)
    }

    func testCandidateThinkingTelemetryIsBoundedInertAndCannotBeReplayed() async throws {
        let fixture = try fixture(file: "claude_2_1_301_workspace_thinking.ndjson")
        try await fixture.replay(until: 8)
        let original = fixture.frames[8]
        reject([changing(original, key: "session_id", value: "foreign")],
               from: fixture.session, original: try fixture.bytes(at: 8))
        for value: Any? in [nil, true, "future", -1, 1.5, NSNull()] {
            var session = fixture.session
            XCTAssertTrue(try session.receive(data(changing(original, key: "estimated_tokens", value: value))).isEmpty)
        }
        XCTAssertTrue(try fixture.session.receive(fixture.bytes(at: 8)).isEmpty)
        XCTAssertThrowsError(try fixture.session.receive(fixture.bytes(at: 8)))
        XCTAssertTrue(fixture.session.failed)
        XCTAssertEqual(fixture.nativeCalls, 0)
        XCTAssertEqual(fixture.text, "")
    }

    func testFamilyThinkingTelemetryIsInertBetweenMessageBlocks() async throws {
        for index in [6, 7, 11, 12, 13, 14, 16, 19] {
            let fixture = try fixture(file: "claude_2_1_301_workspace_thinking.ndjson")
            try await fixture.replay(until: index)
            let telemetry = changing(fixture.frames[8], key: "uuid", value: UUID().uuidString)
            XCTAssertTrue(try fixture.session.receive(data(telemetry)).isEmpty)
            try await fixture.replay(until: fixture.frames.count)
            XCTAssertTrue(fixture.session.readyToCloseInput)
        }
    }

    func testCandidateThinkingMirrorKeepsExactBytesAndBoundedMetadata() async throws {
        let fixture = try fixture(file: "claude_2_1_301_workspace_thinking.ndjson")
        try await fixture.replay(until: 11)
        let original = fixture.frames[11]
        var variants = [changing(original, key: "session_id", value: "foreign")]
        for value: Any? in [nil, true, "future", -1, 1.5, NSNull()] {
            var session = fixture.session
            let frame = changing(original, key: "thinking_duration_ms", value: value)
            XCTAssertTrue(try session.receive(data(frame)).isEmpty)
        }
        let message = try XCTUnwrap(original["message"] as? [String: Any])
        let content = try XCTUnwrap((message["content"] as? [[String: Any]])?.first)
        for (key, value) in [("thinking", "different"), ("signature", "different"), ("signature", "")] {
            variants.append(changing(original, key: "message", value:
                changing(message, key: "content", value: [changing(content, key: key, value: value)])))
        }
        reject(variants, from: fixture.session, original: try fixture.bytes(at: 11))
        for index in [9, 19] {
            let read = try self.fixture()
            try await read.replay(until: index)
            for key in ["thinking_duration_ms", "thinking_display"] {
                var session = read.session
                XCTAssertNoThrow(try session.receive(data(changing(read.frames[index], key: key, value: "future"))))
            }
        }
    }

    private func reject(_ variants: [[String: Any]], from originalSession: NativeClaudeWorkspaceSession, original: Data,
                        file: StaticString = #filePath, line: UInt = #line) {
        for variant in variants {
            var session = originalSession
            XCTAssertThrowsError(try session.receive(data(variant)), file: file, line: line)
            XCTAssertTrue(session.failed, file: file, line: line)
            XCTAssertFalse(session.readyToCloseInput, file: file, line: line)
            XCTAssertThrowsError(try session.receive(original), file: file, line: line)
        }
    }
    private func changing(_ object: [String: Any], key: String, value: Any?) -> [String: Any] {
        var copy = object; copy[key] = value; return copy
    }
    private func data(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) }
    private func capturedFrames(file: String = "claude_2_1_301_workspace_read.ndjson") throws -> [[String: Any]] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/" + file)
        return try Data(contentsOf: url).split(separator: 10).map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
        }
    }
    private func fixture(holdWrite: Bool = false, prepareReply: Bool = true,
                         browser: NativeBrowserConfiguration? = nil, file: String = "claude_2_1_301_workspace_read.ndjson") throws -> Replay {
        let root = URL(fileURLWithPath: "/private/tmp/FusionCandidateMetadata-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data("needle in the pinned compatibility fixture\nsecond line\n".utf8).write(to: root.appendingPathComponent("sample.txt"))
        let host = try NativeAgentWorkspaceHost(rootURL: root)
        addTeardownBlock { await host.revoke(); try FileManager.default.removeItem(at: root) }
        return try Replay(frames: capturedFrames(file: file), host: host, holdWrite: holdWrite, prepareReply: prepareReply, browser: browser)
    }

    @MainActor
    private final class Replay {
        var frames: [[String: Any]]
        let configuration: NativeWorkspaceConfiguration
        let binding: NativeWorkspaceRunBinding
        let holdWrite: Bool
        let prepareReply: Bool
        var session: NativeClaudeWorkspaceSession
        var index = 0
        var accepted = 0
        var nativeCalls = 0
        var text = ""
        var publishedReplies: [Data] = []
        var refusalWrites = 0
        var heldWrite: NativeClaudeWorkspaceCallLedger.WriteToken?
        init(frames: [[String: Any]], host: NativeAgentWorkspaceHost, holdWrite: Bool, prepareReply: Bool,
             browser: NativeBrowserConfiguration? = nil) throws {
            self.frames = frames; self.holdWrite = holdWrite; self.prepareReply = prepareReply
            configuration = try .init(grantID: host.grantID, tools: NativeSubscriptionToolCatalog.readNames)
            binding = try .init(configuration: configuration) { call, _ in await host.execute(call) }
            session = try .init(runID: UUID(), initializeID: .init("candidate-fixture-initialize"), selectedModel: "opus",
                catalog: .init(configuration: configuration, browser: browser), protocolProfile: .candidate2_1_301)
            if let browser {
                self.frames[4]["tools"] = (self.frames[4]["tools"] as? [String] ?? []) + browser.tools.map { "mcp__fusion__" + $0 }
            }
        }
        func bytes(at index: Int) throws -> Data { try JSONSerialization.data(withJSONObject: frames[index], options: [.sortedKeys]) }
        func replay(until end: Int) async throws {
            while index < end {
                let actions = try session.receive(bytes(at: index)); index += 1
                try await handle(actions)
            }
        }
        func handle(_ actions: [NativeClaudeWorkspaceSession.Action]) async throws {
            for action in actions {
                switch action {
                case .sendControl(let token, let reply):
                    if let object = try JSONSerialization.jsonObject(with: reply.bytes) as? [String: Any],
                       let response = object["response"] as? [String: Any],
                       let payload = response["response"] as? [String: Any],
                       let rpc = payload["mcp_response"] as? [String: Any],
                       let result = rpc["result"] as? [String: Any], result["isError"] as? Bool == true { refusalWrites += 1 }
                    try session.setupWriteBegan(token)
                    try await handle(session.setupWriteSucceeded(token))
                case .sendUserInput(let token):
                    try session.setupWriteBegan(token)
                    try await handle(session.setupWriteSucceeded(token))
                case .accepted: accepted += 1
                case .textDelta(let value): text += value
                case .nativeCall(let reservation):
                    guard prepareReply else { continue }
                    XCTAssertEqual(reservation.call.nativeToolName, "readFile")
                    try session.nativeStarted(reservation)
                    let arguments = try JSONDecoder().decode(NativeWorkspaceToolArguments.self, from: reservation.call.argumentsJSON)
                    let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: configuration.grantId,
                        toolName: reservation.call.nativeToolName, arguments: arguments)
                    let result = await binding.handler(call, .unmanaged)
                    nativeCalls += 1
                    XCTAssertTrue(result.success)
                    let projection = try NativeSubscriptionToolProjection.make(call: call, result: result,
                        configuration: configuration, expectedPublicationFence: binding.publicationFence, strategy: .claudeWholeFileBlocks)
                    let reply = try NativeSubscriptionPreparedReply.encode(identity: reservation.call.identity, projection: projection)
                    try session.prepared(reply, for: reservation)
                    let admission = NativeSubscriptionPublicationAdmission(cancellation:
                        .init(fence: binding.publicationFence, deadline: .now.advanced(by: .seconds(20))))
                    let write = try session.publicationBegan(reservation, admission: admission)
                    // Exercise the real publication linearization. The pure parser
                    // fixture's owned sink stands in for a successful synchronous
                    // pipe write; holdWrite delays only its owner callback.
                    try admission.perform { publishedReplies.append(reply.bytes) }
                    XCTAssertTrue(admission.wasUsed)
                    if holdWrite { heldWrite = write } else { try await handle(session.publicationSucceeded(write)) }
                case .terminalCandidate: break
                }
            }
        }
    }
}
