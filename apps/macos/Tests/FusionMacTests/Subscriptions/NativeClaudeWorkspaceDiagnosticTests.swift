import Foundation
import XCTest
@testable import FusionMac

final class NativeClaudeWorkspaceDiagnosticTests: XCTestCase {
    func testRejectedContentDeltaLogsOnlyClosedTypeBlockAndSafeNamesWithKinds() throws {
        func summary(type: String) throws -> String {
            let frame = try JSONSerialization.data(withJSONObject: ["event": [
                "type": "content_block_delta",
                "delta": ["type": type, "partial_json": "PRIVATE ARGUMENT",
                          "new_meta": ["PRIVATE NESTED": 987654321],
                          "PRIVATE FIELD!": true, String(repeating: "x", count: 41): NSNull()]
            ]])
            return try XCTUnwrap(NativeClaudeWorkspaceDiagnostic.rejectedContentDeltaSummary(frame, activeBlock: .tool))
        }
        let fields = "activeBlock=tool keys=unsafe-name:boolean,new_meta:object,partial_json:string,type:string,unsafe-name:null"
        XCTAssertEqual(try summary(type: "input_json_delta"), "deltaType=input_json_delta " + fields)
        XCTAssertEqual(try summary(type: "PRIVATE TYPE"), "deltaType=other " + fields)
    }

    func testKnownFiniteStopReasonsUseClosedDiagnosticLabels() throws {
        for reason in ["end_turn", "tool_use", "max_tokens", "refusal", "stop_sequence", "PRIVATE UNKNOWN"] {
            let frame = try JSONSerialization.data(withJSONObject: ["type": "stream_event",
                "event": ["type": "message_delta", "delta": ["stop_reason": reason, "stop_sequence": NSNull()],
                          "usage": [:]]])
            XCTAssertEqual(NativeClaudeWorkspaceDiagnostic.streamShape(frame)?.stopReason,
                           reason == "PRIVATE UNKNOWN" ? "other" : reason)
        }
    }

    func testIgnoredFieldsExposeCountsWithoutRetainingNamesOrValues() throws {
        var diagnostic = NativeClaudeWorkspaceDiagnostic.IgnoredMetadata()
        let long = String(repeating: "a", count: 80)
        let fields: [String: Any] = [long: ["PRIVATE-NESTED": "PRIVATE-CREDENTIAL"], long + "collision": [],
                                   "line\n\u{7F}é": "PRIVATE-TEXT", "count": 987654321, "flag": true, "nothing": NSNull()]
        let raw = try JSONSerialization.data(withJSONObject: fields)
        let parsed = try NativeSubscriptionStrictJSON.objectFields(raw)
        diagnostic.observe(parsed)
        XCTAssertEqual(diagnostic.frameCount, fields.count)
        for value in ["PRIVATE-NESTED", "PRIVATE-CREDENTIAL", "PRIVATE-TEXT", "987654321", long] {
            XCTAssertFalse(String(reflecting: diagnostic).contains(value))
        }
        diagnostic.beginFrame()
        XCTAssertEqual(diagnostic.frameCount, 0)
        diagnostic.observe(parsed)
        XCTAssertEqual(diagnostic.total, fields.count * 2)
    }

    func testIgnoredMetadataCapsSessionWithoutRejectingFurtherMetadata() {
        var diagnostic = NativeClaudeWorkspaceDiagnostic.IgnoredMetadata()
        let fields = Dictionary(uniqueKeysWithValues: (0..<20).map { (Data("key-\($0)".utf8), Data("[]".utf8)) })
        for _ in 0...NativeCLIDisplayDiagnostics.maxCount / fields.count {
            diagnostic.beginFrame()
            diagnostic.observe(fields)
        }
        XCTAssertEqual(diagnostic.total, NativeCLIDisplayDiagnostics.maxCount)
        diagnostic.beginFrame()
        diagnostic.observe(fields)
        XCTAssertEqual(diagnostic.frameCount, 0)
    }

    func testUntrustedErrorAndFrameNamesNeverReachDiagnosticLabels() {
        struct PayloadError: LocalizedError, CustomStringConvertible {
            let description = "private-token-and-project-content"
            var errorDescription: String? { description }
        }
        XCTAssertEqual(NativeClaudeWorkspaceDiagnostic.code(for: PayloadError()), "other")
        XCTAssertEqual(NativeClaudeWorkspaceDiagnostic.stage(for: "private-token-and-project-content"), .unknown)
        XCTAssertEqual(NativeClaudeWorkspaceDiagnostic.code(for: NSError(domain: "secret", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "private-token-and-project-content"])), "other")
    }

    func testProtocolAndCleanupFailuresRemainDistinguishable() {
        XCTAssertEqual(NativeClaudeWorkspaceDiagnostic.stage(for: "rate_limit_event"), .rateLimit)
        XCTAssertEqual(NativeClaudeWorkspaceDiagnostic.stage(for: "tool_use_summary"), .toolSummary)
        XCTAssertEqual(NativeClaudeWorkspaceDiagnostic.code(for: NativeSubscriptionToolError.invalidJSON), "tool-json")
        XCTAssertEqual(NativeClaudeWorkspaceDiagnostic.code(for: NativeSubscriptionToolError.unsupported), "tool-unsupported")
        XCTAssertEqual(NativeClaudeWorkspaceDiagnostic.code(for: NativeClaudeAccountError.cleanupIncomplete), "cleanup-incomplete")
        XCTAssertEqual(NativeClaudeWorkspaceDiagnostic.code(for: CancellationError()), "cancelled")
        XCTAssertEqual(NativeClaudeWorkspaceDiagnostic.code(for: NativeClaudeWorkspaceProtocolFailure()),
                       "workspace-protocol")
    }

    func testWorkspaceProtocolFailureExplainsStoppedAgentRunWithoutAnUnverifiedUpdateInstruction() {
        XCTAssertEqual(NativeClaudeWorkspaceProtocolFailure().errorDescription,
                       "Fusion could not read Claude's workspace response. The agent run stopped. [claude-workspace-protocol]")
    }

    func testMessageDeltaShapeReportsOnlyClosedStructuralLabels() throws {
        let frame = try JSONSerialization.data(withJSONObject: [
            "type": "stream_event",
            "event": [
                "type": "message_delta",
                "delta": [
                    "stop_reason": "PRIVATE STOP REASON",
                    "stop_sequence": NSNull(),
                    "container": ["PRIVATE CONTAINER KEY": "PRIVATE CONTAINER VALUE"],
                    "diagnostics": ["PRIVATE KEY": "PRIVATE VALUE"],
                    "PRIVATE DELTA KEY": "PRIVATE DELTA VALUE"
                ],
                "usage": ["PRIVATE USAGE KEY": 4],
                "context_management": NSNull(),
                "PRIVATE EVENT KEY": "PRIVATE EVENT VALUE"
            ],
            "session_id": "PRIVATE SESSION",
            "parent_tool_use_id": NSNull(),
            "uuid": "PRIVATE UUID"
        ], options: [.sortedKeys])

        let shape = try XCTUnwrap(NativeClaudeWorkspaceDiagnostic.streamShape(frame))
        XCTAssertEqual(shape.kind, "message_delta")
        XCTAssertEqual(shape.timing, "missing")
        XCTAssertEqual(shape.eventRequiredPresent, 3)
        XCTAssertEqual(shape.eventRequiredMissing, 0)
        XCTAssertEqual(shape.eventOptionalPresent, 1)
        XCTAssertEqual(shape.eventExtra, 1)
        XCTAssertEqual(shape.envelopeExtra, 0)
        XCTAssertEqual(shape.messageRequiredPresent, 0)
        XCTAssertEqual(shape.messageRequiredMissing, 0)
        XCTAssertEqual(shape.messageOptionalPresent, 0)
        XCTAssertEqual(shape.messageExtra, 0)
        XCTAssertEqual(shape.deltaRequiredPresent, 2)
        XCTAssertEqual(shape.deltaRequiredMissing, 0)
        XCTAssertEqual(shape.deltaOptionalPresent, 2)
        XCTAssertEqual(shape.deltaExtra, 1)
        XCTAssertEqual(shape.stopReason, "other")
        XCTAssertEqual(shape.stopReasonType, "string")
        XCTAssertEqual(shape.stopSequenceType, "null")
        XCTAssertEqual(shape.containerType, "object")
        XCTAssertEqual(shape.usageType, "object")
        XCTAssertEqual(shape.contextType, "null")
    }

    func testMessageDeltaShapeClassifiesMissingAndPrimitiveFieldsWithoutValues() throws {
        let cases: [([String: Any], String, String, String, String, String)] = [
            (["stop_reason": "end_turn", "stop_sequence": "PRIVATE"], "end_turn", "string", "missing", "missing", "string"),
            (["stop_reason": "tool_use", "stop_sequence": true], "tool_use", "boolean", "number", "array", "string"),
            (["stop_reason": 7], "other", "missing", "boolean", "object", "number")
        ]
        for (delta, reason, sequenceType, usageType, contextType, reasonType) in cases {
            var event: [String: Any] = ["type": "message_delta", "delta": delta]
            if usageType == "number" { event["usage"] = 3 }
            if usageType == "boolean" { event["usage"] = false }
            if contextType == "array" { event["context_management"] = [Any]() }
            if contextType == "object" { event["context_management"] = [String: Any]() }
            let frame = try JSONSerialization.data(withJSONObject: ["event": event])
            let shape = try XCTUnwrap(NativeClaudeWorkspaceDiagnostic.streamShape(frame))
            XCTAssertEqual(shape.stopReason, reason)
            XCTAssertEqual(shape.stopReasonType, reasonType)
            XCTAssertEqual(shape.stopSequenceType, sequenceType)
            XCTAssertEqual(shape.containerType, "missing")
            XCTAssertEqual(shape.usageType, usageType)
            XCTAssertEqual(shape.contextType, contextType)
        }
    }

    func testCandidateMessageStartSchemaReportsBoundedKeyHashesKindsAndKnownBetaCandidate() throws {
        let message: [String: Any] = [
            "id": "message-fixture", "type": "message", "role": "assistant", "content": [],
            "model": "claude-opus-5-5", "stop_reason": NSNull(), "stop_sequence": NSNull(), "usage": [:],
            "context_management": NSNull(), "container": NSNull(), "diagnostics": NSNull(), "stop_details": NSNull(),
            "input_transformations": [],
            "SECRET-KEY-alpha": "SECRET-VALUE-alpha", "SECRET-KEY-beta": ["SECRET-VALUE-beta": true],
            "SECRET-KEY-gamma": ["SECRET-VALUE-gamma"], "SECRET-KEY-delta": NSNull(),
            "SECRET-KEY-epsilon": true,
        ]
        let frame = try JSONSerialization.data(withJSONObject: [
            "type": "stream_event", "event": ["type": "message_start", "message": message],
            "session_id": "SECRET-SESSION", "parent_tool_use_id": NSNull(),
            "uuid": UUID().uuidString, "ttft_ms": 1,
        ], options: [.sortedKeys])
        let shapes = NativeClaudeWorkspaceDiagnostic.schemaShapes(frame, profile: .candidate2_1_301)
        let shape = try XCTUnwrap(shapes.first { $0.location == "message-start-message" })
        XCTAssertEqual(shape.profile, "2.1.301")
        XCTAssertEqual(shape.requiredPresent, 8)
        XCTAssertEqual(shape.requiredMissing, 0)
        XCTAssertEqual(shape.extraCount, 6, "Unknown metadata is counted without granting authority")
        XCTAssertEqual(shape.recognizedMetadataInvalid, 0)
        XCTAssertEqual(shape.inputTransformationsKind, "array")
        XCTAssertEqual(shape.unknownKeys.count, 4)
        XCTAssertEqual(shape.overflowCount, 1)
        XCTAssertEqual(shape.unknownKeys.map(\.keySHA256), [
            "1bf54a6f78d999e2afc3cf331ec40def37c05f5c08f0fa82f86f77681a6c6f1f", // alpha
            "3597d3c274eb0b709eb55d373003ebea937159f252e979ccb69b50eefbdf87ac", // epsilon
            "5f4a54199e7b4880f1d7f565efdb55a78b5235fcbe2b329dde360709290aafc8", // beta
            "6e7e50b5693c940c280ef22dcf2f21f8935514d282fe1fc1f0f7ec0c98b666de", // gamma
        ])
        XCTAssertEqual(shape.unknownKeys.map(\.kind), ["string", "boolean", "object", "array"])
        let rendered = String(reflecting: shapes)
        for forbidden in ["SECRET-KEY", "SECRET-VALUE", "SECRET-SESSION", "message-fixture", "claude-opus-5-5"] {
            XCTAssertFalse(rendered.contains(forbidden), "Diagnostic retained a vendor key or value")
        }
    }

    func testSystemInitReportsMissingExtraAndWrongTypesWithoutRetainingPayloads() throws {
        var frame = systemInitFixture()
        frame.removeValue(forKey: "model")
        frame["cwd"] = ["PRIVATE-PATH": "PRIVATE-CREDENTIAL"]
        frame["per_turn_effort_active"] = "PRIVATE-BOOLEAN"
        frame["claude_code_version"] = "PRIVATE-VERSION"
        for index in 0..<6 { frame["PRIVATE-UNKNOWN-\(index)"] = ["PRIVATE-NESTED": "PRIVATE-VALUE"] }
        let shapes = try systemShapes(frame)
        let top = try XCTUnwrap(shapes.first)
        XCTAssertEqual(top.location, "system-envelope")
        XCTAssertEqual(top.profile, "2.1.301", "Profile comes from the executable owner, never the frame")
        XCTAssertEqual(top.systemSubtype, "init")
        XCTAssertEqual(top.requiredPresent, NativeClaudeProtocolProfile.candidate2_1_301.systemInitKeys.count - 1)
        XCTAssertEqual(top.requiredMissing, 1)
        XCTAssertEqual(top.extraCount, 6)
        XCTAssertEqual(top.unknownKeys.count, 4)
        XCTAssertEqual(top.overflowCount, 2)
        XCTAssertEqual(top.unknownKeys.map(\.keySHA256), top.unknownKeys.map(\.keySHA256).sorted())
        XCTAssertTrue(top.unknownKeys.allSatisfy {
            $0.keySHA256.count == 64 && $0.keySHA256.allSatisfy { "0123456789abcdef".contains($0) } && $0.kind == "object"
        })
        XCTAssertEqual(top.knownFieldKinds.first { $0.name == "model" }?.kind, "missing")
        XCTAssertEqual(top.knownFieldKinds.first { $0.name == "cwd" }?.kind, "object")
        XCTAssertEqual(top.knownFieldKinds.first { $0.name == "per_turn_effort_active" }?.kind, "string")
        XCTAssertEqual(top.collectionShape, "single-object")
        XCTAssertEqual(shapes.count, 2)
        let rendered = shapes.map(NativeClaudeWorkspaceDiagnostic.schemaSummary).joined(separator: "\n")
        XCTAssertFalse(rendered.contains("PRIVATE"))
        XCTAssertFalse(String(reflecting: shapes).contains("PRIVATE"))
        XCTAssertLessThan(rendered.utf8.count, 4_096)
    }

    func testSystemInitNestedServerShapeDistinguishesKeyAndTypeFailures() throws {
        var frame = systemInitFixture()
        frame["mcp_servers"] = [["name": 42, "source": ["PRIVATE-SOURCE"],
                                 "PRIVATE-SERVER-KEY": "PRIVATE-SERVER-VALUE"]]
        let shapes = try systemShapes(frame)
        let server = try XCTUnwrap(shapes.first { $0.location == "system-init-mcp-server" })
        XCTAssertEqual(server.requiredPresent, 2)
        XCTAssertEqual(server.requiredMissing, 1)
        XCTAssertEqual(server.extraCount, 1)
        XCTAssertEqual(server.knownFieldKinds.map(\.name), ["name", "source", "status"])
        XCTAssertEqual(server.knownFieldKinds.map(\.kind), ["number", "array", "missing"])
        XCTAssertEqual(server.unknownKeys.map(\.kind), ["string"])
        XCTAssertFalse(shapes.map(NativeClaudeWorkspaceDiagnostic.schemaSummary).joined().contains("PRIVATE"))
    }

    func testSystemInitMalformedServerCollectionsAreClassifiedWithoutInventingNestedSchema() throws {
        let variants: [(Any?, String)] = [
            (nil, "missing"), (NSNull(), "null"), ("PRIVATE-SERVER", "string"),
            (["PRIVATE-SERVER": "PRIVATE-VALUE"], "object"), ([Any](), "empty-array"),
            ([NSNull()], "single-non-object"), (["PRIVATE-SERVER"], "single-non-object"),
            ([["name": "PRIVATE-ONE"], ["name": "PRIVATE-TWO"]], "multiple-elements")
        ]
        for (value, expected) in variants {
            var frame = systemInitFixture()
            frame["mcp_servers"] = value
            let shapes = try systemShapes(frame)
            XCTAssertEqual(shapes.count, 1, expected)
            XCTAssertEqual(shapes.first?.collectionShape, expected)
            XCTAssertFalse(shapes.map(NativeClaudeWorkspaceDiagnostic.schemaSummary).joined().contains("PRIVATE"))
        }
        let whitespace = Data(#"{"type":"system","subtype":"init","mcp_servers": [ { "name":"PRIVATE-NAME","status":"PRIVATE-STATUS","source":"PRIVATE-SOURCE" } ] }"#.utf8)
        let shapes = NativeClaudeWorkspaceDiagnostic.schemaShapes(whitespace, profile: .candidate2_1_301)
        XCTAssertEqual(shapes.count, 2)
        XCTAssertEqual(shapes.last?.requiredMissing, 0)
        XCTAssertFalse(shapes.map(NativeClaudeWorkspaceDiagnostic.schemaSummary).joined().contains("PRIVATE"))
    }

    func testSystemSubtypeLabelsAreClosedAndSchemasFollowTrustedProfile() throws {
        let variants: [(Any?, String, Int)] = [
            (nil, "missing", 4), (42, "non-string", 4), ("PRIVATE-SUBTYPE", "other", 4),
            ("status", "status", 4), ("thinking_tokens", "thinking_tokens", 4)
        ]
        for (subtype, expected, required) in variants {
            var frame: [String: Any] = ["type": "system", "uuid": "PRIVATE-UUID", "session_id": "PRIVATE-SESSION"]
            frame["subtype"] = subtype
            let shape = try XCTUnwrap(try systemShapes(frame).first)
            XCTAssertEqual(shape.systemSubtype, expected)
            XCTAssertEqual(shape.requiredPresent + shape.requiredMissing, required)
            XCTAssertNil(shape.collectionShape)
            XCTAssertFalse(NativeClaudeWorkspaceDiagnostic.schemaSummary(shape).contains("PRIVATE"))
        }
        let raw = try JSONSerialization.data(withJSONObject: systemInitFixture())
        let legacy = NativeClaudeWorkspaceDiagnostic.schemaShapes(raw, profile: .pinned2_1_133)
        XCTAssertEqual(legacy.count, 1, "Legacy parser does not require an exact nested server key set")
        XCTAssertEqual(legacy.first?.profile, "2.1.133")
        XCTAssertEqual(legacy.first?.requiredPresent, 18)
        XCTAssertEqual(legacy.first?.extraCount, 7)
    }

    func testSystemMalformedAndDuplicateKeysDoNotProducePartialSchemaEvidence() {
        for text in [
            #"{"type":"system","subtype":"init","subtype":"PRIVATE"}"#,
            #"{"type":"system","subtype":"init","mcp_servers":[{"name":"PRIVATE","name":"PRIVATE-OTHER"}]}"#,
            #"{"type":"system","subtype":"init","PRIVATE": }"#
        ] {
            XCTAssertTrue(NativeClaudeWorkspaceDiagnostic.schemaShapes(Data(text.utf8), profile: .candidate2_1_301).isEmpty)
        }
        XCTAssertTrue(NativeClaudeWorkspaceDiagnostic.schemaShapes(
            Data(#"{"type":"PRIVATE","subtype":"init"}"#.utf8), profile: .candidate2_1_301).isEmpty)
    }

    func testAssistantFailureDistinguishesEnvelopeAndNestedContentWithoutPayloads() throws {
        // CL001 established only this outer message shape. The nested defect
        // below is synthetic: it must not be mistaken for a captured cause.
        var frame = assistantShapeFixture(content: [["type": "text", "text": "PRIVATE-ANSWER",
            "PRIVATE-CONTENT-KEY": ["PRIVATE-NESTED": "PRIVATE-CREDENTIAL"]]])
        frame["timestamp"] = ["PRIVATE-TIMESTAMP"]
        let shapes = try systemShapes(frame)
        let message = try XCTUnwrap(shapes.first { $0.location == "assistant-message" })
        XCTAssertEqual(message.requiredPresent, 9)
        XCTAssertEqual(message.requiredMissing, 0)
        XCTAssertEqual(message.extraCount, 1)
        XCTAssertEqual(message.inputTransformationsKind, "array")
        XCTAssertEqual(message.recognizedMetadataInvalid, 0)
        XCTAssertTrue(message.unknownKeys.isEmpty)
        XCTAssertEqual(message.collectionShape, "single-object")
        let envelope = try XCTUnwrap(shapes.first { $0.location == "assistant-envelope" })
        XCTAssertEqual(envelope.requiredPresent, 6)
        XCTAssertEqual(envelope.requiredMissing, 0)
        XCTAssertEqual(envelope.extraCount, 0)
        XCTAssertEqual(envelope.knownFieldKinds.first { $0.name == "timestamp" }?.kind, "array")
        let content = try XCTUnwrap(shapes.first { $0.location == "assistant-content-text" })
        XCTAssertEqual(content.requiredPresent, 2)
        XCTAssertEqual(content.requiredMissing, 0)
        XCTAssertEqual(content.extraCount, 1)
        XCTAssertEqual(content.unknownKeys.map(\.kind), ["object"])
        XCTAssertEqual(content.knownFieldKinds.map(\.name), ["text", "type"])
        XCTAssertEqual(content.knownFieldKinds.map(\.kind), ["string", "string"])
        XCTAssertEqual(shapes.count, 3)
        let rendered = shapes.map(NativeClaudeWorkspaceDiagnostic.schemaSummary).joined(separator: "\n")
        XCTAssertTrue(rendered.contains("timestamp:array"))
        XCTAssertTrue(rendered.contains("collection=single-object"))
        XCTAssertFalse(rendered.contains("PRIVATE"))
        XCTAssertFalse(String(reflecting: shapes).contains("PRIVATE"))
        XCTAssertLessThan(rendered.utf8.count, 4_096)
    }

    func testAssistantMalformedContentCollectionsDoNotInventSingletonSchema() throws {
        let variants: [(Any?, String)] = [
            (nil, "missing"), (NSNull(), "null"), ("PRIVATE", "string"),
            (["PRIVATE": true], "object"), ([Any](), "empty-array"),
            ([NSNull()], "single-non-object"), (["PRIVATE"], "single-non-object"),
            ([["type": "text"], ["type": "text"]], "multiple-elements")
        ]
        for (value, expected) in variants {
            let shapes = try systemShapes(assistantShapeFixture(content: value))
            XCTAssertEqual(shapes.first { $0.location == "assistant-message" }?.collectionShape, expected)
            XCTAssertEqual(shapes.count, 2, "No content schema is inferred from a non-singleton: \(expected)")
            XCTAssertFalse(shapes.map(NativeClaudeWorkspaceDiagnostic.schemaSummary).joined().contains("PRIVATE"))
        }
    }

    func testAssistantRequestIDDiagnosticReportsOnlyCandidateKnownKind() throws {
        var frame = assistantShapeFixture(content: [["type": "text", "text": "PRIVATE-ANSWER"]])
        let values: [(Any, String)] = [("PRIVATE-REQUEST", "string"), (NSNull(), "null"), (7, "number"),
            (true, "boolean"), (["PRIVATE"], "array"), (["PRIVATE": true], "object")]
        for (value, kind) in values {
            frame["request_id"] = value
            let shapes = try systemShapes(frame)
            let envelope = try XCTUnwrap(shapes.first { $0.location == "assistant-envelope" })
            XCTAssertEqual(envelope.requiredPresent, 6)
            XCTAssertEqual(envelope.requiredMissing, 0)
            XCTAssertEqual(envelope.extraCount, 0)
            XCTAssertEqual(envelope.knownFieldKinds.first { $0.name == "request_id" }?.kind, kind)
            XCTAssertFalse(shapes.map(NativeClaudeWorkspaceDiagnostic.schemaSummary).joined().contains("PRIVATE"))
        }
        frame["request_id"] = "PRIVATE-REQUEST"
        let legacy = NativeClaudeWorkspaceDiagnostic.schemaShapes(
            try JSONSerialization.data(withJSONObject: frame), profile: .pinned2_1_133)
        let envelope = try XCTUnwrap(legacy.first { $0.location == "assistant-envelope" })
        XCTAssertNil(envelope.knownFieldKinds.first { $0.name == "request_id" })
        XCTAssertTrue(envelope.unknownKeys.contains {
            $0.keySHA256 == "e5b8c31d987b1022dfe32891b00d1429140b743167c880cc52df8de39cd87e42" && $0.kind == "string"
        })
    }

    private func assistantShapeFixture(content: Any?) -> [String: Any] {
        var message: [String: Any] = ["id": "PRIVATE-MESSAGE", "type": "message", "role": "assistant",
            "model": "PRIVATE-MODEL", "stop_reason": NSNull(), "stop_sequence": NSNull(),
            "usage": [:], "context_management": NSNull(), "input_transformations": []]
        message["content"] = content
        return ["type": "assistant", "message": message, "session_id": "PRIVATE-SESSION",
            "uuid": "PRIVATE-UUID", "parent_tool_use_id": NSNull(), "timestamp": "PRIVATE-TIMESTAMP"]
    }

    private func systemShapes(_ frame: [String: Any]) throws -> [NativeClaudeWorkspaceDiagnostic.SchemaShape] {
        NativeClaudeWorkspaceDiagnostic.schemaShapes(
            try JSONSerialization.data(withJSONObject: frame, options: [.sortedKeys]), profile: .candidate2_1_301)
    }

    private func systemInitFixture() -> [String: Any] {
        ["type": "system", "subtype": "init", "cwd": "PRIVATE-PATH", "session_id": "PRIVATE-SESSION",
         "tools": ["PRIVATE-TOOL"], "mcp_servers": [["name": "PRIVATE-SERVER", "status": "PRIVATE-STATUS", "source": "PRIVATE-SOURCE"]],
         "model": "PRIVATE-MODEL", "permissionMode": "PRIVATE-PERMISSION", "slash_commands": [],
         "apiKeySource": "PRIVATE-CREDENTIAL-SOURCE", "claude_code_version": "PRIVATE-VERSION",
         "output_style": "PRIVATE-STYLE", "agents": [], "skills": [], "plugins": [], "analytics_disabled": true,
         "uuid": "PRIVATE-UUID", "fast_mode_state": "PRIVATE-FAST", "additional_directories": [],
         "original_cwd": "PRIVATE-ORIGINAL-PATH", "capabilities": ["PRIVATE-CAPABILITY"],
         "per_turn_effort_active": true, "product_feedback_disabled": true, "view_mode": "PRIVATE-VIEW",
         "fast_mode_disabled_reason": "PRIVATE-REASON"]
    }
}
