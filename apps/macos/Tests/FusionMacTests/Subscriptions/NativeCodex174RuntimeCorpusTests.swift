import CryptoKit
import Foundation
import XCTest
@testable import FusionMac

/// 0.174 public offline schemas supply key shapes; every wire value below is synthetic.
final class NativeCodex174RuntimeCorpusTests: XCTestCase {
    func test174ArchivedSchemasMatchProvenanceAndPassFullProductionProbe() throws {
        guard let path = ProcessInfo.processInfo.environment["FUSION_CODEX_174_RECORDED_SCHEMA"] else {
            throw XCTSkip("Requires the recorded offline 74W public-package schemas; never launches Codex")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        let sources = try XCTUnwrap(corpus()["sources"] as? [String: String])
        for (name, digest) in sources {
            let bytes = try Data(contentsOf: directory.appendingPathComponent(name))
            XCTAssertEqual(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(), digest, name)
        }
        try NativeCodexSchemaCompatibility.validate(directory: directory)
    }

    func test174TextLifecycleReplaysWithAdditiveDisplayAndExactTerminal() throws {
        var session = try textSession()
        let start = try notice("turn/started", shape: "turn_started", ["turn": turn(status: "inProgress")])
        XCTAssertEqual(try session.receive(method: "turn/started", frame: start), .accepted)
        var plan = try noticeObject("turn/plan/updated", shape: "plan", ["plan": [], "explanation": NSNull()])
        plan["extraDisplay"] = true
        var params = try XCTUnwrap(plan["params"] as? [String: Any]); params["futurePresentation"] = true
        plan["params"] = params
        XCTAssertNil(try session.receive(method: "turn/plan/updated", frame: json(plan)))
        let started = try notice("item/started", shape: "item_started", ["item": agent(text: ""), "startedAtMs": 1])
        XCTAssertNil(try session.receive(method: "item/started", frame: started))
        XCTAssertEqual(try session.receive(method: "item/agentMessage/delta", frame:
            notice("item/agentMessage/delta", shape: "delta", ["itemId": "agent", "delta": "synthetic answer"])), .delta("synthetic answer"))
        XCTAssertNil(try session.receive(method: "item/completed", frame:
            notice("item/completed", shape: "item_completed", ["item": agent(text: "synthetic answer"), "completedAtMs": 2])))
        var mismatched = session
        XCTAssertEqual(try mismatched.receive(method: "turn/completed", frame:
            notice("turn/completed", shape: "turn_completed", ["turn": turn(status: "completed", items: [agent(text: "altered")])])), .completed("synthetic answer"))
        XCTAssertEqual(try session.receive(method: "turn/completed", frame:
            notice("turn/completed", shape: "turn_completed", ["turn": turn(status: "completed", items: [agent(text: "synthetic answer")])])), .completed("synthetic answer"))
        XCTAssertEqual(session.displayCounts.ignoredFields, 5)
    }

    func test174KnownSettingsFieldsStayClosedAgainstEnvironmentAndPermissionChanges() throws {
        for environments in [NSNull(), []] as [Any] {
            var session = try textSession(startTurn: false)
            var values = try settings(); values["environments"] = environments
            XCTAssertNil(try session.receive(method: "thread/settings/updated", frame:
                notice("thread/settings/updated", shape: "settings_params", ["threadSettings": values])))
        }
        for (key, value) in [
            ("environments", [["id": "foreign"]]), ("disabledPluginIds", ["unexpected"]),
            ("approvalPolicy", "on-request"), ("activePermissionProfile", ["id": "foreign"]),
            ("sandboxPolicy", ["type": "readOnly", "networkAccess": true])
        ] as [(String, Any)] {
            var session = try textSession(startTurn: false)
            var values = try settings(); values[key] = value
            XCTAssertThrowsError(try session.receive(method: "thread/settings/updated", frame:
                notice("thread/settings/updated", shape: "settings_params", ["threadSettings": values])), key)
        }
    }

    func test174ToolRequestAndReceiptPreserveScopeAndPublicationFence() throws {
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: ["readFile"])
        let catalog = try NativeSubscriptionToolCatalog(configuration: configuration)
        let scope = NativeSubscriptionVendorScope.codex(session: UUID(), thread: try .init("thread"), turn: try .init("turn"))
        var session = try NativeCodexWorkspaceSession(scope: scope, catalog: catalog, maximumCalls: 1)
        _ = try session.receive(notice("turn/started", shape: "turn_started", ["turn": turn(status: "inProgress")]))
        let started = try tool(status: "inProgress")
        _ = try session.receive(notice("item/started", shape: "item_started", ["item": started, "startedAtMs": 1]))
        var params = try shape("tool_request", ["threadId": "thread", "turnId": "turn", "callId": "call",
            "tool": "fusion_readFile", "namespace": NSNull(), "arguments": ["path": "synthetic.txt"],
            "supportedResultFormat": "structuredContent"])
        let request = try json(["id": "rpc", "method": "item/tool/call", "params": params])
        guard case .request = try NativeCodexProtocol.decode(request) else { return XCTFail("Expected callback") }
        let call = try session.reserve(request)
        XCTAssertEqual(call.identity.scope, scope)
        for (key, value) in [("turnId", "foreign")] {
            var invalid = params; invalid[key] = value
            XCTAssertThrowsError(try NativeCodexWorkspaceCall.decode(json(["id": "other", "method": "item/tool/call", "params": invalid]), scope: scope, catalog: catalog))
        }
        params["futureAuthority"] = true
        XCTAssertNoThrow(try NativeCodexWorkspaceCall.decode(json(["id": "other", "method": "item/tool/call", "params": params]), scope: scope, catalog: catalog))

        let fence = NativeWorkspacePublicationFence(configuration: configuration)
        let body = "fixture", bytes = Data("fixture".utf8)
        let receipt = try json(["path": "synthetic.txt", "text": body, "byteCount": bytes.count,
            "sha256": SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()])
        let native = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: configuration.grantId,
            toolName: "readFile", arguments: .init(path: "synthetic.txt"))
        let projection = try NativeSubscriptionToolProjection.make(call: native,
            result: .init(success: true, output: String(decoding: receipt, as: UTF8.self), publicationFence: fence),
            configuration: configuration, expectedPublicationFence: fence, strategy: .nativeReceiptText)
        let reply = try NativeSubscriptionPreparedReply.encode(identity: call.identity, projection: projection)
        try session.prepared(reply)
        let admission = NativeSubscriptionPublicationAdmission(cancellation: .init(fence: fence,
            deadline: ContinuousClock.now.advanced(by: .seconds(10))))
        try session.publishing(reply, admission)
        let finished = try tool(status: "completed", receipt: String(decoding: projection.sourceReceiptUTF8, as: UTF8.self))
        var unwritten = session
        XCTAssertThrowsError(try unwritten.receive(notice("item/completed", shape: "item_completed", ["item": finished, "completedAtMs": 2])))
        try admission.perform {}
        XCTAssertNil(try session.receive(notice("item/completed", shape: "item_completed", ["item": finished, "completedAtMs": 2])))
        let answer = try agent(text: "synthetic answer")
        _ = try session.receive(notice("item/started", shape: "item_started", ["item": agent(text: ""), "startedAtMs": 3]))
        _ = try session.receive(notice("item/agentMessage/delta", shape: "delta", ["itemId": "agent", "delta": "synthetic answer"]))
        _ = try session.receive(notice("item/completed", shape: "item_completed", ["item": answer, "completedAtMs": 4]))
        _ = try session.receive(notice("turn/completed", shape: "turn_completed", ["turn": turn(status: "completed", items: [finished, answer])]))
        XCTAssertTrue(session.terminal); XCTAssertEqual(session.callCount, 1)
    }

    private func textSession(startTurn: Bool = true) throws -> NativeCodexTextSession {
        try NativeCodexProtocol.validateInitializeResult(json(shape("initialize", ["codexHome": "/synthetic",
            "platformFamily": "unix", "platformOs": "macos", "userAgent": "synthetic-0.174.0"])))
        var session = NativeCodexTextSession(id: UUID(), model: "model", reasoningEffort: "high", cwd: "/synthetic", modelProvider: "provider")
        let thread = try shape("thread", ["id": "thread", "ephemeral": true, "cliVersion": "0.174.0",
            "createdAt": 1, "updatedAt": 1, "cwd": "/synthetic", "modelProvider": "provider", "preview": "",
            "projectId": NSNull(), "sessionId": "session", "source": "appServer", "status": ["type": "idle"], "turns": []])
        try session.startedThread(json(shape("thread_response", ["thread": thread, "model": "model", "cwd": "/synthetic",
            "modelProvider": "provider", "approvalPolicy": "never", "approvalsReviewer": "user", "runtimeWorkspaceRoots": [],
            "sandbox": ["type": "readOnly", "networkAccess": false], "disabledPluginIds": []])))
        if startTurn { try session.startedTurn(json(shape("turn_response", ["turn": turn(status: "inProgress")]))) }
        return session
    }
    private func settings() throws -> [String: Any] {
        try shape("settings", ["cwd": "/synthetic", "approvalPolicy": "never", "approvalsReviewer": "user",
            "sandboxPolicy": ["type": "readOnly", "networkAccess": false], "activePermissionProfile": NSNull(),
            "model": "model", "modelProvider": "provider", "serviceTier": NSNull(), "effort": "high", "summary": NSNull(),
            "collaborationMode": shape("collaboration", ["mode": "default", "settings": shape("collaboration_settings",
                ["model": "model", "reasoning_effort": "high", "developer_instructions": NSNull()])]),
            "multiAgentMode": "explicitRequestOnly", "personality": "pragmatic", "disabledPluginIds": [], "environments": []])
    }
    private func turn(status: String, items: [[String: Any]] = []) throws -> [String: Any] {
        try shape("turn", ["id": "turn", "status": status, "items": items, "itemsView": "summary", "error": NSNull()])
    }
    private func agent(text: String) throws -> [String: Any] {
        try shape("agent_item", ["type": "agentMessage", "id": "agent", "text": text, "phase": "final_answer"])
    }
    private func tool(status: String, receipt: String? = nil) throws -> [String: Any] {
        try shape("tool_item", ["type": "dynamicToolCall", "id": "call", "tool": "fusion_readFile", "namespace": NSNull(),
            "arguments": ["path": "synthetic.txt"], "status": status, "durationMs": 0,
            "success": receipt.map { _ in true } as Any? ?? NSNull(),
            "contentItems": receipt.map { [["type": "inputText", "text": $0]] } as Any? ?? NSNull()])
    }
    private func notice(_ method: String, shape name: String, _ fields: [String: Any]) throws -> Data {
        let frame = try json(noticeObject(method, shape: name, fields))
        guard case .notification = try NativeCodexProtocol.decode(frame) else { throw NativeCodexTransportError.malformedFrame }
        return frame
    }
    private func noticeObject(_ method: String, shape name: String, _ fields: [String: Any]) throws -> [String: Any] {
        var values = fields; values["threadId"] = "thread"
        if ["item_started", "item_completed", "delta", "plan"].contains(name) { values["turnId"] = "turn" }
        return ["method": method, "params": try shape(name, values)]
    }
    private func shape(_ name: String, _ values: [String: Any]) throws -> [String: Any] {
        let shapes = try XCTUnwrap(corpus()["shapes"] as? [String: [String: [String]]])
        let shape = try XCTUnwrap(shapes[name]), keys = Set(values.keys)
        XCTAssertTrue(keys.isSubset(of: Set(shape["keys"] ?? [])), name)
        XCTAssertTrue(Set(shape["required"] ?? []).isSubset(of: keys), name)
        return values
    }
    private func corpus() throws -> [String: Any] {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let file = directory.appendingPathComponent("Fixtures/cli-corpus/codex/0.174.0/runtime.json")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    }
    private func json(_ value: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) }
}
