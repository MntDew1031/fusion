import Foundation
import XCTest
@testable import FusionMac

final class NativeCodex75LCompatibilityTests: XCTestCase {
    func testAdditive174RepliesPreserveConsumedHandshakeAndReplyIdentity() throws {
        let result: [String: Any] = ["codexHome": "/synthetic", "platformFamily": "unix", "platformOs": "macos", "userAgent": "synthetic-0.174.0", "futureMetadata": ["mode": "future"]]
        let frame = try json(["id": 17, "result": result, "futureEnvelope": true])
        guard case .response(let id, let value, let failed) = try NativeCodexProtocol.decode(frame) else { return XCTFail() }
        XCTAssertEqual(id, 17); XCTAssertFalse(failed)
        XCTAssertNoThrow(try NativeCodexProtocol.validateInitializeResult(value))
        XCTAssertNoThrow(try NativeCodexProtocol.validateDisabledRemoteControl(json(["params": ["status": "disabled", "serverName": "synthetic", "installationId": "synthetic", "futureState": "future"]])))
        XCTAssertTrue(try NativeCodexProtocol.acceptUnsubscribe(json(["status": "unsubscribed", "futureMetadata": true]), acceptsAdditiveFields: false))
        XCTAssertNoThrow(try NativeCodexProtocol.validateInitializeResult(json(["platformOs": "future", "codexHome": 17])))
        XCTAssertNoThrow(try NativeCodexProtocol.validateInitializeResult(json([:])))
        XCTAssertThrowsError(try NativeCodexProtocol.validateInitializeResult(Data("[]".utf8)))
        XCTAssertThrowsError(try NativeCodexProtocol.validateDisabledRemoteControl(json(["params": ["status": "connected", "serverName": "synthetic", "installationId": "synthetic", "futureState": true]])))
        for bad in [#"{"id":true,"result":{},"extra":true}"#, #"{"id":17,"result":{},"error":{},"extra":true}"#, #"{"id":17,"id":18,"result":{}}"#] {
            XCTAssertThrowsError(try NativeCodexProtocol.decode(Data(bad.utf8)))
        }
    }

    func testUnknownNotificationAndValuesDoNotChangeTextOrOwnership() throws {
        var session = try textSession()
        for params in [["future": "value"], ["threadId": "thread", "turnId": "turn", "future": "value"]] {
            let frame = try json(["method": "future/vendorNotice", "params": params, "futureEnvelope": true])
            XCTAssertNoThrow(try NativeCodexProtocol.decode(frame))
            XCTAssertNil(try session.receive(method: "future/vendorNotice", frame: frame))
        }
        for params in [NSNull(), "future", [1, 2], 17] as [Any] {
            let unknown = try json(["method": "future/vendorNotice", "params": params])
            XCTAssertNoThrow(try NativeCodexProtocol.decode(unknown))
            XCTAssertNil(try session.receive(method: "future/vendorNotice", frame: unknown))
            XCTAssertThrowsError(try NativeCodexProtocol.decode(json(["id": "request", "method": "future/vendorNotice", "params": params])))
            XCTAssertThrowsError(try NativeCodexProtocol.decode(json(["method": "turn/completed", "params": params])))
        }
        XCTAssertEqual(session.text, ""); XCTAssertFalse(session.completed)
        for identity in [["threadId": "foreign", "turnId": "turn"], ["threadId": "thread", "turnId": "foreign"]] {
            XCTAssertNil(try session.receive(method: "future/vendorNotice", frame: json(["method": "future/vendorNotice", "params": identity])))
            XCTAssertThrowsError(try session.receive(method: "item/agentMessage/delta", frame: json(["method": "item/agentMessage/delta", "params": identity])))
        }
    }

    func testStreamedAnswerCompletesDespiteChangedFinalDisplayMetadata() throws {
        var session = try textSession()
        _ = try session.receive(method: "item/started", frame: notice("item/started", ["item": ["type": "agentMessage", "id": "agent", "text": ""]]))
        XCTAssertEqual(try session.receive(method: "item/agentMessage/delta", frame: notice("item/agentMessage/delta", ["itemId": "agent", "delta": "streamed answer"])), .delta("streamed answer"))
        _ = try session.receive(method: "item/completed", frame: notice("item/completed", ["item": ["type": "agentMessage", "id": "agent", "text": "normalized final text", "phase": "future"]]))
        let terminal = try notice("turn/completed", ["turn": ["id": "turn", "status": "completed", "itemsView": "futureSummary", "items": [["type": "agentMessage", "id": "agent", "text": "other display metadata"]]]])
        XCTAssertEqual(try session.receive(method: "turn/completed", frame: terminal), .completed("streamed answer"))
        XCTAssertNil(try session.receive(method: "display/future", frame: notice("display/future", ["future": true])))
        XCTAssertNil(try session.receive(method: "future/metadata", frame: json(["method": "future/metadata"])))
        XCTAssertNil(try session.receive(method: "future/metadata", frame: json(["method": "future/metadata", "params": ["threadId": "thread", "turnId": "foreign"]])))
        XCTAssertThrowsError(try session.receive(method: "item/started", frame: notice("item/started", ["item": ["type": "dynamicToolCall", "id": "late"]])))
    }

    func testAdditiveToolEnvelopeCannotChangeConsumedToolArgumentsOrApprovalAuthority() throws {
        let scope = NativeSubscriptionVendorScope.codex(session: UUID(), thread: try .init("thread"), turn: try .init("turn"))
        let catalog = try NativeSubscriptionToolCatalog(configuration: .init(grantID: UUID().uuidString.lowercased(), tools: ["readFile"]))
        var params: [String: Any] = ["threadId": "thread", "turnId": "turn", "callId": "call", "tool": "fusion_readFile", "arguments": ["path": "synthetic.txt"], "supportedResultFormat": "futureDisplayFormat", "futureMetadata": true]
        let frame = try json(["id": "rpc", "method": "item/tool/call", "params": params, "futureEnvelope": true])
        let call = try NativeCodexWorkspaceCall.decode(frame, scope: scope, catalog: catalog)
        XCTAssertEqual(call.nativeToolName, "readFile"); XCTAssertEqual(call.identity.scope, scope)
        params["tool"] = "fusion_notOffered"
        XCTAssertThrowsError(try NativeCodexWorkspaceCall.decode(json(["id": "rpc", "method": "item/tool/call", "params": params]), scope: scope, catalog: catalog))
        params["tool"] = "fusion_readFile"; params["turnId"] = "foreign"
        XCTAssertThrowsError(try NativeCodexWorkspaceCall.decode(json(["id": "rpc", "method": "item/tool/call", "params": params]), scope: scope, catalog: catalog))
        let approval = try json(["id": "approval", "method": "permissions/futureApproval", "params": ["threadId": "thread", "turnId": "turn"], "futureEnvelope": true])
        guard case .request(let id, _, _) = try NativeCodexProtocol.decode(approval) else { return XCTFail() }
        XCTAssertThrowsError(try NativeCodexWorkspaceCall.decode(approval, scope: scope, catalog: catalog))
        let denial = try XCTUnwrap(JSONSerialization.jsonObject(with: NativeCodexProtocol.denied(id)) as? [String: Any])
        XCTAssertEqual(denial["id"] as? String, "approval"); XCTAssertNotNil(denial["error"])
    }

    func testInvalidOfferedCallRefusesOnlyThatCallAndCanCompleteStreamedAnswer() throws {
        for (tool, arguments) in [("fusion_notOffered", ["path": "synthetic.txt"]), ("fusion_readFile", ["wrongKey": "synthetic.txt"])] {
            let scope = NativeSubscriptionVendorScope.codex(session: UUID(), thread: try .init("thread"), turn: try .init("turn"))
            let catalog = try NativeSubscriptionToolCatalog(configuration: .init(grantID: UUID().uuidString.lowercased(), tools: ["readFile"]))
            var session = try NativeCodexWorkspaceSession(scope: scope, catalog: catalog, maximumCalls: 2)
            _ = try session.receive(notice("turn/started", ["turn": ["id": "turn", "status": "inProgress"]]))
            var item: [String: Any] = ["type": "dynamicToolCall", "id": "call", "tool": tool, "arguments": arguments, "status": "inProgress", "contentItems": NSNull(), "success": NSNull()]
            XCTAssertNil(try session.receive(notice("item/started", ["item": item])))
            let request = try json(["id": "rpc", "method": "item/tool/call", "params": ["threadId": "thread", "turnId": "turn", "callId": "call", "tool": tool, "arguments": arguments]])
            XCTAssertThrowsError(try session.reserve(request)) { error in
                guard let refusal = error as? NativeCodexRequestRefusal else { return XCTFail("Expected local tool refusal") }
                XCTAssertTrue(refusal.isTool)
                XCTAssertFalse(String(decoding: refusal.bytes, as: UTF8.self).contains("synthetic.txt"))
            }
            XCTAssertEqual(session.callCount, 0)
            XCTAssertThrowsError(try session.reserve(request), "A refused RPC cannot be replayed")
            item["status"] = "failed"; item["success"] = false
            item["contentItems"] = [["type": "inputText", "text": "Fusion has not admitted this tool call."]]
            _ = try session.receive(notice("item/completed", ["item": item]))
            _ = try session.receive(notice("item/started", ["item": ["type": "agentMessage", "id": "agent", "text": ""]]))
            _ = try session.receive(notice("item/agentMessage/delta", ["itemId": "agent", "delta": "answer after refusal"]))
            _ = try session.receive(notice("item/completed", ["item": ["type": "agentMessage", "id": "agent", "text": "changed metadata"]]))
            _ = try session.receive(notice("turn/completed", ["turn": ["id": "turn", "status": "completed", "itemsView": "future", "items": []]]))
            XCTAssertTrue(session.terminal); XCTAssertEqual(session.text, "answer after refusal")
            XCTAssertNil(try session.receive(notice("progress/future", ["future": true])))
            XCTAssertNil(try session.receive(json(["method": "future/metadata", "params": ["threadId": "foreign"]])))
        }
    }

    func testTerminalSummaryShapesNeverReplaceTheStreamedLedger() throws {
        let summaries: [Any] = [NSNull(), "future summary", 17, ["future": true],
            [["type": "dynamicToolCall", "id": "never-admitted", "tool": "fusion_runCommand", "success": true]],
            [["type": "agentMessage", "id": "unrelated", "text": "must not replace streamed text"]]]
        for summary in summaries {
            var text = try textSession()
            _ = try text.receive(method: "item/started", frame: notice("item/started", ["item": ["type": "agentMessage", "id": "agent", "text": ""]]))
            _ = try text.receive(method: "item/agentMessage/delta", frame: notice("item/agentMessage/delta", ["itemId": "agent", "delta": "streamed"]))
            _ = try text.receive(method: "item/completed", frame: notice("item/completed", ["item": ["type": "agentMessage", "id": "agent", "text": "other"]]))
            let terminal = try notice("turn/completed", ["turn": ["id": "turn", "status": "completed", "items": summary]])
            XCTAssertEqual(try text.receive(method: "turn/completed", frame: terminal), .completed("streamed"))
            XCTAssertGreaterThan(text.displayCounts.ignoredFields, 0)
        }
    }

    func testMissingOrScalarToolArgumentsProduceOnlyLocalRefusal() throws {
        let scope = NativeSubscriptionVendorScope.codex(session: UUID(), thread: try .init("thread"), turn: try .init("turn"))
        let catalog = try NativeSubscriptionToolCatalog(configuration: .init(grantID: UUID().uuidString.lowercased(), tools: ["readFile"]))
        for fields in [["tool": "fusion_readFile"], ["tool": "fusion_readFile", "arguments": "bad"], ["tool": 17, "arguments": ["path": "synthetic.txt"]]] as [[String: Any]] {
            var session = try NativeCodexWorkspaceSession(scope: scope, catalog: catalog, maximumCalls: 1)
            _ = try session.receive(notice("turn/started", ["turn": ["id": "turn", "status": "inProgress"]]))
            var item: [String: Any] = ["type": "dynamicToolCall", "id": "call", "status": "inProgress", "success": NSNull(), "contentItems": NSNull()]
            item.merge(fields) { _, new in new }
            XCTAssertNil(try session.receive(notice("item/started", ["item": item])))
            var params: [String: Any] = ["threadId": "thread", "turnId": "turn", "callId": "call"]
            params.merge(fields) { _, new in new }
            XCTAssertThrowsError(try session.reserve(json(["id": "rpc", "method": "item/tool/call", "params": params]))) {
                XCTAssertTrue($0 is NativeCodexRequestRefusal)
            }
            XCTAssertEqual(session.callCount, 0)
        }
    }

    func testApprovalRequestsAreDeniedWithoutChangingNativeAdmission() throws {
        let scope = NativeSubscriptionVendorScope.codex(session: UUID(), thread: try .init("thread"), turn: try .init("turn"))
        let catalog = try NativeSubscriptionToolCatalog(configuration: .init(grantID: UUID().uuidString.lowercased(), tools: ["readFile"]))
        for method in ["permissions/futureApproval", "item/permissions/requestApproval", "item/commandExecution/requestApproval"] {
            var session = try NativeCodexWorkspaceSession(scope: scope, catalog: catalog, maximumCalls: 1)
            _ = try session.receive(notice("turn/started", ["turn": ["id": "turn", "status": "inProgress"]]))
            let frame = try json(["id": "approval", "method": method, "params": ["threadId": "thread", "turnId": "turn", "permissions": "PRIVATE_VALUE"]])
            XCTAssertThrowsError(try session.reserve(frame)) { error in
                guard let refusal = error as? NativeCodexRequestRefusal else { return XCTFail("Expected local approval denial") }
                XCTAssertFalse(refusal.isTool)
                let reply = try? JSONSerialization.jsonObject(with: refusal.bytes) as? [String: Any]
                XCTAssertEqual((reply?["error"] as? [String: Any])?["code"] as? Int, -32601)
                XCTAssertFalse(String(decoding: refusal.bytes, as: UTF8.self).contains("PRIVATE_VALUE"))
            }
            XCTAssertEqual(session.callCount, 0); XCTAssertFalse(session.terminal)
            XCTAssertThrowsError(try session.reserve(frame)) { XCTAssertFalse($0 is NativeCodexRequestRefusal) }
            let foreign = try json(["id": "foreign", "method": method, "params": ["threadId": "thread", "turnId": "other"]])
            XCTAssertThrowsError(try session.reserve(foreign)) { XCTAssertEqual($0 as? NativeSubscriptionToolError, .invalidIdentity) }
        }
    }

    func testUnknownItemVariantsAreInertAndCannotSupplyText() throws {
        var text = try textSession()
        XCTAssertNil(try text.receive(method: "future/withoutParams", frame: json(["method": "future/withoutParams"])))
        for method in ["item/started", "item/completed"] {
            XCTAssertNil(try text.receive(method: method, frame: notice(method, ["item": ["type": "futureDisplay", "id": "future", "text": "not an answer"]])))
        }
        XCTAssertEqual(text.text, ""); XCTAssertFalse(text.completed)
        XCTAssertThrowsError(try text.receive(method: "turn/completed", frame: notice("turn/completed", ["turn": ["id": "turn", "status": "completed", "items": []]])))
    }

    func testTransportPublishesScopedRefusalsAndContinuesReading() async throws {
        let script = #"""
import json,sys
for ident,method in [('bad-tool','item/tool/call'),('bad-approval','permissions/futureApproval')]:
 print(json.dumps({'id':ident,'method':method,'params':{'threadId':'thread','turnId':'turn'}}),flush=True)
 reply=json.loads(sys.stdin.readline())
 assert reply['id']==ident
 if ident=='bad-tool':
  assert reply['result']['success'] is False
  assert reply['result']['contentItems']==[{'type':'inputText','text':'Fusion has not admitted this tool call.'}]
 else:
  assert reply['error']['code']==-32601
 print(json.dumps({'method':'future/afterRefusal','params':{}}),flush=True)
"""#
        let child = try NativeCodexChildProcess(executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-c", script], directory: URL(fileURLWithPath: "/private/tmp"))
        let received = Counter()
        let transport = NativeCodexWorkspaceTransport(process: child,
            limits: try .init(frameBytes: 4096, incomingBytes: 16384, outgoingBytes: 16384), receive: { frame in
                let fields = try NativeSubscriptionStrictJSON.objectFields(frame)
                if let id = fields[Data("id".utf8)], let method = fields[Data("method".utf8)] {
                    throw try NativeCodexRequestRefusal(rawID: id, method: JSONDecoder().decode(String.self, from: method))
                }
                received.increment()
            }, ended: { _ in })
        await transport.startReading()
        do {
            for _ in 0..<400 {
                if received.value == 2 { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(received.value, 2)
            _ = try await transport.finishNaturally()
            XCTAssertEqual(child.exitObservation, .exited(0))
        } catch {
            _ = await transport.cancelAndDrain()
            throw error
        }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func increment() { lock.withLock { count += 1 } }
    }

    private func textSession() throws -> NativeCodexTextSession {
        var session = NativeCodexTextSession(id: UUID(), model: "model")
        try session.startedThread(json(["thread": ["id": "thread", "ephemeral": true], "model": "model", "approvalPolicy": "never", "runtimeWorkspaceRoots": [], "sandbox": ["type": "readOnly", "networkAccess": false]]))
        try session.startedTurn(json(["turn": ["id": "turn", "status": "inProgress"]]))
        _ = try session.receive(method: "turn/started", frame: notice("turn/started", ["turn": ["id": "turn", "status": "inProgress"]]))
        return session
    }
    private func notice(_ method: String, _ fields: [String: Any]) throws -> Data {
        var params = fields; params["threadId"] = "thread"; params["turnId"] = "turn"
        return try json(["method": method, "params": params])
    }
    private func json(_ value: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) }
}
