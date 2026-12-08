import CryptoKit
import Foundation
import XCTest
@testable import FusionMac

final class NativeClaudeCommandFailurePreviewTests: XCTestCase {
    func testSmallFailureAndSuccessfulCommandKeepExactNativeBytes() throws {
        let f = try Fixture()
        for result in [f.result(output: "nonzero", exitCode: 7), f.result(output: String(repeating: "x", count: 20_000), exitCode: 0)] {
            let projection = try f.project(result)
            XCTAssertEqual(projection.form, .nativeReceiptText)
            XCTAssertEqual(projection.textBlocks, [result.output])
            XCTAssertEqual(projection.nativeSuccess, result.success)
        }
        let denial = NativeWorkspaceToolResult(success: false, output: "The command was declined. No command was launched.", publicationFence: f.fence)
        XCTAssertEqual(try f.project(denial, executed: false).textBlocks, [denial.output])
    }

    func testEncodedReceiptThresholdAndUnchangedCodexStrategy() throws {
        let f = try Fixture()
        let overhead = f.result(output: "").output.utf16.count
        for size in [8_999, 9_000, 9_001, 9_999, 10_000, 10_001] {
            let result = f.result(output: String(repeating: "a", count: size - overhead))
            XCTAssertEqual(result.output.utf16.count, size)
            let projected = try f.project(result)
            XCTAssertEqual(projected.form, size <= 9_000 ? .nativeReceiptText : .claudeCommandFailurePreview)
            XCTAssertLessThanOrEqual(projected.projectedTextUTF16Units, 9_000)
            XCTAssertEqual(try f.project(result, strategy: .nativeReceiptText).textBlocks, [result.output])
        }
    }

    func testEscapingUnicodeAndCapturedByteAccountingPreserveFullSource() throws {
        let f = try Fixture()
        for output in [String(repeating: "a", count: 65_536), String(repeating: "\0\u{1}\t\n\"\\", count: 8_000),
                       String(repeating: "é e\u{301} 🌱 🇨🇦", count: 4_000)] {
            let result = f.result(output: output)
            let projection = try f.project(result)
            XCTAssertEqual(projection.form, .claudeCommandFailurePreview)
            XCTAssertFalse(projection.nativeSuccess)
            XCTAssertEqual(projection.sourceReceiptUTF8, Data(result.output.utf8))
            XCTAssertEqual(projection.sourceReceiptSHA256, Data(SHA256.hash(data: Data(result.output.utf8))))
            let text = try XCTUnwrap(projection.textBlocks.first)
            XCTAssertLessThanOrEqual(text.utf16.count, 9_000)
            XCTAssertEqual(try f.project(result).textBlocks, projection.textBlocks)
            let object = try object(text)
            XCTAssertEqual(object["representation"] as? String, "fusion.commandFailurePreview")
            XCTAssertEqual(object["version"] as? Int, 1)
            XCTAssertEqual(object["nativeSuccess"] as? Bool, false)
            XCTAssertNil(object["output"])
            XCTAssertEqual(object["sourceReceiptUTF8Bytes"] as? Int, result.output.utf8.count)
            XCTAssertEqual(object["sourceReceiptSHA256"] as? String, hash(result.output))
            let sample = try XCTUnwrap(object["outputPreview"] as? [String: Any])
            let prefix = try XCTUnwrap(sample["prefix"] as? String), suffix = try XCTUnwrap(sample["suffix"] as? String)
            let bytes = Data(output.utf8), included = prefix.utf8.count + suffix.utf8.count
            XCTAssertEqual(Data(prefix.utf8), bytes.prefix(prefix.utf8.count))
            XCTAssertEqual(Data(suffix.utf8), bytes.suffix(suffix.utf8.count))
            XCTAssertLessThan(included, bytes.count)
            XCTAssertEqual(sample["includedUTF8Bytes"] as? Int, included)
            XCTAssertEqual(sample["omittedUTF8Bytes"] as? Int, bytes.count - included)
            XCTAssertEqual(sample["capturedUTF8Bytes"] as? Int, bytes.count)
            XCTAssertEqual(sample["capturedSHA256"] as? String, hash(output))
            XCTAssertEqual(sample["previewTruncated"] as? Bool, true)
            XCTAssertEqual(Array(prefix.unicodeScalars), Array(output.unicodeScalars.prefix(prefix.unicodeScalars.count)))
            XCTAssertEqual(Array(suffix.unicodeScalars), Array(output.unicodeScalars.suffix(suffix.unicodeScalars.count)))
            var ledger = NativeSubscriptionToolLedger()
            try ledger.admitResult(result, call: f.call, commandExecuted: true)
            XCTAssertEqual(ledger.resultBytes, result.output.utf8.count)
            XCTAssertEqual(ledger.readBytes, 0)
        }
    }

    func testAllNativeOutcomeMetadataRemainsUnchangedAndDistinctFromPreviewOmission() throws {
        let f = try Fixture()
        for status in ["completed", "cancelled", "timedOut", "outputLimit", "workspaceChanged", "supervisionFailed", "cleanupIncomplete"] {
            let result = f.result(output: String(repeating: "z", count: 20_000), status: status)
            let source = try object(result.output), summary = try object(XCTUnwrap(f.project(result).textBlocks.first))
            for key in ["status", "exitCode", "terminationSignal", "truncated", "timedOut", "cancelled", "launched", "cleanupIncomplete", "workspaceChanged", "message", "capabilityLimits"] {
                XCTAssertEqual(source[key] as? NSObject, summary[key] as? NSObject, key)
            }
            XCTAssertEqual(summary["truncated"] as? Bool, status == "outputLimit")
            XCTAssertEqual((summary["outputPreview"] as? [String: Any])?["previewTruncated"] as? Bool, true)
        }
    }

    func testOptionalCapabilityAndExternalEffectMetadataRemainExactWithoutDefaults() throws {
        let f = try Fixture(), base = try object(f.result(output: String(repeating: "x", count: 20_000)).output)
        var cases: [[String: Any]] = [base]
        var absent = base; absent.removeValue(forKey: "capabilityLimits"); cases.append(absent)
        for effect in ["absent", "unknown", "present"] {
            var value = absent; value["executionKind"] = "externalDocker"; value["externalEffect"] = effect
            if effect == "present" { value["resourceName"] = "fixture-é-e\u{301}-🌱" }
            cases.append(value)
        }
        for value in cases {
            let text = String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), as: UTF8.self)
            let result = NativeWorkspaceToolResult(success: false, output: text, publicationFence: f.fence)
            let projection = try f.project(result), summary = try object(XCTUnwrap(projection.textBlocks.first))
            XCTAssertEqual(projection.sourceReceiptUTF8, Data(text.utf8))
            XCTAssertEqual(summary["sourceReceiptSHA256"] as? String, hash(text))
            for key in ["capabilityLimits", "executionKind", "externalEffect", "resourceName"] {
                if let strings = value[key] as? [String] {
                    XCTAssertEqual(try XCTUnwrap(summary[key] as? [String]).map { Data($0.utf8) }, strings.map { Data($0.utf8) })
                } else if let string = value[key] as? String {
                    XCTAssertEqual(Data(try XCTUnwrap(summary[key] as? String).utf8), Data(string.utf8))
                } else { XCTAssertNil(summary[key]) }
            }
        }
    }

    func testEncoderPreservesUnicodeMetadataButFactoryRefusesUnrecognizedCapabilities() throws {
        let f = try Fixture()
        var value = try object(f.result(output: String(repeating: "x", count: 20_000)).output)
        let capabilities = ["é e\u{301} 🌱", "quotes \" and slash \\", "\u{1}"]
        value["capabilityLimits"] = capabilities
        let bytes = try JSONSerialization.data(withJSONObject: value)
        let summary = try object(NativeClaudeCommandFailurePreview.make(source: bytes))
        XCTAssertEqual(try XCTUnwrap(summary["capabilityLimits"] as? [String]).map { Data($0.utf8) }, capabilities.map { Data($0.utf8) })
        XCTAssertThrowsError(try f.project(.init(success: false, output: String(decoding: bytes, as: UTF8.self), publicationFence: f.fence)))
        value["capabilityLimits"] = [String(repeating: "\u{1}", count: 2_000)]
        XCTAssertThrowsError(try NativeClaudeCommandFailurePreview.make(source: JSONSerialization.data(withJSONObject: value))) {
            XCTAssertEqual($0 as? NativeSubscriptionToolError, .transfer)
        }
    }

    func testMalformedOrOversizedOptionalMetadataCannotBeDroppedToFitPreview() throws {
        let f = try Fixture(), base = try object(f.result(output: String(repeating: "x", count: 20_000)).output)
        for (key, value) in [("capabilityLimits", "wrong" as Any), ("capabilityLimits", [true]),
                             ("executionKind", 1), ("externalEffect", false), ("resourceName", ["bad"]),
                             ("capabilityLimits", [String(repeating: "\u{1}", count: 2_000)])] {
            var changed = base; changed[key] = value
            let text = String(decoding: try JSONSerialization.data(withJSONObject: changed), as: UTF8.self)
            XCTAssertThrowsError(try f.project(.init(success: false, output: text, publicationFence: f.fence)), key)
        }
    }

    func testSourceSubstitutionUnsettledAuthorityForeignFenceAndOversizedMetadataReject() throws {
        let f = try Fixture(), result = f.result(output: String(repeating: "a", count: 20_000))
        XCTAssertThrowsError(try f.project(result, executed: false))
        XCTAssertThrowsError(try f.project(.init(success: true, output: result.output, publicationFence: f.fence)))
        XCTAssertThrowsError(try f.project(.init(success: false, output: result.output, publicationFence: NativeWorkspacePublicationFence(configuration: f.configuration))))
        let projection = try f.project(result)
        XCTAssertThrowsError(try projection.validateSource(call: f.call,
            result: .init(success: false, output: result.output + " ", publicationFence: f.fence), expectedPublicationFence: f.fence))
        // Fixed metadata must remain exact even when JSON escaping makes it too
        // large; never shorten the native status/message to force publication.
        XCTAssertThrowsError(try f.project(f.result(output: "", message: String(repeating: "\u{1}", count: 4_096))))
        let readConfig = try NativeWorkspaceConfiguration(grantID: f.configuration.grantId, tools: ["readFile"])
        let readCall = NativeWorkspaceToolCall(callID: f.call.callID, grantID: f.call.grantID, toolName: "readFile", arguments: .init(path: "a"))
        XCTAssertThrowsError(try NativeSubscriptionToolProjection.make(call: readCall, result: result, configuration: readConfig,
            expectedPublicationFence: f.fence, strategy: .claudeCommandReceipt, capability: .reviewedCommands))
        f.fence.revoke()
        XCTAssertThrowsError(try f.project(result))
    }

    func testClaudeWireAndEchoKeepFailureAndRejectAnyChangedPreview() throws {
        let f = try Fixture(), result = f.result(output: String(repeating: "abcd", count: 8_000))
        let projection = try f.project(result)
        let scope = NativeSubscriptionVendorScope.claude(session: UUID())
        let identity = NativeSubscriptionVendorCallIdentity(scope: scope, rpc: .integer(2), call: try .init("toolu-preview"),
            message: try .init("message-preview"), outerControl: try .init("control-preview"))
        let reply = try NativeSubscriptionPreparedReply.encode(identity: identity, projection: projection)
        let wire = try object(String(decoding: reply.bytes, as: UTF8.self))
        let outer = try XCTUnwrap(wire["response"] as? [String: Any])
        let payload = try XCTUnwrap(outer["response"] as? [String: Any])
        let mcp = try XCTUnwrap(payload["mcp_response"] as? [String: Any])
        XCTAssertEqual((mcp["result"] as? [String: Any])?["isError"] as? Bool, true)
        let vendorSession = try NativeSubscriptionOpaqueID(UUID().uuidString.lowercased())
        let text = try XCTUnwrap(projection.textBlocks.first)
        func echo(_ nested: String, repeated: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["type": "user", "parent_tool_use_id": NSNull(),
                "session_id": vendorSession.string, "uuid": UUID().uuidString.lowercased(), "timestamp": "2026-09-06T20:00:00Z",
                "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": identity.call.string,
                    "content": nested, "is_error": true]]], "tool_use_result": "Error: " + repeated])
        }
        XCTAssertNoThrow(try NativeClaudeWorkspaceEcho.decode(echo(text, repeated: text), sessionID: vendorSession, expectedScope: scope, reply: reply))
        for changed in [text + " ", result.output, text.replacingOccurrences(of: hash(result.output), with: String(repeating: "0", count: 64))] {
            XCTAssertNotEqual(Data(changed.utf8), Data(text.utf8))
            XCTAssertThrowsError(try NativeClaudeWorkspaceEcho.decode(echo(changed, repeated: changed), sessionID: vendorSession, expectedScope: scope, reply: reply))
        }
        let codex = NativeSubscriptionVendorCallIdentity(scope: .codex(session: UUID(), thread: try .init("t"), turn: try .init("u")),
            rpc: .integer(2), call: try .init("c"), message: nil, outerControl: nil)
        XCTAssertThrowsError(try NativeSubscriptionPreparedReply.encode(identity: codex, projection: projection))
    }

    private func object(_ text: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }
    private func hash(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }

    private struct Fixture {
        let configuration: NativeWorkspaceConfiguration
        let fence: NativeWorkspacePublicationFence
        let call: NativeWorkspaceToolCall
        init() throws {
            configuration = try .init(grantID: UUID().uuidString.lowercased(), tools: ["runCommand"])
            fence = .init(configuration: configuration)
            call = .init(callID: UUID().uuidString.lowercased(), grantID: configuration.grantId, toolName: "runCommand", arguments: .init(path: ".", command: "fixture"))
        }
        func result(output: String, exitCode: Int = 7, status: String = "completed", message: String = "Native outcome; captured output may be incomplete.") -> NativeWorkspaceToolResult {
            let value = NativeAgentCommandReceipt(status: status, output: output, exitCode: status == "completed" ? exitCode : nil,
                terminationSignal: status == "completed" ? nil : 15, truncated: status == "outputLimit", timedOut: status == "timedOut",
                cancelled: status == "cancelled", launched: true, cleanupIncomplete: status == "cleanupIncomplete",
                workspaceChanged: status == "workspaceChanged", message: message).result
            return .init(success: value.success, output: value.output, publicationFence: fence)
        }
        func project(_ result: NativeWorkspaceToolResult, executed: Bool = true,
                     strategy: NativeSubscriptionProjectionStrategy = .claudeCommandReceipt) throws -> NativeSubscriptionToolProjection {
            try .make(call: call, result: result, configuration: configuration, expectedPublicationFence: fence,
                strategy: strategy, capability: .reviewedCommands, commandExecuted: executed)
        }
    }
}
