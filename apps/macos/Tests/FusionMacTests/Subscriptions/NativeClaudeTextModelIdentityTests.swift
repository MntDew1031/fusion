import Foundation
import XCTest
@testable import FusionMac

final class NativeClaudeTextModelIdentityTests: XCTestCase {
    private let selected = "claude-sonnet-4-6"
    private let session = "EE6CE367-261B-437D-9505-E2E365EE1B6A"

    private func frame(_ value: [String: Any]) throws -> Data {
        var value = value
        if value["type"] as? String != "control_response" {
            value["session_id"] = session
            value["uuid"] = UUID().uuidString
            value["parent_tool_use_id"] = NSNull()
        }
        return try JSONSerialization.data(withJSONObject: value)
    }

    private func parser(model: String? = nil) throws -> NativeClaudeTextResponse {
        let model = model ?? selected
        var parser = NativeClaudeTextResponse(requestID: "request", model: model)
        _ = try parser.consume(frame(["type": "control_response", "response": [
            "request_id": "request", "subtype": "success", "response": [
                "commands": [], "models": [["value": model]]]]]))
        return parser
    }

    private func initialize(_ parser: inout NativeClaudeTextResponse, model: Any?) throws {
        var value: [String: Any] = ["type": "system", "subtype": "init", "tools": [],
            "mcp_servers": [], "slash_commands": [], "permissionMode": "dontAsk"]
        value["model"] = model
        _ = try parser.consume(frame(value))
    }

    private func start(_ parser: inout NativeClaudeTextResponse, model: Any?, id: String = "message") throws {
        var message: [String: Any] = ["id": id, "role": "assistant"]
        message["model"] = model
        _ = try parser.consume(frame(["type": "stream_event", "event": [
            "type": "message_start", "message": message]]))
    }

    private func mirror(_ parser: inout NativeClaudeTextResponse, model: Any?, id: String = "message") throws {
        var message: [String: Any] = ["id": id, "role": "assistant",
            "content": [["type": "text", "text": "Synthetic reply."]]]
        message["model"] = model
        _ = try parser.consume(frame(["type": "assistant", "message": message]))
    }

    private func text(_ parser: inout NativeClaudeTextResponse) throws {
        _ = try parser.consume(frame(["type": "stream_event", "event": ["type": "content_block_start",
            "index": 0, "content_block": ["type": "text", "text": "Synthetic reply."]]]))
    }

    private func stop(_ parser: inout NativeClaudeTextResponse, reason: String) throws {
        let events: [[String: Any]] = [
            ["type": "content_block_stop", "index": 0],
            ["type": "message_delta", "delta": ["stop_reason": reason]], ["type": "message_stop"]
        ]
        for event in events {
            _ = try parser.consume(frame(["type": "stream_event", "event": event]))
        }
    }

    func testConcreteSelectionRejectsDifferentSessionModelBeforeResponse() throws {
        var parser = try parser()
        XCTAssertThrowsError(try initialize(&parser, model: "claude-haiku-4-5")) {
            XCTAssertEqual($0 as? NativeRuntimeError, .claudeTextProtocolRejected(.sessionModel))
        }
        XCTAssertNil(parser.result)
    }

    func testConcreteSelectionRejectsDifferentStreamModelBeforeText() throws {
        var parser = try parser()
        try initialize(&parser, model: selected)
        XCTAssertThrowsError(try start(&parser, model: "claude-haiku-4-5")) {
            XCTAssertEqual($0 as? NativeRuntimeError, .claudeTextProtocolRejected(.responseModel))
        }
        XCTAssertNil(parser.result)
    }

    func testExplicitMirrorAndContinuationModelConflictsCannotComplete() throws {
        var mirrorParser = try parser()
        try initialize(&mirrorParser, model: selected)
        try start(&mirrorParser, model: selected)
        try text(&mirrorParser)
        XCTAssertThrowsError(try mirror(&mirrorParser, model: "claude-haiku-4-5")) {
            XCTAssertEqual($0 as? NativeRuntimeError, .claudeTextProtocolRejected(.responseModel))
        }
        XCTAssertNil(mirrorParser.result)

        var continuation = try parser()
        try initialize(&continuation, model: selected)
        try start(&continuation, model: selected)
        try text(&continuation); try mirror(&continuation, model: selected)
        try stop(&continuation, reason: "max_tokens")
        XCTAssertThrowsError(try start(&continuation, model: "claude-haiku-4-5", id: "continuation")) {
            XCTAssertEqual($0 as? NativeRuntimeError, .claudeTextProtocolRejected(.responseModel))
        }
        XCTAssertNil(continuation.result)
    }

    func testMatchingConcreteAndContextModifierResponsesComplete() throws {
        for (selection, reported) in [(selected, selected), (selected + "[1m]", selected),
                                      (selected, selected + "[1m]")] {
            var parser = try parser(model: selection)
            try initialize(&parser, model: selection)
            try start(&parser, model: reported)
            try text(&parser); try mirror(&parser, model: reported)
            try stop(&parser, reason: "end_turn")
            _ = try parser.consume(frame(["type": "result", "subtype": "success", "is_error": false,
                "result": "Synthetic reply."]))
            XCTAssertEqual(parser.result, "Synthetic reply.")
        }
    }

    func testMissingOptionalAPIModelsRemainUnknownButSessionModelIsRequired() throws {
        var missing = try parser()
        XCTAssertThrowsError(try initialize(&missing, model: nil)) {
            XCTAssertEqual($0 as? NativeRuntimeError, .claudeTextProtocolRejected(.sessionModel))
        }
        var parser = try parser()
        try initialize(&parser, model: selected)
        try start(&parser, model: nil)
        try text(&parser); try mirror(&parser, model: nil)
        try stop(&parser, reason: "end_turn")
        _ = try parser.consume(frame(["type": "result", "subtype": "success", "is_error": false,
            "result": "Synthetic reply."]))
        XCTAssertEqual(parser.result, "Synthetic reply.")
    }

    func testMalformedAndNonexactReportsAreRejectedWithoutPayloadDiagnostics() throws {
        let malformed: [Any] = [NSNull(), 1, [], "", " \(selected)", "\(selected)\n",
            "\(selected)\u{200B}", String(repeating: "a", count: 257)]
        for value in malformed + [selected.uppercased(), selected + "-20260101", selected + "[2m]",
                                   selected + "[1m][1m]", "claude-so\u{301}nnet-4-6"] {
            var parser = try parser()
            XCTAssertThrowsError(try initialize(&parser, model: value)) {
                XCTAssertEqual($0 as? NativeRuntimeError, .claudeTextProtocolRejected(.sessionModel))
            }
            var response = try self.parser()
            try initialize(&response, model: selected)
            XCTAssertThrowsError(try start(&response, model: value)) {
                XCTAssertEqual($0 as? NativeRuntimeError, .claudeTextProtocolRejected(.responseModel))
                XCTAssertFalse($0.localizedDescription.contains(selected))
            }
        }
        for selection in ["default", "sonnet", "sonnet[1m]", "opus", "opus[1m]", "haiku"] {
            for value in malformed {
                var parser = try self.parser(model: selection)
                XCTAssertThrowsError(try initialize(&parser, model: value))
            }
        }
    }

    func testExistingAliasFamiliesRemainSupportedWithoutInventingConcreteIdentity() throws {
        for (selection, reported) in [("default", "claude-opus-4-7"), ("sonnet", selected),
                                      ("sonnet[1m]", selected + "[1m]"),
                                      ("opus", "claude-opus-4-7"), ("opus[1m]", "claude-opus-4-7[1m]"),
                                      ("haiku", "claude-haiku-4-5")] {
            var parser = try parser(model: selection)
            try initialize(&parser, model: reported)
            try start(&parser, model: reported)
        }
        for selection in ["sonnet", "sonnet[1m]", "haiku"] {
            var parser = try parser(model: selection)
            XCTAssertThrowsError(try initialize(&parser, model: "claude-opus-4-7"))
        }
        for selection in ["opus", "opus[1m]"] {
            var parser = try parser(model: selection)
            XCTAssertThrowsError(try initialize(&parser, model: selected))
        }
        XCTAssertFalse(NativeClaudeModel.sessionModel(selected, matchesSelection: selected + "[1m]"))
        XCTAssertFalse(NativeClaudeModel.sessionModel(selected + "[1m]", matchesSelection: selected))
    }

    func testOpusAliasesAcceptMatchingResponseAndRejectOtherFamilyBeforeText() throws {
        for (selection, concrete) in [("opus", "claude-opus-4-7"),
                                      ("opus[1m]", "claude-opus-4-7[1m]")] {
            var accepted = try parser(model: selection)
            try initialize(&accepted, model: concrete)
            try start(&accepted, model: concrete)
            try text(&accepted); try mirror(&accepted, model: concrete)
            try stop(&accepted, reason: "end_turn")
            _ = try accepted.consume(frame(["type": "result", "subtype": "success", "is_error": false,
                "result": "Synthetic reply."]))
            XCTAssertEqual(accepted.result, "Synthetic reply.")

            var rejected = try parser(model: selection)
            try initialize(&rejected, model: concrete)
            XCTAssertThrowsError(try start(&rejected, model: selected)) {
                XCTAssertEqual($0 as? NativeRuntimeError, .claudeTextProtocolRejected(.responseModel))
            }
            XCTAssertNil(rejected.result)
        }
    }
}
