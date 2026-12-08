import Foundation
import XCTest
@testable import FusionMac

/// Key/type evidence only; all request identifiers, messages and paths are synthetic.
final class NativeCodex174AuthorityCorpusTests: XCTestCase {
    func test174PermissionAndCommandApprovalsCannotBecomeNativeCalls() throws {
        let corpus = try load(), methods = try XCTUnwrap(corpus["methods"] as? [String: String])
        let scope = NativeSubscriptionVendorScope.codex(session: UUID(), thread: try .init("thread"), turn: try .init("turn"))
        let catalog = try NativeSubscriptionToolCatalog(configuration: .init(grantID: UUID().uuidString.lowercased(), tools: ["readFile"]))
        for (index, name) in ["permissions_request", "command_approval_request"].enumerated() {
            let shape = try shape(name), keys = try XCTUnwrap(shape["keys"] as? [String])
            var params = Dictionary(uniqueKeysWithValues: keys.map { ($0, NSNull() as Any) })
            params["threadId"] = "thread"; params["turnId"] = "turn"; params["itemId"] = "item"
            params["startedAtMs"] = 1; params["cwd"] = "/synthetic"
            if name == "permissions_request" { params["permissions"] = [String: Any]() }
            else { params["kind"] = "command"; params["command"] = "synthetic command that is never executed" }
            let method = try XCTUnwrap(methods[name]), rpcID = index + 31
            let frame = try json(["id": rpcID, "method": method, "params": params])
            guard case .request(let id, let decodedMethod, _) = try NativeCodexProtocol.decode(frame) else {
                return XCTFail("Approval must retain request authority classification")
            }
            XCTAssertEqual(id, .integer(rpcID)); XCTAssertEqual(decodedMethod, method)
            XCTAssertThrowsError(try NativeCodexWorkspaceCall.decode(frame, scope: scope, catalog: catalog)) {
                XCTAssertEqual($0 as? NativeSubscriptionToolError, .unsupported)
            }
            let denial = try XCTUnwrap(JSONSerialization.jsonObject(with: NativeCodexProtocol.denied(id)) as? [String: Any])
            XCTAssertEqual(denial["id"] as? Int, rpcID)
            XCTAssertEqual((denial["error"] as? [String: Any])?["code"] as? Int, -32601)
            XCTAssertNil(denial["params"]); XCTAssertNil(denial["result"])
            XCTAssertFalse(String(describing: denial).contains("synthetic command"))
        }
        // Composed transport refusal and fixed Diagnostics are independently exercised by
        // NativeCodexTransportTests.testUnknownApprovalAndExecuteRequestsAreDeniedAndDiagnosed.
    }

    func test174InterruptShapeUsesExactProductionRequestBuilder() throws {
        let request = try NativeCodexProtocol.Request.interrupt(threadID: "thread", turnID: "turn").envelope(id: 31)
        let outer = try XCTUnwrap(JSONSerialization.jsonObject(with: request) as? [String: Any])
        let params = try XCTUnwrap(outer["params"] as? [String: Any])
        let requestShape = try shape("interrupt_request")
        XCTAssertEqual(Set(params.keys), Set(try XCTUnwrap(requestShape["keys"] as? [String])))
        XCTAssertEqual(outer["method"] as? String, "turn/interrupt")
        XCTAssertEqual(params["threadId"] as? String, "thread"); XCTAssertEqual(params["turnId"] as? String, "turn")
        XCTAssertTrue(NativeCodexProtocol.Request.interrupt(threadID: "thread", turnID: "turn").requiresGenerationAdmission)
        for invalid in ["", "line\nbreak"] {
            XCTAssertThrowsError(try NativeCodexProtocol.Request.interrupt(threadID: invalid, turnID: "turn").envelope(id: 31))
            XCTAssertThrowsError(try NativeCodexProtocol.Request.interrupt(threadID: "thread", turnID: invalid).envelope(id: 31))
        }
        XCTAssertEqual(try shape("interrupt_response")["keys"] as? [String], [])
        guard case .response(let id, let value, let failed) = try NativeCodexProtocol.decode(json(["id": 31, "result": [String: Any]()])) else {
            return XCTFail("Expected correlated response shape")
        }
        XCTAssertEqual(id, 31); XCTAssertFalse(failed)
        XCTAssertEqual((try JSONSerialization.jsonObject(with: value) as? [String: Any])?.count, 0)
    }

    func test174ErrorShapePreservesExactTurnAndClosedFailureClassification() throws {
        let errorShape = try shape("error_notification"), detailShape = try shape("turn_error")
        XCTAssertEqual(Set(try XCTUnwrap(errorShape["keys"] as? [String])), ["error", "threadId", "turnId", "willRetry"])
        let types = try XCTUnwrap(errorShape["types"] as? [String: [String]])
        XCTAssertEqual(types["willRetry"], ["boolean"])
        XCTAssertEqual(types["threadId"], ["string"]); XCTAssertEqual(types["turnId"], ["string"])
        XCTAssertTrue((detailShape["keys"] as? [String] ?? []).contains("misalignment"))
        let detail: [String: Any] = ["message": "discarded synthetic message", "codexErrorInfo": "usageLimitExceeded", "additionalDetails": NSNull()]
        var params: [String: Any] = ["error": detail, "threadId": "thread", "turnId": "turn", "willRetry": false]
        let frame = try json(["method": "error", "params": params])
        guard case .notification(let method, _) = try NativeCodexProtocol.decode(frame) else { return XCTFail() }
        XCTAssertEqual(method, "error")
        var session = try activeSession()
        XCTAssertThrowsError(try session.receive(method: "error", frame: frame)) {
            XCTAssertEqual($0 as? NativeCodexTransportError, .usageLimit)
            XCTAssertFalse(NativeCodexProtocol.isRefusal($0))
        }
        XCTAssertFalse(session.completed); XCTAssertEqual(session.text, "")
        params["turnId"] = "foreign"
        session = try activeSession()
        XCTAssertThrowsError(try session.receive(method: "error", frame: json(["method": "error", "params": params]))) {
            XCTAssertEqual($0 as? NativeCodexTransportError, .unexpectedResponse)
        }
        params["turnId"] = "turn"; params["willRetry"] = 1
        session = try activeSession()
        XCTAssertThrowsError(try session.receive(method: "error", frame: json(["method": "error", "params": params]))) {
            XCTAssertEqual($0 as? NativeCodexTransportError, .malformedFrame)
        }
        // The schema-known hint is display-only: it cannot change the closed
        // provider error label, resume a turn, or produce a successful terminal.
        for hint in [NSNull(), ["syntheticExplanation": "discarded"]] as [Any] {
            var hinted = detail; hinted["misalignment"] = hint
            params["error"] = hinted; params["willRetry"] = false
            session = try activeSession()
            XCTAssertThrowsError(try session.receive(method: "error", frame: json(["method": "error", "params": params]))) {
                XCTAssertEqual($0 as? NativeCodexTransportError, .usageLimit)
                XCTAssertFalse(NativeCodexProtocol.isRefusal($0))
            }
            XCTAssertFalse(session.completed); XCTAssertEqual(session.text, "")
        }
        var unadmitted = detail; unadmitted["futurePermission"] = true
        params["error"] = unadmitted
        session = try activeSession()
        XCTAssertThrowsError(try session.receive(method: "error", frame: json(["method": "error", "params": params]))) {
            XCTAssertEqual($0 as? NativeCodexTransportError, .usageLimit)
        }
        // Existing NativeCodexTextRuntimeTests.testErrorNotificationUsesOnlyTheClosedCodexErrorInfoLabel
        // supplies the broader provider-label, retry, malformed-frame and redaction table.
    }

    private func activeSession() throws -> NativeCodexTextSession {
        var session = NativeCodexTextSession(id: UUID(), model: "model")
        try session.startedThread(json(["thread": ["id": "thread", "ephemeral": true], "model": "model",
            "approvalPolicy": "never", "runtimeWorkspaceRoots": [], "sandbox": ["type": "readOnly", "networkAccess": false]]))
        try session.startedTurn(json(["turn": ["id": "turn", "status": "inProgress"]]))
        _ = try session.receive(method: "turn/started", frame: json(["method": "turn/started",
            "params": ["threadId": "thread", "turn": ["id": "turn", "status": "inProgress"]]]))
        return session
    }
    private func load() throws -> [String: Any] {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf:
            tests.appendingPathComponent("Fixtures/cli-corpus/codex/0.174.0/authority.json"))) as? [String: Any])
    }
    private func shape(_ name: String) throws -> [String: Any] {
        let shapes = try XCTUnwrap(load()["shapes"] as? [String: [String: Any]])
        return try XCTUnwrap(shapes[name])
    }
    private func json(_ value: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) }
}
