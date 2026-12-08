import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexWorkspaceToolSpecificationsTests: XCTestCase {
    func testFixedFourSchemasExposeOnlyNativeReadFieldsAndBounds() throws {
        let specifications = NativeCodexWorkspaceToolSpecifications.specifications(catalog: try catalog(NativeSubscriptionToolCatalog.readNames))
        XCTAssertEqual(specifications.compactMap { $0["name"] as? String },
            ["fusion_listDirectory", "fusion_readFile", "fusion_readFileRange", "fusion_searchFiles"])
        for specification in specifications {
            XCTAssertEqual(specification["type"] as? String, "function")
            XCTAssertEqual(specification["deferLoading"] as? Bool, false)
            XCTAssertFalse(try XCTUnwrap(specification["description"] as? String).isEmpty)
            let schema = try XCTUnwrap(specification["inputSchema"] as? [String: Any])
            XCTAssertEqual(schema["type"] as? String, "object")
            XCTAssertEqual(schema["additionalProperties"] as? Bool, false)
            let properties = try XCTUnwrap(schema["properties"] as? [String: [String: Any]])
            let required = try XCTUnwrap(schema["required"] as? [String])
            XCTAssertEqual(properties["path"]?["type"] as? String, "string")
            XCTAssertEqual(properties["path"]?["maxLength"] as? Int, 1024)
            switch specification["name"] as? String {
            case "fusion_readFileRange":
                XCTAssertEqual(Set(properties.keys), ["path", "startLine", "maxLines"])
                XCTAssertEqual(Set(required), ["path", "startLine", "maxLines"])
                XCTAssertEqual(properties["startLine"]?["type"] as? String, "integer")
                XCTAssertEqual(properties["startLine"]?["minimum"] as? Int, 1)
                XCTAssertEqual(properties["startLine"]?["maximum"] as? Int, 262145)
                XCTAssertEqual(properties["maxLines"]?["type"] as? String, "integer")
                XCTAssertEqual(properties["maxLines"]?["minimum"] as? Int, 1)
                XCTAssertEqual(properties["maxLines"]?["maximum"] as? Int, 200)
            case "fusion_searchFiles":
                XCTAssertEqual(Set(properties.keys), ["path", "query"])
                XCTAssertEqual(Set(required), ["path", "query"])
                XCTAssertEqual(properties["query"]?["type"] as? String, "string")
                XCTAssertEqual(properties["query"]?["minLength"] as? Int, 1)
                XCTAssertEqual(properties["query"]?["maxLength"] as? Int, 256)
            default:
                XCTAssertEqual(Set(properties.keys), ["path"])
                XCTAssertEqual(required, ["path"])
            }
        }
    }

    func testGrantIntersectionCannotAdvertiseMutationsCommandsOrForeignTools() throws {
        let granted = ["runCommand", "searchFiles", "createFile", "readFile", "movePath"]
        let subset = try catalog(granted)
        let schemas = NativeCodexWorkspaceToolSpecifications.specifications(catalog: subset)
        XCTAssertEqual(schemas.compactMap { $0["name"] as? String }, ["fusion_readFile", "fusion_searchFiles"])
        XCTAssertThrowsError(try catalog(["createFile", "runCommand"]))
        XCTAssertThrowsError(try catalog(["foreign_readFile"]))
        let scope = try scope()
        XCTAssertThrowsError(try NativeCodexWorkspaceCall.decode(callback(tool: "listDirectory", arguments: ["path": "."]), scope: scope, catalog: subset))
        for tool in ["createFile", "runCommand", "foreign_readFile"] {
            XCTAssertThrowsError(try NativeCodexWorkspaceCall.decode(callback(tool: tool, arguments: ["path": "a"]), scope: scope, catalog: subset))
        }
    }

    func testAllFourNativeArgumentShapesAndInclusiveRangeBoundsAreAccepted() throws {
        for (tool, arguments) in validArguments {
            XCTAssertNoThrow(try NativeCodexWorkspaceToolSpecifications.validateArguments(arguments, tool: tool), tool)
        }
        XCTAssertNoThrow(try NativeCodexWorkspaceToolSpecifications.validateArguments(
            ["path": "file.txt", "startLine": 262145, "maxLines": 200], tool: "readFileRange"))
    }

    func testUnknownNullAndMismatchedFieldsAreRejectedForEveryReadTool() throws {
        for (tool, arguments) in validArguments {
            let additions: [[String: Any]] = [["unexpected": "value"], ["unexpected": NSNull()], ["text": "injected write"], ["command": "injected command"]]
            for addition in additions {
                var invalid = arguments
                invalid.merge(addition) { _, new in new }
                XCTAssertThrowsError(try NativeCodexWorkspaceToolSpecifications.validateArguments(invalid, tool: tool), tool)
            }
            for field in arguments.keys {
                var invalid = arguments; invalid[field] = NSNull()
                XCTAssertThrowsError(try NativeCodexWorkspaceToolSpecifications.validateArguments(invalid, tool: tool), "\(tool).\(field) null")
                invalid.removeValue(forKey: field)
                XCTAssertThrowsError(try NativeCodexWorkspaceToolSpecifications.validateArguments(invalid, tool: tool), "\(tool).\(field) missing")
            }
            XCTAssertThrowsError(try NativeCodexWorkspaceToolSpecifications.validateArguments(NSNull(), tool: tool))
            XCTAssertThrowsError(try NativeCodexWorkspaceToolSpecifications.validateArguments([], tool: tool))
        }
        XCTAssertThrowsError(try NativeCodexWorkspaceToolSpecifications.validateArguments(["path": "a", "query": "x"], tool: "readFile"))
        XCTAssertThrowsError(try NativeCodexWorkspaceToolSpecifications.validateArguments(["path": "a", "startLine": 1, "maxLines": 2], tool: "searchFiles"))
        XCTAssertThrowsError(try NativeCodexWorkspaceToolSpecifications.validateArguments(["path": "a", "query": "x"], tool: "readFileRange"))
    }

    func testRangeRejectsBooleansFractionsStringsAndOutOfBoundsValues() throws {
        for field in ["startLine", "maxLines"] {
            let upper = field == "startLine" ? 262145 : 200
            let invalid: [Any] = [true, false, 1.5, "1", 0, -1, upper + 1, NSNull()]
            for value in invalid {
                var arguments: [String: Any] = ["path": "file.txt", "startLine": 1, "maxLines": 2]
                arguments[field] = value
                XCTAssertThrowsError(try NativeCodexWorkspaceToolSpecifications.validateArguments(arguments, tool: "readFileRange"), "\(field): \(value)")
            }
        }
    }

    func testNativeUnicodeByteLimitsRemainStricterThanSchemaCharacterLimits() throws {
        let path = String(repeating: "é", count: 512)
        XCTAssertEqual(path.utf8.count, 1024)
        XCTAssertNoThrow(try NativeCodexWorkspaceToolSpecifications.validateArguments(["path": path], tool: "readFile"))
        XCTAssertThrowsError(try NativeCodexWorkspaceToolSpecifications.validateArguments(["path": path + "é"], tool: "readFile"))
        let query = String(repeating: "😀", count: 64)
        XCTAssertEqual(query.utf8.count, 256)
        XCTAssertNoThrow(try NativeCodexWorkspaceToolSpecifications.validateArguments(["path": ".", "query": query], tool: "searchFiles"))
        XCTAssertThrowsError(try NativeCodexWorkspaceToolSpecifications.validateArguments(["path": ".", "query": query + "😀"], tool: "searchFiles"))
        for query in ["", "line\nbreak", "zero\0byte", "format\u{200b}hidden"] {
            XCTAssertThrowsError(try NativeCodexWorkspaceToolSpecifications.validateArguments(["path": ".", "query": query], tool: "searchFiles"))
        }
        for path in ["", "/absolute", "../outside", "a/../outside", "a//b", "a\\b", "hidden\u{200b}path"] {
            XCTAssertThrowsError(try NativeCodexWorkspaceToolSpecifications.validateArguments(["path": path], tool: "listDirectory"))
        }
        XCTAssertThrowsError(try NativeCodexWorkspaceToolSpecifications.validateArguments(["path": "."], tool: "readFile"))
    }

    func testSessionRejectsChangedQueryAndRangeBetweenStartedItemAndCallback() throws {
        for (tool, original, changed) in alteredArguments {
            var session = try session(tool: tool)
            _ = try session.receive(event("turn/started", ["turn": ["id": "turn", "status": "inProgress"]]))
            _ = try session.receive(event("item/started", ["item": startedItem(tool: tool, arguments: original)]))
            XCTAssertThrowsError(try session.reserve(callback(tool: tool, arguments: changed)), tool)
            XCTAssertEqual(session.callCount, 0)
            XCTAssertNoThrow(try session.reserve(callback(tool: tool, arguments: original)), "Rejected mismatch must not consume the valid call")
        }
    }

    func testCompletedMirrorsPreserveQueryAndRangeAfterExactPublicationAdmission() throws {
        for (tool, arguments, changed) in alteredArguments {
            let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: [tool])
            let fence = NativeWorkspacePublicationFence(configuration: configuration)
            var session = try NativeCodexWorkspaceSession(scope: scope(), catalog: NativeSubscriptionToolCatalog(configuration: configuration), maximumCalls: 1)
            _ = try session.receive(event("turn/started", ["turn": ["id": "turn", "status": "inProgress"]]))
            _ = try session.receive(event("item/started", ["item": startedItem(tool: tool, arguments: arguments)]))
            let vendor = try session.reserve(callback(tool: tool, arguments: arguments))
            let nativeArguments = try JSONDecoder().decode(NativeWorkspaceToolArguments.self, from: vendor.argumentsJSON)
            let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: configuration.grantId, toolName: tool, arguments: nativeArguments)
            // A bounded native failure receipt exercises identity/publication
            // mirrors without pretending to be a real filesystem success.
            let result = NativeWorkspaceToolResult(success: false, output: "Synthetic native read failure", publicationFence: fence)
            let projection = try NativeSubscriptionToolProjection.make(call: call, result: result, configuration: configuration,
                expectedPublicationFence: fence, strategy: .nativeReceiptText)
            let reply = try NativeSubscriptionPreparedReply.encode(identity: vendor.identity, projection: projection)
            let admission = NativeSubscriptionPublicationAdmission(cancellation: .init(fence: fence, deadline: ContinuousClock.now.advanced(by: .seconds(10))))
            try session.prepared(reply); try session.publishing(reply, admission); try admission.perform {}
            var mirror = startedItem(tool: tool, arguments: changed)
            mirror["status"] = "failed"; mirror["success"] = false
            mirror["contentItems"] = [["type": "inputText", "text": result.output]]
            XCTAssertThrowsError(try session.receive(event("item/completed", ["item": mirror])), tool)
            mirror["arguments"] = arguments
            XCTAssertNoThrow(try session.receive(event("item/completed", ["item": mirror])), "Exact mirror remains valid")
        }
    }

    private var validArguments: [(String, [String: Any])] {
        [("listDirectory", ["path": "."]), ("readFile", ["path": "src/file.swift"]),
         ("readFileRange", ["path": "src/file.swift", "startLine": 1, "maxLines": 2]),
         ("searchFiles", ["path": ".", "query": "needle"])]
    }
    private var alteredArguments: [(String, [String: Any], [String: Any])] {
        [("searchFiles", ["path": ".", "query": "é"], ["path": ".", "query": "e\u{301}"]),
         ("readFileRange", ["path": "file.txt", "startLine": 1, "maxLines": 2], ["path": "file.txt", "startLine": 2, "maxLines": 2]),
         ("readFileRange", ["path": "file.txt", "startLine": 1, "maxLines": 2], ["path": "file.txt", "startLine": 1, "maxLines": 3])]
    }
    private func catalog(_ tools: [String]) throws -> NativeSubscriptionToolCatalog {
        try .init(configuration: .init(grantID: UUID().uuidString.lowercased(), tools: tools))
    }
    private func scope() throws -> NativeSubscriptionVendorScope {
        .codex(session: UUID(), thread: try .init("thread"), turn: try .init("turn"))
    }
    private func session(tool: String) throws -> NativeCodexWorkspaceSession {
        try .init(scope: scope(), catalog: catalog([tool]), maximumCalls: 1)
    }
    private func callback(tool: String, arguments: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["id": 0, "method": "item/tool/call", "params": ["threadId": "thread", "turnId": "turn", "callId": "call", "tool": "fusion_" + tool, "arguments": arguments]])
    }
    private func startedItem(tool: String, arguments: [String: Any]) -> [String: Any] {
        ["type": "dynamicToolCall", "id": "call", "tool": "fusion_" + tool, "namespace": NSNull(), "arguments": arguments,
         "status": "inProgress", "contentItems": NSNull(), "success": NSNull()]
    }
    private func event(_ method: String, _ fields: [String: Any]) throws -> Data {
        var params = fields; params["threadId"] = "thread"; params["turnId"] = "turn"
        return try JSONSerialization.data(withJSONObject: ["method": method, "params": params])
    }
}
