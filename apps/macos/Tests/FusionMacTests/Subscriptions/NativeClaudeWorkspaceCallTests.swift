import Foundation
import XCTest
@testable import FusionMac

final class NativeClaudeWorkspaceCallTests: XCTestCase {
    private let session = UUID()
    private func catalog(_ names: [String] = NativeSubscriptionToolCatalog.readNames) throws -> NativeSubscriptionToolCatalog {
        try .init(configuration: .init(grantID: UUID().uuidString.lowercased(), tools: names, projectName: "Fixture"))
    }
    private func frame(id: String = "2", progress: String = "2", outer: String = #""control""#,
                       toolUse: String = #""tool-use""#, name: String = "readFile",
                       arguments: String = #"{"path":"fixture.txt"}"#) -> Data {
        Data("{\"type\":\"control_request\",\"request_id\":\(outer),\"request\":{\"subtype\":\"mcp_message\",\"server_name\":\"fusion\",\"message\":{\"jsonrpc\":\"2.0\",\"id\":\(id),\"method\":\"tools/call\",\"params\":{\"name\":\"\(name)\",\"arguments\":\(arguments),\"_meta\":{\"claudecode/toolUseId\":\(toolUse),\"progressToken\":\(progress)}}}}}".utf8)
    }
    private func decode(_ data: Data, toolUse: String = "tool-use", expectedName: String = "readFile") throws -> NativeSubscriptionVendorCall {
        try NativeClaudeWorkspaceCall.decode(data, scope: .claude(session: session),
            messageID: .init("message"), toolUseID: .init(toolUse), expectedNativeToolName: expectedName, catalog: catalog())
    }

    func testPinnedNestedCallbackPreservesArgumentsAndDistinctIdentities() throws {
        let args = #"{ "path" : "e\u0301/😀.txt", "startLine": 1e0, "maxLines": 2 }"#
        let call = try decode(frame(name: "readFileRange", arguments: args), expectedName: "readFileRange")
        XCTAssertEqual(call.argumentsJSON, Data(args.utf8))
        XCTAssertEqual(call.nativeToolName, "readFileRange")
        XCTAssertEqual(call.identity.scope, .claude(session: session))
        XCTAssertEqual(call.identity.rpc, .integer(2))
        XCTAssertEqual(call.identity.call, try .init("tool-use"))
        XCTAssertEqual(call.identity.message, try .init("message"))
        XCTAssertEqual(call.identity.outerControl, try .init("control"))
    }

    func testTypedRPCProgressCorrelationAndIntegerBounds() throws {
        for token in [String(Int64.min), String(Int64.max), "0", #""0""#] {
            XCTAssertNoThrow(try decode(frame(id: token, progress: token)))
        }
        XCTAssertNotEqual(try decode(frame(id: "0", progress: "0")).identity.rpc,
                          try decode(frame(id: #""0""#, progress: #""0""#)).identity.rpc)
        for token in ["true", "false", "null", "0.0", "1e0", "9223372036854775808", #""""#, #""x\n""#] {
            XCTAssertThrowsError(try decode(frame(id: token, progress: token)), token)
        }
        XCTAssertThrowsError(try decode(frame(id: "2", progress: #""2""#)))
        XCTAssertThrowsError(try decode(frame(id: "2", progress: "3")))
    }

    func testByteExactToolUseAndControlIdentity() throws {
        XCTAssertThrowsError(try decode(frame(toolUse: #""e\u0301""#), toolUse: "é"))
        XCTAssertThrowsError(try decode(frame(toolUse: #""foreign""#)))
        let a = try decode(frame(outer: #""é""#, toolUse: #""é""#), toolUse: "é")
        let b = try decode(frame(outer: #""e\u0301""#, toolUse: #""e\u0301""#), toolUse: "e\u{301}")
        XCTAssertNotEqual(a.identity.outerControl, b.identity.outerControl)
        XCTAssertNotEqual(a.identity.call, b.identity.call)
        for token in ["null", "true", "2", #""""#, #""x\n""#] {
            XCTAssertThrowsError(try decode(frame(outer: token)))
            XCTAssertThrowsError(try decode(frame(toolUse: token)))
        }
    }

    func testOnlyExpectedReadCatalogAndClaudeScopeAreAdmitted() throws {
        for name in NativeSubscriptionToolCatalog.readNames {
            XCTAssertNoThrow(try decode(frame(name: name), expectedName: name))
        }
        for name in ["fusion_readFile", "mcp__fusion__readFile", "Read", "createFile", "runCommand", "foreign_readFile"] {
            XCTAssertThrowsError(try decode(frame(name: name), expectedName: name))
        }
        XCTAssertThrowsError(try decode(frame(name: "searchFiles")))
        XCTAssertThrowsError(try NativeClaudeWorkspaceCall.decode(frame(), scope: .codex(session: session,
            thread: .init("thread"), turn: .init("turn")), messageID: .init("message"), toolUseID: .init("tool-use"),
            expectedNativeToolName: "readFile", catalog: catalog()))
        XCTAssertThrowsError(try NativeClaudeWorkspaceCall.decode(frame(), scope: .claude(session: session),
            messageID: .init("message"), toolUseID: .init("tool-use"), expectedNativeToolName: "readFile",
            catalog: catalog(["searchFiles"])))
    }

    func testWrongMethodsServersAndUnexpectedKeysFailClosed() throws {
        let text = String(decoding: frame(), as: UTF8.self)
        for (old, new) in [("control_request", "control_response"), ("mcp_message", "can_use_tool"),
                           ("\"fusion\"", "\"foreign\""), ("tools/call", "tools/list"), ("2.0", "1.0"),
                           ("\"request_id\":", "\"extra\":1,\"request_id\":"),
                           ("\"server_name\":", "\"extra\":1,\"server_name\":"),
                           ("\"method\":", "\"extra\":1,\"method\":"),
                           ("\"arguments\":", "\"extra\":1,\"arguments\":"),
                           ("\"progressToken\":2", "\"progressToken\":2,\"extra\":1"),
                           (",\"progressToken\":2", "")] {
            XCTAssertThrowsError(try decode(Data(text.replacingOccurrences(of: old, with: new).utf8)), new)
        }
    }

    func testRawDuplicateKeysAndMalformedArgumentsAreRejected() throws {
        let text = String(decoding: frame(), as: UTF8.self)
        for (old, new) in [("\"request_id\":", "\"request_id\":\"first\",\"request_id\":"),
                           ("\"id\":2", "\"id\":1,\"id\":2"),
                           ("\"progressToken\":2", "\"progressToken\":1,\"progressToken\":2"),
                           ("\"name\":", "\"n\\u0061me\":\"foreign\",\"name\":")] {
            XCTAssertThrowsError(try decode(Data(text.replacingOccurrences(of: old, with: new).utf8)))
        }
        for arguments in [#"{"path":"a","p\u0061th":"b"}"#, #"{"nested":{"x":1,"x":2}}"#, "[]", "null", "true"] {
            XCTAssertThrowsError(try decode(frame(arguments: arguments)))
        }
    }

    func testArgumentAndFrameBoundariesBeforeNativeValidation() throws {
        let limit = NativeSubscriptionToolArgumentLimits.perCallUTF8Bytes
        let prefix = #"{"path":""#; let suffix = #""}"#
        let arguments = prefix + String(repeating: "x", count: limit - prefix.utf8.count - suffix.utf8.count) + suffix
        XCTAssertEqual(try decode(frame(arguments: arguments)).argumentsJSON.count, limit)
        XCTAssertThrowsError(try decode(frame(arguments: "{ " + arguments.dropFirst())))
        XCTAssertThrowsError(try decode(Data(repeating: 32, count: 4_194_305)))
        // Deliberately oversized native path: framing acceptance is not a file grant.
    }
}
