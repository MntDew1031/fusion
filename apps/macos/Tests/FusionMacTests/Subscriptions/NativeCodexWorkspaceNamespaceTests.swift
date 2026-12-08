import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexWorkspaceNamespaceTests: XCTestCase {
    func testDeclaredFusionNamespacePreservesExistingFunctionNameAndRawArguments() throws {
        let fixture = try Fixture(namespace: "fusion")
        let raw = #"{ "path" : "e\u0301/😀.txt" }"#
        let frame = Data("{\"id\":0,\"method\":\"item/tool/call\",\"params\":{\"threadId\":\"thread\",\"turnId\":\"turn\",\"callId\":\"call\",\"namespace\":\"fusion\",\"tool\":\"fusion_readFile\",\"arguments\":\(raw)}}".utf8)
        let call = try NativeCodexWorkspaceCall.decode(frame, scope: fixture.scope, catalog: fixture.catalog, namespace: "fusion")
        XCTAssertEqual(call.nativeToolName, "readFile")
        XCTAssertEqual(call.argumentsJSON, Data(raw.utf8))
        XCTAssertEqual(call.identity.rpc, .integer(0))
        XCTAssertEqual(call.identity.scope, fixture.scope)
    }

    func testCallbackMustMatchExplicitNamespaceWithoutFallback() throws {
        let fixture = try Fixture(namespace: "fusion")
        let invalid: [Any?] = [nil, NSNull(), "", "foreign", "Fusion", "fusion.extra", true, ["fusion"]]
        for value in invalid {
            XCTAssertThrowsError(try NativeCodexWorkspaceCall.decode(fixture.callback(namespace: value),
                scope: fixture.scope, catalog: fixture.catalog, namespace: "fusion"), String(describing: value))
        }
        for name in ["readFile", "fusion.readFile", "exec_command", "fusion_createFile"] {
            XCTAssertThrowsError(try NativeCodexWorkspaceCall.decode(fixture.callback(namespace: "fusion", tool: name),
                scope: fixture.scope, catalog: fixture.catalog, namespace: "fusion"), name)
        }
    }

    func testFlatDefaultRemainsExplicitlyUnnamespaced() throws {
        let fixture = try Fixture(namespace: nil)
        let absent: [Any?] = [nil, NSNull()]
        for value in absent {
            XCTAssertNoThrow(try NativeCodexWorkspaceCall.decode(fixture.callback(namespace: value), scope: fixture.scope, catalog: fixture.catalog))
        }
        XCTAssertThrowsError(try NativeCodexWorkspaceCall.decode(fixture.callback(namespace: "fusion"), scope: fixture.scope, catalog: fixture.catalog))
        for namespace in ["", "other", "Fusion", "fusion.extra"] {
            XCTAssertThrowsError(try NativeCodexWorkspaceCall.decode(fixture.callback(namespace: namespace),
                scope: fixture.scope, catalog: fixture.catalog, namespace: namespace))
            XCTAssertThrowsError(try NativeCodexWorkspaceSession(scope: fixture.scope, catalog: fixture.catalog, maximumCalls: 1, namespace: namespace))
        }
    }

    func testStartedItemsMustMatchDeclaredNamespace() throws {
        for namespace in [String?.none, "fusion"] {
            let invalid: [Any?] = namespace == nil ? ["fusion", "foreign", true] : [nil, NSNull(), "foreign", true]
            for value in invalid {
                var fixture = try Fixture(namespace: namespace)
                try fixture.startTurn()
                XCTAssertThrowsError(try fixture.session.receive(fixture.event("item/started", ["item": fixture.item(namespace: value)])))
                XCTAssertEqual(fixture.session.callCount, 0)
            }
        }
    }

    func testCompletedMirrorsMustKeepNamespaceAndArgumentsAfterPublication() throws {
        for defect in ["missing", "null", "foreign", "arguments", "tool"] {
            var fixture = try Fixture(namespace: "fusion")
            try fixture.publish()
            var completed = fixture.completed()
            switch defect {
            case "missing": completed.removeValue(forKey: "namespace")
            case "null": completed["namespace"] = NSNull()
            case "foreign": completed["namespace"] = "foreign"
            case "arguments": completed["arguments"] = ["path": "other.txt"]
            default: completed["tool"] = "exec_command"
            }
            XCTAssertThrowsError(try fixture.session.receive(fixture.event("item/completed", ["item": completed])), defect)
            XCTAssertNoThrow(try fixture.session.receive(fixture.event("item/completed", ["item": fixture.completed()])))
        }
    }

    func testValidDeclaredAndFlatSessionsRetainTheirOwnNamespaceContract() throws {
        for namespace in [String?.none, "fusion"] {
            var fixture = try Fixture(namespace: namespace)
            try fixture.publish()
            XCTAssertEqual(fixture.session.callCount, 1)
            XCTAssertNoThrow(try fixture.session.receive(fixture.event("item/completed", ["item": fixture.completed()])))
        }
    }

    private struct Fixture {
        let scope: NativeSubscriptionVendorScope
        let catalog: NativeSubscriptionToolCatalog
        let namespace: String?
        let configuration: NativeWorkspaceConfiguration
        let fence: NativeWorkspacePublicationFence
        var session: NativeCodexWorkspaceSession
        let output = "Synthetic native read failure"
        init(namespace: String?) throws {
            self.namespace = namespace
            scope = .codex(session: UUID(), thread: try .init("thread"), turn: try .init("turn"))
            configuration = try .init(grantID: UUID().uuidString.lowercased(), tools: ["readFile"])
            catalog = try .init(configuration: configuration)
            fence = .init(configuration: configuration)
            session = try .init(scope: scope, catalog: catalog, maximumCalls: 1, namespace: namespace)
        }
        func callback(namespace: Any?, tool: String = "fusion_readFile") throws -> Data {
            var params: [String: Any] = ["threadId": "thread", "turnId": "turn", "callId": "call", "tool": tool, "arguments": ["path": "file.txt"]]
            params["namespace"] = namespace
            return try JSONSerialization.data(withJSONObject: ["id": 0, "method": "item/tool/call", "params": params])
        }
        func item(namespace: Any?) -> [String: Any] {
            var item: [String: Any] = ["type": "dynamicToolCall", "id": "call", "tool": "fusion_readFile", "arguments": ["path": "file.txt"],
                "status": "inProgress", "contentItems": NSNull(), "success": NSNull()]
            item["namespace"] = namespace
            return item
        }
        func completed() -> [String: Any] {
            var item = item(namespace: namespace)
            item["status"] = "failed"; item["success"] = false
            item["contentItems"] = [["type": "inputText", "text": output]]
            return item
        }
        func event(_ method: String, _ fields: [String: Any]) throws -> Data {
            var params = fields; params["threadId"] = "thread"; params["turnId"] = "turn"
            return try JSONSerialization.data(withJSONObject: ["method": method, "params": params])
        }
        mutating func startTurn() throws {
            _ = try session.receive(event("turn/started", ["turn": ["id": "turn", "status": "inProgress"]]))
        }
        mutating func publish() throws {
            try startTurn()
            _ = try session.receive(event("item/started", ["item": item(namespace: namespace)]))
            let vendor = try session.reserve(callback(namespace: namespace))
            let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: configuration.grantId,
                toolName: "readFile", arguments: .init(path: "file.txt"))
            let projection = try NativeSubscriptionToolProjection.make(call: call,
                result: .init(success: false, output: output, publicationFence: fence), configuration: configuration,
                expectedPublicationFence: fence, strategy: .nativeReceiptText)
            let reply = try NativeSubscriptionPreparedReply.encode(identity: vendor.identity, projection: projection)
            let admission = NativeSubscriptionPublicationAdmission(cancellation: .init(fence: fence, deadline: ContinuousClock.now.advanced(by: .seconds(10))))
            try session.prepared(reply); try session.publishing(reply, admission); try admission.perform {}
        }
    }
}
