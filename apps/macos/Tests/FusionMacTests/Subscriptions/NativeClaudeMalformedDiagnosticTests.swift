import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// Regression cover for the fixed payload-free malformed-response diagnostics.
/// Every case drives the real parser with synthetic NDJSON built here; no vendor
/// process, credential, capture or live inference is involved. These tests assert
/// observable parser behavior and the closed user-visible text, not the shape of
/// the diagnostic enum itself.
@MainActor final class NativeClaudeMalformedDiagnosticTests: XCTestCase {
    private let session = UUID().uuidString
    private let requestID = UUID().uuidString.lowercased()
    private let messageIdentifier = "message-fixture"

    /// Stand-ins for reply text, credentials and account identifiers. A closed
    /// diagnostic must never echo any of them.
    private static let forbidden = [
        "SECRET-REPLY-TEXT",
        "sk-ant-api03-FAKE-KEY-DO-NOT-USE",
        "<script>alert(1)</script>",
        "person@example.invalid",
    ]

    // MARK: - Synthetic NDJSON

    private func parser() -> NativeClaudeTextResponse {
        NativeClaudeTextResponse(requestID: requestID, model: "default")
    }
    private func frame(_ value: [String: Any], uuid: String? = nil,
                       includeUUID: Bool = true, parent includeParent: Bool = true) throws -> Data {
        var object = value
        if object["type"] as? String != "control_response" {
            if object["session_id"] == nil { object["session_id"] = session }
            if includeUUID { object["uuid"] = uuid ?? UUID().uuidString }
            if includeParent, ["stream_event", "assistant"].contains(object["type"] as? String ?? "") {
                object["parent_tool_use_id"] = NSNull()
            }
        }
        return try JSONSerialization.data(withJSONObject: object)
    }
    private func event(_ value: [String: Any], uuid: String? = nil,
                       includeUUID: Bool = true, parent includeParent: Bool = true) throws -> Data {
        try frame(["type": "stream_event", "event": value], uuid: uuid,
                  includeUUID: includeUUID, parent: includeParent)
    }
    private func delta(_ text: String, index: Int = 0) throws -> Data {
        try event(["type": "content_block_delta", "index": index,
                   "delta": ["type": "text_delta", "text": text]])
    }
    private func handshake(_ parser: inout NativeClaudeTextResponse) throws {
        _ = try parser.consume(frame(["type": "control_response", "response": ["subtype": "success",
            "request_id": requestID, "response": ["commands": [], "models": [["value": "default"]]]]]))
        _ = try parser.consume(frame(["type": "system", "subtype": "init", "tools": [], "mcp_servers": [],
            "slash_commands": [], "permissionMode": "dontAsk", "model": "claude-sonnet-4-6"]))
    }
    /// Handshake plus `message_start`; no content block is open yet.
    private func startedMessage(_ parser: inout NativeClaudeTextResponse) throws {
        try handshake(&parser)
        _ = try parser.consume(event(["type": "message_start",
            "message": ["id": messageIdentifier, "role": "assistant"]]))
    }
    /// Mid-reply state: an open text block, as during real streaming.
    private func openTextBlock(_ parser: inout NativeClaudeTextResponse) throws {
        try startedMessage(&parser)
        _ = try parser.consume(event(["type": "content_block_start", "index": 0,
            "content_block": ["type": "text", "text": ""]]))
    }

    // MARK: - Assertions

    private func stage(of error: Error) -> NativeClaudeMalformedDiagnostic? {
        guard let runtime = error as? NativeRuntimeError,
              case .claudeMalformedResponse(let value) = runtime else { return nil }
        return value
    }
    @discardableResult
    private func malformedStage(file: StaticString = #filePath, line: UInt = #line,
                                _ body: () throws -> Void) -> NativeClaudeMalformedDiagnostic? {
        do {
            try body()
            XCTFail("Expected a malformed-response failure.", file: file, line: line)
            return nil
        } catch {
            guard let value = stage(of: error) else {
                XCTFail("Expected claudeMalformedResponse, got \(type(of: error)).", file: file, line: line)
                return nil
            }
            assertClosedMessage(error, stage: value, file: file, line: line)
            return value
        }
    }
    /// The user-visible text must be exactly the fixed closed string for that
    /// stage: no vendor bytes, identifiers, reply content or raw JSON.
    private func assertClosedMessage(_ error: Error, stage: NativeClaudeMalformedDiagnostic,
                                     file: StaticString = #filePath, line: UInt = #line) {
        let text = (error as? LocalizedError)?.errorDescription
        XCTAssertEqual(text, "Fusion could not read Claude's response [claude-response-\(stage.rawValue)].",
                       file: file, line: line)
        guard let text else { return }
        for needle in Self.forbidden {
            XCTAssertFalse(text.contains(needle), "diagnostic echoed vendor payload", file: file, line: line)
            XCTAssertFalse(String(reflecting: error).contains(needle),
                           "reflected error retained vendor payload", file: file, line: line)
        }
        XCTAssertFalse(text.contains(session), "diagnostic echoed the session id", file: file, line: line)
        XCTAssertFalse(text.contains(requestID), "diagnostic echoed the request id", file: file, line: line)
        XCTAssertFalse(text.contains(messageIdentifier), "diagnostic echoed the message id", file: file, line: line)
        for fragment in ["{", "}", "\"", "\\"] {
            XCTAssertFalse(text.contains(fragment), "diagnostic echoed raw JSON", file: file, line: line)
        }
        XCTAssertLessThanOrEqual(text.utf8.count, 96, file: file, line: line)
    }
    private func assertDelta(_ action: NativeClaudeTextResponse.Action, equals text: String,
                             file: StaticString = #filePath, line: UInt = #line) {
        guard case .delta(let value) = action else {
            return XCTFail("Expected a delta action.", file: file, line: line)
        }
        XCTAssertEqual(value, text, file: file, line: line)
    }

    // MARK: - Framing

    func testBlankAndWhitespaceOnlyFramesAreClassifiedBeforeAndDuringAReply() throws {
        var empty = parser()
        XCTAssertEqual(malformedStage { _ = try empty.consume(Data()) }, .emptyFrame)

        for whitespace in [" ", "\t", "\r", " \t\r "] {
            var candidate = parser()
            XCTAssertEqual(malformedStage { _ = try candidate.consume(Data(whitespace.utf8)) },
                           .emptyFrame, "whitespace frame \(whitespace.debugDescription)")
        }
        // A blank line arriving mid-reply stays a classified failure. Silently
        // skipping it would weaken framing for every later event in the turn.
        var streaming = parser()
        try openTextBlock(&streaming)
        assertDelta(try streaming.consume(delta("visible prefix")), equals: "visible prefix")
        XCTAssertEqual(malformedStage { _ = try streaming.consume(Data()) }, .emptyFrame)
    }

    func testOversizedWhitespaceKeepsFrameLimitPrecedence() {
        var candidate = parser()
        XCTAssertThrowsError(try candidate.consume(Data(repeating: 32,
            count: NativeClaudeTextProtocol.maximumFrame + 1))) {
            XCTAssertEqual($0 as? NativeRuntimeError, .frameTooLarge)
        }
    }

    func testStructurallyInvalidAndDuplicateKeyFramesReportJSONStructure() throws {
        // Foundation accepts duplicate object keys; the structural scanner must
        // not, because routing identifiers are read out of these objects.
        let duplicateKeys = #"{"type":"system","type":"system"}"#
        let trailingValue = #"{"type":"system"} {"type":"system"}"#
        let truncated = #"{"type":"system""#
        let tooDeep = String(repeating: "[", count: 80) + String(repeating: "]", count: 80)
        for text in [duplicateKeys, trailingValue, truncated, tooDeep] {
            var candidate = parser()
            XCTAssertEqual(malformedStage { _ = try candidate.consume(Data(text.utf8)) },
                           .jsonStructure, "frame \(text.prefix(24))")
        }
    }

    func testStructurallyValidNonObjectFramesReportObjectShape() throws {
        // These pass the scanner but are not a top-level object, so they must
        // land on a different stage than outright structural damage.
        for text in ["[]", "42", "null", "true", #""a string""#] {
            var candidate = parser()
            XCTAssertEqual(malformedStage { _ = try candidate.consume(Data(text.utf8)) },
                           .objectShape, "frame \(text)")
        }
    }

    func testMissingOrNonStringTopLevelTypeReportsEventType() throws {
        var missing = parser()
        XCTAssertEqual(malformedStage {
            _ = try missing.consume(frame(["session_id": self.session]))
        }, .eventType)

        var numeric = parser()
        XCTAssertEqual(malformedStage { _ = try numeric.consume(frame(["type": 7])) }, .eventType)
    }

    // MARK: - Stream envelope and replay

    func testStreamEnvelopeRejectsMissingParentMissingAndNonUUIDIdentifiers() throws {
        // The envelope is validated before event ordering, so these fail on the
        // envelope even though the payload would also violate ordering.
        var missingParent = parser()
        try openTextBlock(&missingParent)
        XCTAssertEqual(malformedStage {
            _ = try missingParent.consume(self.event(["type": "message_delta"], parent: false))
        }, .streamEnvelope)

        var missingUUID = parser()
        try openTextBlock(&missingUUID)
        XCTAssertEqual(malformedStage {
            _ = try missingUUID.consume(self.event(["type": "message_delta"], includeUUID: false))
        }, .streamEnvelope)

        var badUUID = parser()
        try openTextBlock(&badUUID)
        XCTAssertEqual(malformedStage {
            _ = try badUUID.consume(self.event(["type": "message_delta"], uuid: "not-a-uuid"))
        }, .streamEnvelope)
    }

    func testReplayedEventIdentifierReportsReplayAcrossEventKinds() throws {
        var repeated = parser()
        try openTextBlock(&repeated)
        let replayed = UUID().uuidString
        assertDelta(try repeated.consume(event(["type": "content_block_delta", "index": 0,
            "delta": ["type": "text_delta", "text": "one"]], uuid: replayed)), equals: "one")
        XCTAssertEqual(malformedStage {
            _ = try repeated.consume(self.event(["type": "content_block_delta", "index": 0,
                "delta": ["type": "text_delta", "text": "one"]], uuid: replayed))
        }, .eventReplay)

        // The identifier ledger spans event kinds: a spent id cannot reappear on
        // a different, otherwise well-ordered event.
        var reused = parser()
        try openTextBlock(&reused)
        let shared = UUID().uuidString
        _ = try reused.consume(event(["type": "content_block_stop", "index": 0], uuid: shared))
        XCTAssertEqual(malformedStage {
            _ = try reused.consume(self.event(["type": "message_stop"], uuid: shared))
        }, .eventReplay)
    }

    func testStreamEventRequiresAnEventObjectCarryingAType() throws {
        var nonObject = parser()
        try openTextBlock(&nonObject)
        XCTAssertEqual(malformedStage {
            _ = try nonObject.consume(self.frame(["type": "stream_event", "event": "not-an-object"]))
        }, .streamEvent)

        var untyped = parser()
        try openTextBlock(&untyped)
        XCTAssertEqual(malformedStage {
            _ = try untyped.consume(self.frame(["type": "stream_event", "event": [String: Any]()]))
        }, .streamEvent)
    }

    func testEventIdentifierCeilingReportsEventLimitAtItsExactBoundary() throws {
        var parserValue = parser()
        // Opening the block spends two identifiers.
        try openTextBlock(&parserValue)
        // Empty text deltas advance the identifier ledger without consuming the
        // separate visible-text budget, isolating this ceiling from that one.
        for _ in 0..<(16_384 - 2) { _ = try parserValue.consume(delta("")) }
        XCTAssertEqual(malformedStage { _ = try parserValue.consume(self.delta("")) }, .eventLimit)
    }

    // MARK: - Message and block shape

    func testMessageStartRejectsRepeatsEmptyIdentifiersAndNonAssistantRoles() throws {
        var repeated = parser()
        try startedMessage(&repeated)
        XCTAssertEqual(malformedStage {
            _ = try repeated.consume(self.event(["type": "message_start",
                "message": ["id": self.messageIdentifier, "role": "assistant"]]))
        }, .messageStart)

        var wrongRole = parser()
        try handshake(&wrongRole)
        XCTAssertEqual(malformedStage {
            _ = try wrongRole.consume(self.event(["type": "message_start",
                "message": ["id": self.messageIdentifier, "role": "user"]]))
        }, .messageStart)

        var emptyIdentifier = parser()
        try handshake(&emptyIdentifier)
        XCTAssertEqual(malformedStage {
            _ = try emptyIdentifier.consume(self.event(["type": "message_start",
                "message": ["id": "", "role": "assistant"]]))
        }, .messageStart)
    }

    func testBlockAndDeltaShapeFailuresReportDistinctStages() throws {
        var textless = parser()
        try startedMessage(&textless)
        XCTAssertEqual(malformedStage {
            _ = try textless.consume(self.event(["type": "content_block_start", "index": 0,
                "content_block": ["type": "text"]]))
        }, .textBlock)

        var mismatchedIndex = parser()
        try openTextBlock(&mismatchedIndex)
        XCTAssertEqual(malformedStage { _ = try mismatchedIndex.consume(self.delta("x", index: 3)) },
                       .deltaEnvelope)

        var missingText = parser()
        try openTextBlock(&missingText)
        XCTAssertEqual(malformedStage {
            _ = try missingText.consume(self.event(["type": "content_block_delta", "index": 0,
                "delta": ["type": "text_delta"]]))
        }, .textDelta)

        var wrongStopIndex = parser()
        try openTextBlock(&wrongStopIndex)
        XCTAssertEqual(malformedStage {
            _ = try wrongStopIndex.consume(self.event(["type": "content_block_stop", "index": 7]))
        }, .blockStop)
    }

    // MARK: - Ordering after an emitted prefix

    func testMissingBlockStopStillRejectsMessageDeltaAndMessageStopWithDistinctStages() throws {
        // The visible prefix is emitted first. Strict ordering must still reject
        // each terminal event, and must name the two failures differently so a
        // report can tell which terminal event arrived with a block still open.
        var deltaCase = parser()
        try openTextBlock(&deltaCase)
        assertDelta(try deltaCase.consume(delta("Partial answer ")), equals: "Partial answer ")
        assertDelta(try deltaCase.consume(delta("that stops early.")), equals: "that stops early.")
        let deltaStage = malformedStage { _ = try deltaCase.consume(self.event(["type": "message_delta"])) }
        XCTAssertEqual(deltaStage, .messageDelta)
        XCTAssertNil(deltaCase.result)

        var stopCase = parser()
        try openTextBlock(&stopCase)
        assertDelta(try stopCase.consume(delta("Partial answer ")), equals: "Partial answer ")
        assertDelta(try stopCase.consume(delta("that stops early.")), equals: "that stops early.")
        let stopStage = malformedStage { _ = try stopCase.consume(self.event(["type": "message_stop"])) }
        XCTAssertEqual(stopStage, .messageStop)
        XCTAssertNil(stopCase.result)

        XCTAssertNotEqual(deltaStage, stopStage)
    }

    // MARK: - Unaffected behavior

    func testValidCompleteStreamStillProducesTheExactResultAndDeltaSequence() throws {
        var parserValue = parser()
        try openTextBlock(&parserValue)
        assertDelta(try parserValue.consume(delta("Hello, ")), equals: "Hello, ")
        assertDelta(try parserValue.consume(delta("world.")), equals: "world.")
        _ = try parserValue.consume(event(["type": "content_block_stop", "index": 0]))
        _ = try parserValue.consume(event(["type": "message_stop"]))
        _ = try parserValue.consume(frame(["type": "assistant", "message": ["id": messageIdentifier,
            "role": "assistant", "content": [["type": "text", "text": "Hello, world."]]]]))
        XCTAssertNil(parserValue.result)

        _ = try parserValue.consume(frame(["type": "result", "subtype": "success",
            "is_error": false, "result": "Hello, world."]))
        XCTAssertEqual(parserValue.result, "Hello, world.")

        // Output after a settled result keeps its own distinct classification,
        // so the new diagnostics did not absorb this ordering rule.
        XCTAssertThrowsError(try parserValue.consume(delta("late"))) {
            XCTAssertEqual($0 as? NativeRuntimeError, .unexpectedEvent("Claude sent output after its result."))
            XCTAssertNil(self.stage(of: $0))
        }
    }

    func testCapabilityAndSessionRejectionsAreNotReclassifiedAsMalformed() throws {
        var unsupportedBlock = parser()
        try startedMessage(&unsupportedBlock)
        XCTAssertThrowsError(try unsupportedBlock.consume(event(["type": "content_block_start", "index": 0,
            "content_block": ["type": "tool_use"]]))) {
            XCTAssertEqual($0 as? NativeRuntimeError, .claudeTextProtocolRejected(.contentBlock(type: "tool_use")))
            XCTAssertNil(self.stage(of: $0))
        }

        var foreignSession = parser()
        try openTextBlock(&foreignSession)
        XCTAssertThrowsError(try foreignSession.consume(frame(["type": "system", "subtype": "status",
            "status": "requesting", "session_id": UUID().uuidString]))) {
            XCTAssertEqual($0 as? NativeRuntimeError,
                           .foreignResponse(expected: "current Claude session", actual: "another session"))
            XCTAssertNil(self.stage(of: $0))
        }
    }

    // MARK: - Payload containment

    func testDiagnosticsNeverEchoReplyTextCredentialsOrIdentifiers() throws {
        let poison = Self.forbidden.joined(separator: " ")

        // Hostile content on a delta that fails its own shape check.
        var shapeFailure = parser()
        try openTextBlock(&shapeFailure)
        XCTAssertEqual(malformedStage {
            _ = try shapeFailure.consume(self.event(["type": "content_block_delta", "index": 0,
                "delta": ["type": "text_delta", "note": poison]]))
        }, .textDelta)

        // Hostile content carried on the envelope, including the identifier.
        var envelopeFailure = parser()
        try openTextBlock(&envelopeFailure)
        XCTAssertEqual(malformedStage {
            _ = try envelopeFailure.consume(self.event(["type": "message_delta", "note": poison], uuid: poison))
        }, .streamEnvelope)

        // Hostile content inside a frame that never parses.
        var structuralFailure = parser()
        XCTAssertEqual(malformedStage {
            _ = try structuralFailure.consume(Data(#"{"type":"system","type":"\#(poison)"}"#.utf8))
        }, .jsonStructure)

        // An already emitted hostile prefix must not resurface in the failure.
        var emittedPrefix = parser()
        try openTextBlock(&emittedPrefix)
        assertDelta(try emittedPrefix.consume(delta(poison)), equals: poison)
        XCTAssertEqual(malformedStage {
            _ = try emittedPrefix.consume(self.event(["type": "message_stop"]))
        }, .messageStop)
    }
}
