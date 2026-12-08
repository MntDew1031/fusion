import Foundation
import XCTest
@testable import FusionMac

final class NativeWorkspaceLargerFileTests: XCTestCase {
    private let grantID = "12345678-1234-1234-1234-123456789abc"
    private func readCall() -> NativeWorkspaceToolCall {
        .init(callID: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", grantID: grantID, toolName: "readFile", arguments: .init(path: "test.yaml"))
    }

    func testCommandReceiptBoundsAndFailureExceptionAreToolSpecific() throws {
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: UUID().uuidString.lowercased(), toolName: "runCommand", arguments: .init(path: ".", command: "printf test"))
        try call.arguments.validate(tool: "runCommand")
        XCTAssertThrowsError(try NativeWorkspaceToolArguments(path: ".", command: "", timeoutSeconds: 30).validate(tool: "runCommand"))
        XCTAssertThrowsError(try NativeWorkspaceToolArguments(path: ".", command: "ok", timeoutSeconds: 121).validate(tool: "runCommand"))
        XCTAssertThrowsError(try NativeWorkspaceToolArguments(path: ".", command: String(repeating: "😀", count: 2049)).validate(tool: "runCommand"))
        func receipt(_ text: String, exit: Int = 1) -> NativeWorkspaceToolResult {
            NativeAgentCommandReceipt(status: "completed", output: text, exitCode: exit, terminationSignal: nil, truncated: false, timedOut: false, cancelled: false, launched: true, cleanupIncomplete: false, workspaceChanged: false, message: "Command finished.").result
        }
        for text in [String(repeating: "x", count: 65536), String(repeating: "\u{1}", count: 65536), String(repeating: "�", count: 65536)] {
            let result = receipt(text)
            XCTAssertGreaterThan(result.output.utf8.count, 4096)
            XCTAssertNoThrow(try result.validateResult(for: call, commandExecuted: true))
            let frame = try NativeRuntimeWireCodec.toolResult(requestID: "receipt", call: call, result: result)
            let sealed = try NativeRuntimeWireCodec.authenticatedRequest(payload: frame, sessionKey: Data(repeating: 65, count: 32), sessionID: String(repeating: "A", count: 43), sequence: 1)
            XCTAssertLessThan(sealed.count, NativeRuntimeProtocolV3.maximumFrameBytes)
            XCTAssertThrowsError(try result.validateResult(for: readCall()))
        }
        XCTAssertThrowsError(try receipt(String(repeating: "x", count: 196609)).validateResult(for: call))
        XCTAssertThrowsError(try NativeWorkspaceToolResult(success: false, output: String(repeating: "x", count: 4097)).validateResult(for: call))
        XCTAssertThrowsError(try NativeWorkspaceToolResult(success: false, output: "failed").validateResult(for: call, commandExecuted: true))
        let good = receipt("x")
        XCTAssertThrowsError(try NativeWorkspaceToolResult(success: true, output: good.output).validateResult(for: call))
        let null = good.output.replacingOccurrences(of: "\"launched\":true", with: "\"launched\":null")
        XCTAssertThrowsError(try NativeWorkspaceToolResult(success: false, output: null).validateResult(for: call))
    }

    func testCommandReceiptAdvertisesStrictSandboxLimitsToTheModel() throws {
        let receipt = NativeAgentCommandReceipt.notLaunched("Fixture command unavailable.")
        let data = try JSONEncoder().encode(receipt)
        let dictionary = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let limits = try XCTUnwrap(dictionary["capabilityLimits"] as? [String])
        XCTAssertTrue(limits.contains("no Docker or daemon socket access"))
        XCTAssertTrue(limits.contains("no persistent services or local-port exposure"))
        XCTAssertTrue(limits.contains("do not probe alternate hosts after a sandbox denial"))
    }

    func testShared256KiBGoldenVectorsSurviveNativeJSONAndAuthenticatedFraming() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("Runtime/Tests/Fixtures/workspace-limits-v4.json"))) as? [String: Any])
        for vector in try XCTUnwrap(fixture["vectors"] as? [[String: Any]]) {
            let text = String(repeating: try XCTUnwrap(vector["unit"] as? String), count: try XCTUnwrap(vector["count"] as? Int))
            let bytes = try XCTUnwrap(vector["byteCount"] as? Int)
            XCTAssertEqual(text.utf8.count, bytes)
            try NativeWorkspaceToolArguments(path: "test.yaml", text: text).validate(tool: "createFile")
            let output = String(decoding: try JSONSerialization.data(withJSONObject: ["path": "test.yaml", "text": text, "byteCount": bytes, "sha256": try XCTUnwrap(vector["sha256"] as? String)], options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
            let result = NativeWorkspaceToolResult(success: true, output: output)
            XCTAssertEqual(try result.readContextBytes(for: readCall()), bytes)
            XCTAssertLessThanOrEqual(output.utf8.count, NativeWorkspaceToolLimits.maximumResultBytes)
            let payload = try NativeRuntimeWireCodec.toolResult(requestID: "worst_case", call: readCall(), result: result)
            let frame = try NativeRuntimeWireCodec.authenticatedRequest(payload: payload, sessionKey: Data(repeating: 0x41, count: 32), sessionID: String(repeating: "A", count: 43), sequence: 1)
            XCTAssertLessThanOrEqual(frame.count, NativeRuntimeProtocolV3.maximumRequestFrameBytes + 1)
            var decoder = NativeBoundedJSONLineDecoder()
            let events = decoder.feed(frame)
            XCTAssertEqual(events.count, 1)
            guard let event = events.first, case .line(let line) = event else { return XCTFail("Large frame was truncated") }
            let outer = try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any])
            let decodedPayload = try XCTUnwrap(NativeRuntimeWireCodec.decodeBase64URL(try XCTUnwrap(outer["payload"] as? String)))
            let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: decodedPayload) as? [String: Any])
            XCTAssertEqual(decoded["output"] as? String, output)
        }
        XCTAssertThrowsError(try NativeWorkspaceToolArguments(path: "test.yaml", text: String(repeating: "x", count: 262145)).validate(tool: "createFile"))
    }

    func testRangeAndFocusedEditValidateExactFieldsAndRawByteAccounting() throws {
        let range = NativeWorkspaceToolCall(callID: readCall().callID, grantID: grantID, toolName: "readFileRange", arguments: .init(path: "test.yaml", startLine: 1, maxLines: 200))
        try range.arguments.validate(tool: "readFileRange")
        let common: [String: Any] = ["path": "test.yaml", "text": "line\n", "byteCount": 5, "sha256": String(repeating: "a", count: 64), "fullFileByteCount": 100, "totalLines": 20, "startLine": 1, "endLine": 1, "truncated": true, "nextStartLine": 2]
        func result(_ value: [String: Any]) throws -> NativeWorkspaceToolResult {
            .init(success: true, output: String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self))
        }
        XCTAssertEqual(try result(common).readContextBytes(for: range), 5)
        let pastEnd: [String: Any] = ["path": "test.yaml", "text": "", "byteCount": 0,
                                      "sha256": String(repeating: "a", count: 64), "fullFileByteCount": 100,
                                      "totalLines": 20, "startLine": 21, "endLine": 20, "truncated": false]
        let pastEndCall = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: grantID,
                                                  toolName: "readFileRange",
                                                  arguments: .init(path: "test.yaml", startLine: 21, maxLines: 200))
        XCTAssertEqual(try result(pastEnd).readContextBytes(for: pastEndCall), 0)
        let changesList: [[String: Any]] = [["byteCount": 0], ["secret": "unaccounted text"], ["nextStartLine": NSNull()], ["text": String(repeating: "x", count: 16385), "byteCount": 16385], ["path": "other"], ["fullFileByteCount": 1]]
        for changes in changesList {
            XCTAssertThrowsError(try result(common.merging(changes) { _, new in new }).readContextBytes(for: range))
        }
        try NativeWorkspaceToolArguments(path: "test.yaml", expectedHash: String(repeating: "a", count: 64), oldText: "old", newText: "").validate(tool: "editFile")
        for old in ["", String(repeating: "x", count: 16385)] {
            XCTAssertThrowsError(try NativeWorkspaceToolArguments(path: "test.yaml", expectedHash: String(repeating: "a", count: 64), oldText: old, newText: "new").validate(tool: "editFile"))
        }
        XCTAssertThrowsError(try NativeWorkspaceToolArguments(path: "test.yaml", startLine: 0, maxLines: 1).validate(tool: "readFileRange"))
        XCTAssertThrowsError(try NativeWorkspaceToolArguments(path: "test.yaml", startLine: 1, maxLines: 201).validate(tool: "readFileRange"))
    }
}
