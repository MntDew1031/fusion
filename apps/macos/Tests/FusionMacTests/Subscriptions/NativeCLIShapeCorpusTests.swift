import CoreFoundation
import Foundation
import XCTest
@testable import FusionMac

/// Structural vendor evidence only. Synthetic payloads and identities are made during replay.
final class NativeCLIShapeCorpusTests: XCTestCase {
    private let sessionID = "E57E01A0-A645-44B5-959A-590706CDA613"

    func testMaintainedClaudeWorkspaceFixturesMatchSanitizedVersionShapes() throws {
        for (version, artifact, fixture, expectsTool) in [
            ("2.1.301", "workspace", "claude_2_1_301_workspace_thinking.ndjson", false),
            ("2.1.301", "tool-turn", "claude_2_1_301_workspace_read.ndjson", true),
            ("2.1.318", "workspace", "claude_2_1_318_fake_haiku_list_read.ndjson", true)
        ] {
            let corpus = try object("claude/\(version)/\(artifact).json")
            let expected = try XCTUnwrap(corpus["frames"] as? [[String: Any]])
            let source = try String(contentsOf: fixtureURL(fixture), encoding: .utf8)
            var actual = [[String: Any]]()
            var seen = Set<String>()
            for line in source.split(separator: "\n") {
                guard let frame = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let type = frame["type"] as? String else { continue }
                let event = frame["event"] as? [String: Any]
                let delta = event?["delta"] as? [String: Any]
                let eventType = event?["type"] as? String
                let deltaType = delta?["type"] as? String
                let identity = [type, eventType ?? "", deltaType ?? ""].joined(separator: "/")
                guard seen.insert(identity).inserted else { continue }
                var shape: [String: Any] = ["type": type, "top_keys": frame.keys.sorted(),
                                            "top_kinds": frame.mapValues(jsonKind)]
                if let eventType, let event {
                    shape["event_type"] = eventType
                    shape["event_keys"] = event.keys.sorted()
                    shape["event_kinds"] = event.mapValues(jsonKind)
                }
                if let deltaType, let delta {
                    shape["delta_type"] = deltaType
                    shape["delta_keys"] = delta.keys.sorted()
                    shape["delta_kinds"] = delta.mapValues(jsonKind)
                }
                actual.append(shape)
            }
            guard actual.count == expected.count else {
                return XCTFail("\(version) shape count changed: \(actual.count) vs \(expected.count)")
            }
            for (index, shape) in actual.enumerated() {
                let saved = expected[index]
                XCTAssertEqual(shape["type"] as? String, saved["type"] as? String, version)
                for key in ["top_keys", "event_keys", "delta_keys"] {
                    XCTAssertEqual(shape[key] as? [String], saved[key] as? [String], "\(version) \(index) \(key)")
                }
                for key in ["top_kinds", "event_kinds", "delta_kinds"] {
                    XCTAssertEqual(shape[key] as? [String: String], saved[key] as? [String: String], "\(version) \(index) \(key)")
                }
                XCTAssertEqual(shape["event_type"] as? String, saved["event_type"] as? String, version)
                XCTAssertEqual(shape["delta_type"] as? String, saved["delta_type"] as? String, version)
            }
            XCTAssertEqual(actual.contains { $0["delta_type"] as? String == "input_json_delta" }, expectsTool, version)
            XCTAssertTrue(actual.contains { $0["delta_type"] as? String == "text_delta" }, version)
            XCTAssertTrue(actual.contains { $0["type"] as? String == "result" }, version)
        }
    }

    func testLiveClaude318ThinkingShapeReplaysWithoutMessageIDOrVisibleText() throws {
        let corpus = try object("claude/2.1.318/live-thinking.json")
        let shape = try XCTUnwrap((corpus["frames"] as? [[String: Any]])?.only)
        XCTAssertEqual(shape["top_keys"] as? [String],
                       ["event", "parent_tool_use_id", "session_id", "thinking_display", "type", "uuid"])
        XCTAssertEqual(shape["event_keys"] as? [String], ["delta", "index", "type"])
        XCTAssertEqual(shape["delta_keys"] as? [String], ["thinking", "type"])
        XCTAssertEqual(shape["type"] as? String, "stream_event")
        XCTAssertEqual(shape["event_type"] as? String, "content_block_delta")
        XCTAssertEqual(shape["delta_type"] as? String, "thinking_delta")

        let frame = try liveThinkingFrame(shape)
        XCTAssertEqual(Set(frame.keys), Set(shape["top_keys"] as? [String] ?? []))
        XCTAssertNil(frame["api_message_id"])
        var parser = try preparedTextParser()
        guard case .none = try parser.consume(json(frame)) else { return XCTFail("Thinking cannot become visible text") }
        XCTAssertNil(parser.result)

        for key in ["parent_tool_use_id", "session_id", "uuid"] {
            var changed = frame
            changed.removeValue(forKey: key)
            var rejected = try preparedTextParser()
            XCTAssertThrowsError(try rejected.consume(json(changed)), "Missing \(key) must not acquire stream authority")
        }
        var foreign = frame
        foreign["session_id"] = UUID().uuidString
        var rejected = try preparedTextParser()
        XCTAssertThrowsError(try rejected.consume(json(foreign)))
        var malformed = frame
        var event = try XCTUnwrap(malformed["event"] as? [String: Any])
        event.removeValue(forKey: "index")
        malformed["event"] = event
        rejected = try preparedTextParser()
        XCTAssertThrowsError(try rejected.consume(json(malformed)))
    }

    func testPublicCodex174CatalogShapeReplaysThroughProductionDecoder() throws {
        let shape = try object("codex/0.174.0/catalog.json")
        let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: NativeCodex174CatalogFixture.data) as? [String: Any])
        let model = try XCTUnwrap((catalog["data"] as? [[String: Any]])?.first)
        let effort = try XCTUnwrap((model["supportedReasoningEfforts"] as? [[String: Any]])?.first)
        let tier = try XCTUnwrap((model["serviceTiers"] as? [[String: Any]])?.first)
        XCTAssertEqual(shape["root_keys"] as? [String], catalog.keys.sorted())
        XCTAssertEqual(shape["model_keys"] as? [String], model.keys.sorted())
        XCTAssertEqual(shape["effort_keys"] as? [String], effort.keys.sorted())
        XCTAssertEqual(shape["tier_keys"] as? [String], tier.keys.sorted())
        XCTAssertEqual(try NativeCodexModel.parse(NativeCodex174CatalogFixture.data).count, 14)
    }

    func testMaintainedClaude301ErrorFixtureMatchesSanitizedShape() throws {
        let shape = try object("claude/2.1.301/error.json")
        let source = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf:
            fixtureURL("claude_2_1_301_server_error.json"))) as? [String: Any])
        let message = try XCTUnwrap(source["message"] as? [String: Any])
        let usage = try XCTUnwrap(message["usage"] as? [String: Any])
        let content = try XCTUnwrap((message["content"] as? [[String: Any]])?.first)
        XCTAssertEqual(shape["type"] as? String, source["type"] as? String)
        XCTAssertEqual(shape["top_keys"] as? [String], source.keys.sorted())
        XCTAssertEqual(shape["message_keys"] as? [String], message.keys.sorted())
        XCTAssertEqual(shape["usage_keys"] as? [String], usage.keys.sorted())
        XCTAssertEqual(shape["content_keys"] as? [String], content.keys.sorted())
    }

    private func preparedTextParser() throws -> NativeClaudeTextResponse {
        var parser = NativeClaudeTextResponse(requestID: "request", model: "sonnet",
                                              protocolProfile: .candidate2_1_318)
        let ack: [String: Any] = ["type": "control_response", "response": [
            "subtype": "success", "request_id": "request",
            "response": ["commands": [], "models": [["value": "sonnet"]], "claude_code_version": "2.1.318"],
            "pending_permission_requests": [], "pending_user_dialog_requests": [], "pending_elicitation_requests": []
        ]]
        _ = try parser.consume(json(ack))
        _ = try parser.consume(json(["type": "system", "subtype": "init", "session_id": sessionID,
            "tools": [], "mcp_servers": [], "slash_commands": [], "permissionMode": "dontAsk",
            "model": "claude-sonnet-4-6", "claude_code_version": "2.1.318"]))
        _ = try parser.consume(json(["type": "stream_event", "session_id": sessionID,
            "uuid": UUID().uuidString, "parent_tool_use_id": NSNull(),
            "event": ["type": "message_start", "message": ["id": "synthetic", "role": "assistant",
                "model": "claude-sonnet-4-6"]]]))
        _ = try parser.consume(json(["type": "stream_event", "session_id": sessionID,
            "uuid": UUID().uuidString, "parent_tool_use_id": NSNull(),
            "event": ["type": "content_block_start", "index": 0,
                "content_block": ["type": "thinking", "thinking": ""]]]))
        return parser
    }

    private func liveThinkingFrame(_ shape: [String: Any]) throws -> [String: Any] {
        ["type": try XCTUnwrap(shape["type"] as? String), "session_id": sessionID,
         "uuid": UUID().uuidString, "parent_tool_use_id": NSNull(), "thinking_display": "updates",
         "event": ["type": try XCTUnwrap(shape["event_type"] as? String), "index": 0,
             "delta": ["type": try XCTUnwrap(shape["delta_type"] as? String),
                       "thinking": "synthetic"]]]
    }

    private func jsonKind(_ value: Any) -> String {
        if value is NSNull { return "null" }
        if let number = value as? NSNumber {
            return CFGetTypeID(number) == CFBooleanGetTypeID() ? "boolean" : "number"
        }
        if value is String { return "string" }
        if value is [Any] { return "array" }
        return "object"
    }
    private func json(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
    private func object(_ name: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixtureURL("cli-corpus/" + name))) as? [String: Any])
    }
    private func fixtureURL(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/" + name)
    }
}

private extension Array {
    var only: Element? { count == 1 ? first : nil }
}
