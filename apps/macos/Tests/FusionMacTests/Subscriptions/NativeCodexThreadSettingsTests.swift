import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexThreadSettingsTests: XCTestCase {
    func testAdditiveFieldsDoNotChangeConsumedSettings() throws {
        for location in ["params", "settings", "sandbox"] {
            var text = try textSession(acceptsAdditiveFields: true)
            var workspace = try workspaceSession(settings: text.settings)
            var details = settings()
            var p: [String: Any] = ["threadId": "thread"]
            if location == "sandbox" {
                var policy = try XCTUnwrap(details["sandboxPolicy"] as? [String: Any])
                policy["futurePermission"] = true
                details["sandboxPolicy"] = policy
            } else if location == "settings" { details["futurePermission"] = true }
            else { p["futurePermission"] = true }
            p["threadSettings"] = details
            let update = try frame("thread/settings/updated", p)
            XCTAssertNoThrow(try text.receive(method: "thread/settings/updated", frame: update), location)
            XCTAssertNoThrow(try workspace.receive(update), location)
            XCTAssertFalse(text.started); XCTAssertFalse(workspace.started)
        }
    }

    func testDisplayNoticesAcceptAdditiveFieldsWithoutChangingAuthority() throws {
        var text = try textSession()
        var workspace = try workspaceSession(settings: text.settings)
        try text.startedTurn(json(["turn": ["id": "turn", "status": "inProgress"]]))
        let start = try frame("turn/started", ["threadId": "thread", "turn": ["id": "turn", "status": "inProgress"]])
        _ = try text.receive(method: "turn/started", frame: start); _ = try workspace.receive(start)
        for (method, payload) in [
            ("turn/plan/updated", ["plan": []] as [String: Any]),
            ("display/futureNotice", ["caption": "synthetic"]),
            ("telemetry/futureNotice", ["count": 1])
        ] {
            var p = payload; p["threadId"] = "thread"; p["turnId"] = "turn"
            p["PRIVATE_KEY_MUST_NOT_BE_LOGGED"] = ["permissions": "not authority"]
            let update = try json(["method": method, "params": p, "futureEnvelope": true])
            XCTAssertNil(try text.receive(method: method, frame: update))
            XCTAssertNil(try workspace.receive(update))
        }
        XCTAssertEqual(text.text, ""); XCTAssertEqual(workspace.callCount, 0)
        XCTAssertFalse(text.completed); XCTAssertFalse(workspace.terminal)
        for method in ["item/futureExecute", "approval/future", "execute/future"] {
            let update = try frame(method, ["threadId": "thread", "turnId": "turn"])
            XCTAssertNil(try text.receive(method: method, frame: update))
            XCTAssertNil(try workspace.receive(update))
        }
        let foreign = try frame("turn/plan/updated", ["threadId": "thread", "turnId": "foreign"])
        XCTAssertThrowsError(try text.receive(method: "turn/plan/updated", frame: foreign))
        XCTAssertThrowsError(try workspace.receive(foreign))
    }

    func testAdditiveSettingsStillRejectWritableRoots() throws {
        var text = try textSession(acceptsAdditiveFields: true)
        var workspace = try workspaceSession(settings: text.settings)
        var details = settings()
        var policy = try XCTUnwrap(details["sandboxPolicy"] as? [String: Any])
        policy["writableRoots"] = ["/private/tmp"]
        details["sandboxPolicy"] = policy
        let update = try frame("thread/settings/updated", ["threadId": "thread", "threadSettings": details])
        XCTAssertThrowsError(try text.receive(method: "thread/settings/updated", frame: update))
        XCTAssertThrowsError(try workspace.receive(update))
    }

    func testPinnedSettingsBeforeTurnResponsePreservesTextAndWorkspaceLifecycle() throws {
        var text = try textSession()
        var workspace = try workspaceSession(settings: text.settings)
        let update = try frame("thread/settings/updated", params())
        XCTAssertNil(try text.receive(method: "thread/settings/updated", frame: update))
        XCTAssertNil(try workspace.receive(update))
        XCTAssertFalse(text.started); XCTAssertFalse(workspace.started)
        XCTAssertEqual(workspace.callCount, 0)
        // The report itself neither accepts the run nor permits output/tool calls.
        let premature = try frame("item/started", ["threadId": "thread", "turnId": "turn",
            "item": ["type": "agentMessage", "id": "answer", "text": ""]])
        XCTAssertThrowsError(try text.receive(method: "item/started", frame: premature))
        XCTAssertThrowsError(try workspace.receive(premature))
        try text.startedTurn(json(["turn": ["id": "turn", "status": "inProgress"]]))
        let start = try frame("turn/started", ["threadId": "thread", "turn": ["id": "turn", "status": "inProgress"]])
        XCTAssertEqual(try text.receive(method: "turn/started", frame: start), .accepted)
        XCTAssertNil(try workspace.receive(start))
        XCTAssertThrowsError(try text.receive(method: "turn/started", frame: start))
        XCTAssertThrowsError(try workspace.receive(start))
        XCTAssertThrowsError(try text.receive(method: "thread/settings/updated", frame: update))
        XCTAssertThrowsError(try workspace.receive(update))

        let item: [String: Any] = ["type": "agentMessage", "id": "answer", "text": "done"]
        for (method, fields) in [
            ("item/started", ["item": ["type": "agentMessage", "id": "answer", "text": ""]] as [String: Any]),
            ("item/agentMessage/delta", ["itemId": "answer", "delta": "done"]),
            ("item/completed", ["item": item])
        ] {
            var fields = fields; fields["threadId"] = "thread"; fields["turnId"] = "turn"
            let data = try frame(method, fields)
            _ = try text.receive(method: method, frame: data); _ = try workspace.receive(data)
        }
        let terminal = try frame("turn/completed", ["threadId": "thread", "turn": [
            "id": "turn", "status": "completed", "itemsView": "summary", "items": [item]]])
        XCTAssertEqual(try text.receive(method: "turn/completed", frame: terminal), .completed("done"))
        XCTAssertNil(try workspace.receive(terminal))
        XCTAssertTrue(text.completed); XCTAssertTrue(workspace.terminal)
        XCTAssertThrowsError(try text.receive(method: "thread/settings/updated", frame: update))
        XCTAssertThrowsError(try workspace.receive(update))
    }

    func testSettingsCannotChangeCapturedIdentityEffortOrPermissions() throws {
        let invalid: [(String, Any)] = [
            ("model", "other"), ("cwd", "/other"), ("modelProvider", "other"),
            ("effort", "low"), ("effort", NSNull()), ("effort", 1), ("effort", "bad\n"),
            ("approvalPolicy", "on-request"), ("approvalsReviewer", "guardian_subagent"),
            ("activePermissionProfile", ["id": "broad"]), ("serviceTier", "fast"),
            ("summary", "auto"), ("multiAgentMode", "auto"), ("personality", "unknown"),
            ("sandboxPolicy", ["type": "readOnly", "networkAccess": true]),
            ("sandboxPolicy", ["type": "readOnly", "networkAccess": 0]),
            ("sandboxPolicy", ["type": "readOnly", "networkAccess": false, "writableRoots": []]),
            ("sandboxPolicy", ["type": "workspaceWrite", "networkAccess": false]),
            ("collaborationMode", ["mode": "plan", "settings": nested()]),
            ("collaborationMode", ["mode": "default", "settings": nested(model: "other")]),
            ("collaborationMode", ["mode": "default", "settings": nested(effort: "low")]),
            ("collaborationMode", ["mode": "default", "settings": [
                "model": "model", "reasoning_effort": "high", "developer_instructions": "extra"]])
        ]
        for (key, value) in invalid {
            var changed = settings(); changed[key] = value
            try assertRejected(["threadId": "thread", "threadSettings": changed], label: key)
        }
        for key in settings().keys {
            var changed = settings(); changed.removeValue(forKey: key)
            try assertRejected(["threadId": "thread", "threadSettings": changed], label: "missing " + key)
        }
        try assertRejected(["threadId": "other", "threadSettings": settings()], label: "foreign thread")
        try assertRejected(["threadId": "thread", "turnId": "foreign", "threadSettings": settings()], label: "foreign turn")
    }

    func testNilEffortAcceptsConsistentReportedDefaultWithoutSelectingIt() throws {
        for reported in [nil, "medium", "vendor-custom"] as [String?] {
            var text = try textSession(effort: nil)
            var workspace = try workspaceSession(settings: text.settings)
            let update = try frame("thread/settings/updated", params(effort: reported))
            XCTAssertNil(try text.receive(method: "thread/settings/updated", frame: update))
            XCTAssertNil(try workspace.receive(update))
            XCTAssertNil(text.settings.reasoningEffort)
        }
        var text = try textSession(effort: nil)
        var workspace = try workspaceSession(settings: text.settings)
        var inconsistent = settings(effort: "medium")
        inconsistent["collaborationMode"] = ["mode": "default", "settings": nested(effort: "high")]
        let data = try frame("thread/settings/updated", ["threadId": "thread", "threadSettings": inconsistent])
        XCTAssertThrowsError(try text.receive(method: "thread/settings/updated", frame: data))
        XCTAssertThrowsError(try workspace.receive(data))
    }

    func testSettingsCannotEstablishThreadContextOrReplayOrHideUnknownMethods() throws {
        let update = try frame("thread/settings/updated", params())
        var unconfirmed = NativeCodexTextSession(id: UUID(), model: "model", reasoningEffort: "high")
        XCTAssertThrowsError(try unconfirmed.receive(method: "thread/settings/updated", frame: update))
        var unbound = try workspaceSession(settings: nil)
        XCTAssertThrowsError(try unbound.receive(update))
        var text = try textSession()
        var workspace = try workspaceSession(settings: text.settings)
        _ = try text.receive(method: "thread/settings/updated", frame: update)
        _ = try workspace.receive(update)
        XCTAssertThrowsError(try text.receive(method: "thread/settings/updated", frame: update))
        XCTAssertThrowsError(try workspace.receive(update))
        let unknown = try frame("thread/settings/future", params())
        XCTAssertNil(try text.receive(method: "thread/settings/future", frame: unknown))
        XCTAssertNil(try workspace.receive(unknown))
    }

    func testFirstSettingsAfterTurnStartAndMissingBaselineFailClosed() throws {
        let update = try frame("thread/settings/updated", params())
        var text = try textSession()
        var workspace = try workspaceSession(settings: text.settings)
        try text.startedTurn(json(["turn": ["id": "turn", "status": "inProgress"]]))
        let start = try frame("turn/started", ["threadId": "thread", "turn": ["id": "turn", "status": "inProgress"]])
        _ = try text.receive(method: "turn/started", frame: start); _ = try workspace.receive(start)
        XCTAssertThrowsError(try text.receive(method: "thread/settings/updated", frame: update))
        XCTAssertThrowsError(try workspace.receive(update))
        var missing = NativeCodexTextSession(id: UUID(), model: "model", reasoningEffort: "high")
        var response = threadResponse(); response.removeValue(forKey: "cwd"); response.removeValue(forKey: "modelProvider")
        try missing.startedThread(json(response))
        XCTAssertThrowsError(try missing.receive(method: "thread/settings/updated", frame: update))
    }

    func testThreadResponseCannotOverrideLaunchContextAndWireValuesUseExactBytes() throws {
        for (key, value) in [("cwd", "/other"), ("modelProvider", "other")] {
            var response = threadResponse(); response[key] = value
            var text = NativeCodexTextSession(id: UUID(), model: "model", reasoningEffort: "high",
                cwd: "/neutral", modelProvider: "provider")
            XCTAssertThrowsError(try text.startedThread(json(response)))
            XCTAssertNil(text.threadID)
        }
        let composed = "caf\u{e9}", decomposed = "cafe\u{301}"
        var text = NativeCodexTextSession(id: UUID(), model: composed)
        var response = threadResponse(); response["model"] = decomposed
        XCTAssertThrowsError(try text.startedThread(json(response)))
        let context = NativeCodexThreadSettings(model: composed, reasoningEffort: composed, cwd: "/neutral", modelProvider: "provider")
        var values = settings(effort: decomposed); values["model"] = composed
        values["collaborationMode"] = ["mode": "default", "settings": nested(model: composed, effort: decomposed)]
        XCTAssertThrowsError(try context.validate(["threadId": "thread", "threadSettings": values], threadID: "thread"))
    }

    func testMultiplexedEarlySettingsWaitForThreadConfirmationAndRetainEffort() throws {
        let budget = NativeCodexMultiplexedRPCBudget()
        let run = try budget.reserveRun()
        var binding = NativeCodexMultiplexedRunBinding(run: run, model: "model", reasoningEffort: "high", cwd: "/neutral")
        let update = try frame("thread/settings/updated", params())
        try binding.bufferEarly(method: "thread/settings/updated", frame: update)
        XCTAssertTrue(try binding.drainEarly().isEmpty)
        XCTAssertEqual(binding.early.count, 1)
        _ = try binding.applyThreadResponse(json(threadResponse()))
        XCTAssertTrue(try binding.drainEarly().isEmpty)
        XCTAssertTrue(binding.early.isEmpty)
        XCTAssertEqual(binding.session.settings.reasoningEffort, "high")
        XCTAssertFalse(binding.session.started)
        XCTAssertThrowsError(try binding.receive(method: "thread/settings/updated", frame: update))
    }

    private func assertRejected(_ params: [String: Any], label: String, file: StaticString = #filePath, line: UInt = #line) throws {
        var text = try textSession()
        var workspace = try workspaceSession(settings: text.settings)
        let data = try frame("thread/settings/updated", params)
        XCTAssertThrowsError(try text.receive(method: "thread/settings/updated", frame: data), label, file: file, line: line)
        XCTAssertThrowsError(try workspace.receive(data), label, file: file, line: line)
        XCTAssertFalse(text.started, file: file, line: line)
        XCTAssertFalse(workspace.started, file: file, line: line)
        XCTAssertEqual(workspace.callCount, 0, file: file, line: line)
    }
    private func textSession(effort: String? = "high", acceptsAdditiveFields: Bool = false) throws -> NativeCodexTextSession {
        var result = NativeCodexTextSession(id: UUID(), model: "model", reasoningEffort: effort,
            cwd: "/neutral", modelProvider: "provider", acceptsAdditiveFields: acceptsAdditiveFields)
        try result.startedThread(json(threadResponse())); return result
    }
    private func workspaceSession(settings: NativeCodexThreadSettings?) throws -> NativeCodexWorkspaceSession {
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: ["readFile"])
        return try .init(scope: .codex(session: UUID(), thread: .init("thread"), turn: .init("turn")),
            catalog: .init(configuration: configuration), maximumCalls: 4, settings: settings)
    }
    private func threadResponse() -> [String: Any] {
        ["thread": ["id": "thread", "ephemeral": true], "model": "model", "cwd": "/neutral",
         "modelProvider": "provider", "approvalPolicy": "never", "runtimeWorkspaceRoots": [],
         "sandbox": ["type": "readOnly", "networkAccess": false]]
    }
    private func params(effort: String? = "high") -> [String: Any] {
        ["threadId": "thread", "threadSettings": settings(effort: effort)]
    }
    private func settings(effort: String? = "high") -> [String: Any] {
        ["cwd": "/neutral", "approvalPolicy": "never", "approvalsReviewer": "user",
         "sandboxPolicy": ["type": "readOnly", "networkAccess": false], "activePermissionProfile": NSNull(),
         "model": "model", "modelProvider": "provider", "serviceTier": NSNull(), "effort": effort as Any? ?? NSNull(),
         "summary": NSNull(), "collaborationMode": ["mode": "default", "settings": nested(effort: effort)],
         "multiAgentMode": "explicitRequestOnly", "personality": "pragmatic"]
    }
    private func nested(model: String = "model", effort: String? = "high") -> [String: Any] {
        ["model": model, "reasoning_effort": effort as Any? ?? NSNull(), "developer_instructions": NSNull()]
    }
    private func frame(_ method: String, _ params: [String: Any]) throws -> Data {
        try json(["method": method, "params": params, "emittedAtMs": 1792255839660])
    }
    private func json(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
}
