import Foundation
import XCTest
@testable import FusionMac

final class NativeMemoryToolProtocolTests: XCTestCase {
    private let grantID = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"

    func testMemoryGrantHasNoRootAndCallArgumentsStayScoped() throws {
        let grant = try NativeMemoryConfiguration(grantID: grantID)
        let encoded = try JSONEncoder().encode(grant)
        let value = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(Set(value.keys), ["version", "grantId", "tools"])
        XCTAssertNil(value["root"])

        let arguments = try JSONDecoder().decode(NativeMemoryToolArguments.self,
            from: Data(#"{"relativePath":"note.md","text":"synthetic","destination":"handoffs"}"#.utf8))
        let call = NativeMemoryToolCall(callID: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
            grantID: grantID, toolName: "memory_write", arguments: arguments)
        XCTAssertNoThrow(try call.validate(configuration: grant))
        XCTAssertThrowsError(try NativeMemoryToolCall(callID: call.callID,
            grantID: "cccccccc-cccc-4ccc-8ccc-cccccccccccc", toolName: call.toolName,
            arguments: arguments).validate(configuration: grant))

        for path in ["../outside.md", "/tmp/outside.md", "a\\b.md", "...", "a//b.md"] {
            let body = try JSONSerialization.data(withJSONObject: ["relativePath": path, "text": "synthetic"])
            let rejected = try JSONDecoder().decode(NativeMemoryToolArguments.self, from: body)
            XCTAssertThrowsError(try rejected.validate(tool: "memory_write"), path)
        }
    }

    func testRuntimeWillNotAcceptAnUnboundMemoryGrant() throws {
        let grant = try NativeMemoryConfiguration(grantID: grantID)
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(prompt: "save a note", provider: .developerDefault,
            memory: grant))
    }

    func testScopedPathsReturnSpecificRefusals() throws {
        let longPath = String(repeating: "x", count: 90)
        let cases: [(String, [String: String], String, String)] = [
            ("memory_read", ["path": "workspaces/my.project/note.md"], "path", "invalid-workspace-key"),
            ("memory_write", ["relativePath": "note.md", "text": "synthetic",
                "destination": "workspaces/my.project"], "destination", "invalid-workspace-key"),
            ("memory_write", ["relativePath": longPath + "/note.md", "text": "synthetic",
                "destination": "shared/" + longPath + "/" + longPath], "relativePath", "combined-path-length"),
        ]
        for (tool, arguments, argument, rule) in cases {
            let json = try JSONSerialization.data(withJSONObject: arguments)
            let decoded = try JSONDecoder().decode(NativeMemoryToolArguments.self, from: json)
            XCTAssertEqual(decoded.refusal(tool: tool)?.argument, argument)
            XCTAssertEqual(decoded.refusal(tool: tool)?.rule, rule)
        }
    }

    func testWriteRefusalsNameArgumentAndAcceptedFormWithoutEchoingText() throws {
        let samples: [(String, String, String)] = [
            (#"{"relativePath":"handoffs/note.md","text":"SECRET_SENTINEL"}"#, "relativePath", "note.md"),
            (#"{"relativePath":"note.md","text":"SECRET_SENTINEL","destination":"Handoffs"}"#, "destination", "handoffs"),
            (#"{"relativePath":"note.md","text":"SECRET_SENTINEL","expectedHash":"bad"}"#, "expectedHash", "64"),
            (#"{"relativePath":"note.md","text":null}"#, "text", "string"),
        ]
        for (json, argument, accepted) in samples {
            let decoded = try JSONDecoder().decode(NativeMemoryToolArguments.self, from: Data(json.utf8))
            let refusal = try XCTUnwrap(decoded.refusal(tool: "memory_write"))
            XCTAssertEqual(refusal.argument, argument)
            XCTAssertTrue(refusal.message.contains(accepted), refusal.message)
            XCTAssertFalse(refusal.message.contains("SECRET_SENTINEL"))
        }
    }
}
