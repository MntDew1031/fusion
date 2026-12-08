import Foundation
import XCTest
@testable import FusionMac

final class NativeClaudeWorkspaceEchoTests: XCTestCase {
    func testRealNativeSuccessAndFailureVerifyWithIndependentLocalAndVendorSessions() async throws {
        for success in [true, false] {
            let fixture = try await fixture(success: success)
            guard case .claude(let localRun) = fixture.scope else {
                return XCTFail("Fixture must use a Claude local scope")
            }
            XCTAssertNotEqual(localRun.uuidString.lowercased(), fixture.vendorSession.string)

            let verified = try NativeClaudeWorkspaceEcho.decode(
                fixture.echoData(),
                sessionID: fixture.vendorSession,
                expectedScope: fixture.scope,
                reply: fixture.reply
            )
            XCTAssertEqual(verified.eventUUID.bytes, Data(fixture.eventUUID.utf8))
            XCTAssertEqual(verified.identity, fixture.reply.identity)
            XCTAssertEqual(verified.reply.bytes, fixture.reply.bytes)
            XCTAssertTrue(verified.reply.projection === fixture.reply.projection)
            XCTAssertEqual(verified.reply.projection.nativeSuccess, success)
            if !success {
                XCTAssertEqual(
                    verified.reply.projection.textBlocks,
                    ["The selected file or directory cannot be accessed. Special files and symbolic links are not read."]
                )
            }
        }
    }

    func testStrictEnvelopeRejectsForeignLocalScopeVendorSessionAndMetadataShapes() async throws {
        let fixture = try await fixture(success: true)
        let foreignScope = NativeSubscriptionVendorScope.claude(session: UUID())
        XCTAssertThrowsError(try decode(fixture, expectedScope: foreignScope))
        let codexScope = NativeSubscriptionVendorScope.codex(
            session: UUID(), thread: try .init("thread"), turn: try .init("turn")
        )
        XCTAssertThrowsError(try decode(fixture, expectedScope: codexScope))
        XCTAssertThrowsError(try NativeClaudeWorkspaceEcho.decode(
            fixture.echoData(),
            sessionID: try .init("33333333-3333-4333-8333-333333333333"),
            expectedScope: fixture.scope,
            reply: fixture.reply
        ))

        var variants = [[String: Any]]()
        variants.append(changing(fixture.echo) { $0["extra"] = true })
        variants.append(changing(fixture.echo) { $0["parent_tool_use_id"] = "parent" })
        variants.append(changing(fixture.echo) { $0["session_id"] = "33333333-3333-4333-8333-333333333333" })
        variants.append(changing(fixture.echo) { $0["uuid"] = "not-a-uuid" })
        variants.append(changing(fixture.echo) { $0["uuid"] = fixture.eventUUID.uppercased() })
        variants.append(changing(fixture.echo) { $0["timestamp"] = 1 })
        variants.append(changing(fixture.echo) { $0["timestamp"] = "" })
        variants.append(changing(fixture.echo) { $0["timestamp"] = String(repeating: "x", count: 257) })
        variants.append(try changingMessage(fixture.echo) { $0["role"] = "assistant" })
        variants.append(try changingMessage(fixture.echo) { $0["extra"] = false })
        for value in variants {
            XCTAssertThrowsError(try decode(fixture, data: data(value)))
        }

        var duplicateTop = Data(#"{"type":"user","#.utf8)
        duplicateTop.append(try fixture.echoData().dropFirst())
        XCTAssertThrowsError(try decode(fixture, data: duplicateTop))

        let original = String(decoding: try fixture.echoData(), as: UTF8.self)
        let role = #""role":"user""#
        XCTAssertTrue(original.contains(role))
        let duplicateNested = original.replacingOccurrences(of: role, with: role + "," + role)
        XCTAssertThrowsError(try decode(fixture, data: Data(duplicateNested.utf8)))
    }

    func testSuccessRequiresExactSingletonToolResultAndBothOrderedBlockArrays() async throws {
        let fixture = try await fixture(success: true, text: "café\n", toolUse: "toolu-é")
        XCTAssertNoThrow(try decode(fixture))

        for flag in [false as Any, true as Any, 1 as Any, "false" as Any] {
            let value = try changingToolResult(fixture.echo) { $0["is_error"] = flag }
            XCTAssertThrowsError(try decode(fixture, data: data(value)))
        }
        XCTAssertThrowsError(try decode(fixture, data: data(try changingToolResult(fixture.echo) {
            $0["tool_use_id"] = "toolu-e\u{301}"
        })))
        XCTAssertThrowsError(try decode(fixture, data: data(try changingToolResult(fixture.echo) {
            $0["extra"] = true
        })))
        XCTAssertThrowsError(try decode(fixture, data: data(try changingToolResult(fixture.echo) {
            $0["content"] = "café\n"
        })))

        XCTAssertThrowsError(try decode(fixture, data: data(try changingNestedBlocks(fixture.echo) {
            $0.removeLast()
        })))
        XCTAssertThrowsError(try decode(fixture, data: data(try changingNestedBlocks(fixture.echo) {
            $0.append(["type": "text", "text": "extra"])
        })))
        XCTAssertThrowsError(try decode(fixture, data: data(try changingNestedBlocks(fixture.echo) {
            $0[1]["text"] = "cafe\u{301}\n"
        })))
        XCTAssertThrowsError(try decode(fixture, data: data(try changingNestedBlocks(fixture.echo) {
            $0[0]["extra"] = false
        })))

        XCTAssertThrowsError(try decode(fixture, data: data(try changingTopBlocks(fixture.echo) {
            $0.removeLast()
        })))
        XCTAssertThrowsError(try decode(fixture, data: data(try changingTopBlocks(fixture.echo) {
            $0.append(["type": "text", "text": "extra"])
        })))
        XCTAssertThrowsError(try decode(fixture, data: data(try changingTopBlocks(fixture.echo) {
            $0[1]["text"] = "cafe\u{301}\n"
        })))
        XCTAssertThrowsError(try decode(fixture, data: data(try changingTopBlocks(fixture.echo) {
            $0.swapAt(0, 1)
        })))
        XCTAssertThrowsError(try decode(fixture, data: data(try changingTopBlocks(fixture.echo) {
            $0[0]["extra"] = false
        })))
        XCTAssertThrowsError(try decode(fixture, data: data(changing(fixture.echo) {
            $0["tool_use_result"] = "café\n"
        })))
    }

    func testFailureSelectsNativeProjectionBranchAndRequiresPinnedStringMapping() async throws {
        let fixture = try await fixture(success: false)
        XCTAssertNoThrow(try decode(fixture))
        let nativeText = try XCTUnwrap(fixture.reply.projection.textBlocks.first)
        let successStyle = [["type": "text", "text": nativeText]]

        for flag in [false as Any, 1 as Any, "true" as Any, NSNull() as Any] {
            let value = try changingToolResult(fixture.echo) { $0["is_error"] = flag }
            XCTAssertThrowsError(try decode(fixture, data: data(value)))
        }
        XCTAssertThrowsError(try decode(fixture, data: data(try changingToolResult(fixture.echo) {
            $0.removeValue(forKey: "is_error")
        })))
        XCTAssertThrowsError(try decode(fixture, data: data(try changingToolResult(fixture.echo) {
            $0["content"] = successStyle
        })))
        XCTAssertThrowsError(try decode(fixture, data: data(try changingToolResult(fixture.echo) {
            $0["content"] = nativeText + " "
        })))
        XCTAssertThrowsError(try decode(fixture, data: data(try changingToolResult(fixture.echo) {
            $0["extra"] = false
        })))
        XCTAssertThrowsError(try decode(fixture, data: data(changing(fixture.echo) {
            $0["tool_use_result"] = successStyle
        })))
        for top in [nativeText, "ERROR: " + nativeText, "Error:" + nativeText, "Error: " + nativeText + " "] {
            XCTAssertThrowsError(try decode(fixture, data: data(changing(fixture.echo) {
                $0["tool_use_result"] = top
            })))
        }
    }

    func testMissingOrMultiplePerCallResultsAndInvalidJSONAreRejected() async throws {
        let fixture = try await fixture(success: true)
        XCTAssertThrowsError(try decode(fixture, data: data(try changingMessage(fixture.echo) {
            $0["content"] = []
        })))
        XCTAssertThrowsError(try decode(fixture, data: data(try changingMessage(fixture.echo) { message in
            let content = try XCTUnwrap(message["content"] as? [[String: Any]])
            message["content"] = content + content
        })))
        for invalid in [Data("null".utf8), Data("[]".utf8), Data("{}".utf8), Data(#"{"type":"user"} trailing"#.utf8)] {
            XCTAssertThrowsError(try decode(fixture, data: invalid))
        }
    }

    private func fixture(
        success: Bool,
        text: String = "Native UTF-8 file.\n",
        toolUse: String = "toolu-echo"
    ) async throws -> Fixture {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-claude-echo-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data(text.utf8).write(to: root.appendingPathComponent("a.txt"))
        let host = try NativeAgentWorkspaceHost(rootURL: root)
        let configuration = try NativeWorkspaceConfiguration(grantID: host.grantID, tools: ["readFile"])
        let binding = try NativeWorkspaceRunBinding(configuration: configuration) { call, _ in
            await host.execute(call)
        }
        addTeardownBlock {
            await host.revoke()
            try FileManager.default.removeItem(at: root)
        }
        let path = success ? "a.txt" : "missing.txt"
        let call = NativeWorkspaceToolCall(
            callID: UUID().uuidString.lowercased(),
            grantID: configuration.grantId,
            toolName: "readFile",
            arguments: .init(path: path)
        )
        let result = await binding.handler(call, .unmanaged)
        XCTAssertEqual(result.success, success, "Fixture outcome must come from native filesystem work")
        let projection = try NativeSubscriptionToolProjection.make(
            call: call,
            result: result,
            configuration: configuration,
            expectedPublicationFence: binding.publicationFence,
            strategy: .claudeWholeFileBlocks
        )
        let scope = NativeSubscriptionVendorScope.claude(
            session: try XCTUnwrap(UUID(uuidString: "11111111-1111-4111-8111-111111111111"))
        )
        let identity = NativeSubscriptionVendorCallIdentity(
            scope: scope,
            rpc: .integer(2),
            call: try .init(toolUse),
            message: try .init("message-echo"),
            outerControl: try .init("control-echo")
        )
        let reply = try NativeSubscriptionPreparedReply.encode(identity: identity, projection: projection)
        return Fixture(
            scope: scope,
            vendorSession: try .init("22222222-2222-4222-8222-222222222222"),
            eventUUID: "abcdefab-cdef-4abc-8def-abcdefabcdef",
            reply: reply
        )
    }

    private func decode(
        _ fixture: Fixture,
        data: Data? = nil,
        expectedScope: NativeSubscriptionVendorScope? = nil
    ) throws -> NativeClaudeWorkspaceEcho.Verified {
        try NativeClaudeWorkspaceEcho.decode(
            data ?? fixture.echoData(),
            sessionID: fixture.vendorSession,
            expectedScope: expectedScope ?? fixture.scope,
            reply: fixture.reply
        )
    }

    private func data(_ value: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private func changing(
        _ value: [String: Any],
        _ body: (inout [String: Any]) throws -> Void
    ) rethrows -> [String: Any] {
        var copy = value
        try body(&copy)
        return copy
    }

    private func changingMessage(
        _ value: [String: Any],
        _ body: (inout [String: Any]) throws -> Void
    ) throws -> [String: Any] {
        try changing(value) { top in
            var message = try XCTUnwrap(top["message"] as? [String: Any])
            try body(&message)
            top["message"] = message
        }
    }

    private func changingToolResult(
        _ value: [String: Any],
        _ body: (inout [String: Any]) throws -> Void
    ) throws -> [String: Any] {
        try changingMessage(value) { message in
            var content = try XCTUnwrap(message["content"] as? [[String: Any]])
            var result = try XCTUnwrap(content.first)
            try body(&result)
            content[0] = result
            message["content"] = content
        }
    }

    private func changingNestedBlocks(
        _ value: [String: Any],
        _ body: (inout [[String: Any]]) throws -> Void
    ) throws -> [String: Any] {
        try changingToolResult(value) { result in
            var blocks = try XCTUnwrap(result["content"] as? [[String: Any]])
            try body(&blocks)
            result["content"] = blocks
        }
    }

    private func changingTopBlocks(
        _ value: [String: Any],
        _ body: (inout [[String: Any]]) throws -> Void
    ) throws -> [String: Any] {
        try changing(value) { top in
            var blocks = try XCTUnwrap(top["tool_use_result"] as? [[String: Any]])
            try body(&blocks)
            top["tool_use_result"] = blocks
        }
    }

    private struct Fixture {
        let scope: NativeSubscriptionVendorScope
        let vendorSession: NativeSubscriptionOpaqueID
        let eventUUID: String
        let reply: NativeSubscriptionPreparedReply

        var echo: [String: Any] {
            let blocks = reply.projection.textBlocks.map { ["type": "text", "text": $0] }
            let nested: [String: Any]
            let top: Any
            if reply.projection.nativeSuccess {
                nested = ["type": "tool_result", "tool_use_id": reply.identity.call.string, "content": blocks]
                top = blocks
            } else {
                let text = reply.projection.textBlocks[0]
                nested = ["type": "tool_result", "tool_use_id": reply.identity.call.string,
                          "content": text, "is_error": true]
                top = "Error: " + text
            }
            return [
                "type": "user",
                "message": ["role": "user", "content": [nested]],
                "parent_tool_use_id": NSNull(),
                "session_id": vendorSession.string,
                "uuid": eventUUID,
                "timestamp": "2026-09-06T19:55:41.828Z",
                "tool_use_result": top
            ]
        }

        func echoData() throws -> Data {
            try JSONSerialization.data(withJSONObject: echo, options: [.sortedKeys, .withoutEscapingSlashes])
        }
    }
}
