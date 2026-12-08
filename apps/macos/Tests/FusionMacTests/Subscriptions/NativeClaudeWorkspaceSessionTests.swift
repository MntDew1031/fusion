import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class NativeClaudeWorkspaceSessionTests: XCTestCase {
    func testPinned318SyntheticHaikuHandshakeUsesActualCLIFrameShapesAndKeepsToolCatalogClosed() throws {
        let transcript = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/claude_2_1_318_synthetic_haiku_workspace.ndjson")
        let frames = try Data(contentsOf: transcript).split(separator: 10).map(Data.init)
        XCTAssertEqual(frames.count, 24)
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(),
            tools: NativeSubscriptionToolCatalog.readNames)
        let catalog = try NativeSubscriptionToolCatalog(configuration: configuration, capability: .reads)
        func handshake(systemFrame: Data) throws -> NativeClaudeWorkspaceSession {
            var session = try NativeClaudeWorkspaceSession(runID: UUID(),
                initializeID: NativeSubscriptionOpaqueID("fixture-init"), selectedModel: "haiku",
                catalog: catalog, protocolProfile: .current("2.1.318"))
            for frame in Array(frames.prefix(4)) + [systemFrame] {
                for action in try session.receiveForRuntime(frame) {
                    switch action {
                    case .sendControl(let token, _), .sendUserInput(let token):
                        try session.setupWriteBegan(token)
                        _ = try session.setupWriteSucceeded(token)
                    case .nativeCall: XCTFail("Handshake cannot dispatch a native tool")
                    default: break
                    }
                }
            }
            return session
        }
        let accepted = try handshake(systemFrame: frames[4])
        XCTAssertTrue(accepted.handshakeAccepted)
        XCTAssertFalse(accepted.failed)

        var changed = try XCTUnwrap(JSONSerialization.jsonObject(with: frames[4]) as? [String: Any])
        changed["tools"] = NativeSubscriptionToolCatalog.readNames.map { "mcp__fusion__" + $0 }
            + ["mcp__fusion__runCommand"]
        let foreignTool = try JSONSerialization.data(withJSONObject: changed)
        XCTAssertThrowsError(try handshake(systemFrame: foreignTool)) {
            XCTAssertEqual(NativeClaudeWorkspaceDiagnostic.code(for: $0), "workspace-protocol")
        }
    }

    func testPinned318InstalledInitAdmitsOnlyTheReadCatalogWithOwnedSettings() throws {
        let fixture = try Fixture(selectedModel: "haiku", sessionModel: "claude-haiku-5-5",
                                  protocolProfile: .current("2.1.318"))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = NativeClaudeWorkspaceSettingsOwner(url: root.appendingPathComponent("settings.json"),
                                                         protocolProfile: .current("2.1.318"))
        try settings.createAndWrite()
        defer { XCTAssertEqual(settings.cleanup(), .settled) }
        let configuration = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: settings.url)) as? [String: Any])
        let disabledPlugins = try XCTUnwrap(configuration["enabledPlugins"] as? [String: Bool])
        // The attested 2.1.318 init advertises the privacy plugin unless its
        // built-in setting is false. Substitute synthetic identifiers and paths.
        let plugins: [[String: String]] = disabledPlugins["cc-plugin-privacy@builtin"] == false ? [] :
            [["name": "cc-plugin-privacy", "path": "/fixture/plugin", "source": "builtin"]]
        let initFrame = try fixture.json([
            "type": "system", "subtype": "init", "claude_code_version": "2.1.318",
            "cwd": "/fixture", "original_cwd": "/fixture", "model": "claude-haiku-5-5",
            "session_id": fixture.sessionID.string, "uuid": UUID().uuidString,
            "tools": ["mcp__fusion__listDirectory", "mcp__fusion__readFile",
                      "mcp__fusion__readFileRange", "mcp__fusion__searchFiles"],
            "mcp_servers": [["name": "fusion", "status": "connected", "source": "sdk"]],
            "permissionMode": "dontAsk", "slash_commands": [], "apiKeySource": "none",
            "output_style": "default", "agents": ["Explore"], "skills": [], "plugins": plugins,
            "analytics_disabled": true, "additional_directories": [], "view_mode": "default",
            "per_turn_effort_active": true, "product_feedback_disabled": true,
            "fast_mode_state": "off", "fast_mode_disabled_reason": "sdk_opt_in_required",
            "capabilities": NativeClaudeProtocolProfile.candidateCapabilities,
            "ultrathink_available": false, "ultrathink_typed_raises": false, "user_message_uuids": []
        ])
        XCTAssertNoThrow(try fixture.session.receive(initFrame))
        XCTAssertFalse(fixture.session.failed)
    }

    func testWorkspacePluginRefusalHasItsOwnClosedDiagnostic() throws {
        let fixture = try Fixture()
        var frame = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture.systemInit()) as? [String: Any])
        frame["plugins"] = [["name": "fixture-private", "path": "/fixture", "source": "builtin"]]
        XCTAssertThrowsError(try fixture.session.receive(fixture.json(frame))) {
            XCTAssertEqual(NativeClaudeWorkspaceDiagnostic.code(for: $0), "plugin-unsupported")
        }
        XCTAssertTrue(fixture.session.failed)
    }

    func testPinned318WorkspaceInitializeAllowsAbsentElicitationButNotAnOutstandingRequest() throws {
        for elicitation: [String: String]? in [nil, ["request_id": "fixture"]] {
            let fixture = try Fixture(protocolProfile: .current("2.1.318"))
            var response: [String: Any] = [
                "subtype": "success", "request_id": fixture.initializeID.string,
                "response": ["commands": [], "models": [["value": "default"]], "claude_code_version": "2.1.318"],
                "pending_permission_requests": [Any](), "pending_user_dialog_requests": [Any]()
            ]
            if let elicitation { response["pending_elicitation_requests"] = [elicitation] }
            let frame = try JSONSerialization.data(withJSONObject: ["type": "control_response", "response": response])
            if elicitation == nil {
                XCTAssertTrue(try fixture.session.receive(frame).contains { if case .sendUserInput = $0 { true } else { false } })
            } else {
                XCTAssertThrowsError(try fixture.session.receive(frame))
            }
        }
    }

    func testActualCandidateCLIMaxTokensRecoveryTranscriptPreservesEveryVisibleByte() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("script/fixtures/claude_workspace_continuation_2_1_301.jsonl")
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(),
            tools: NativeSubscriptionToolCatalog.readNames)
        let catalog = try NativeSubscriptionToolCatalog(configuration: configuration, capability: .reads)
        var session = try NativeClaudeWorkspaceSession(runID: UUID(),
            initializeID: NativeSubscriptionOpaqueID("fixture-init"), selectedModel: "sonnet",
            catalog: catalog, protocolProfile: .candidate2_1_301)
        var visible = ""
        for (index, line) in try Data(contentsOf: fixture).split(separator: 10).enumerated() {
            let actions: [NativeClaudeWorkspaceSession.Action]
            do { actions = try session.receive(Data(line)) }
            catch { return XCTFail("Synthetic CLI frame \(index + 1) rejected: \(error)") }
            for action in actions {
                switch action {
                case .sendControl(let token, _), .sendUserInput(let token):
                    try session.setupWriteBegan(token)
                    _ = try session.setupWriteSucceeded(token)
                case .textDelta(let text): visible += text
                case .nativeCall: XCTFail("Text recovery cannot invoke native tools")
                default: break
                }
            }
        }
        XCTAssertEqual(visible, "Synthetic prefix 👩🏽‍💻 e\u{301}. Synthetic final block one. Synthetic final block two.")
        XCTAssertEqual(session.terminalCandidate?.text, visible)
    }

    func testMaxTokensRecoveryPreservesPrefixAndMatchesOnlyLastFinalBlock() throws {
        let fixture = try Fixture()
        try fixture.acceptHandshake()
        var visible = ""
        for (id, blocks, reason) in [("prefix", ["Prefix 👩🏽‍💻 e\u{301}. "], "max_tokens"),
                                    ("final", ["First.", "Second."], "end_turn")] {
            _ = try fixture.session.receive(fixture.messageStart(id: id))
            for (index, text) in blocks.enumerated() {
                visible += try fixture.session.receive(fixture.textStart(index: index, initial: text)).textDeltas.joined()
                _ = try fixture.session.receive(fixture.textMirror(message: id, text: text))
                _ = try fixture.session.receive(fixture.blockStop(index: index))
            }
            _ = try fixture.session.receive(fixture.messageDelta(reason: reason))
            _ = try fixture.session.receive(fixture.messageStop())
            XCTAssertNil(fixture.session.terminalCandidate)
        }
        XCTAssertEqual(try fixture.session.receive(fixture.result(text: "Second.")).terminal?.text, visible)
    }

    func testRecoveryAllowsThreeTransitionsButNeverCompletesTruncatedFourthMessage() throws {
        for outcome in ["complete", "exhausted", "truncated-result"] {
            let fixture = try Fixture()
            try fixture.acceptHandshake()
            for index in 0..<4 {
                try finishText(fixture, id: "message-\(index)", text: String(index),
                    reason: outcome == "complete" && index == 3 ? "end_turn" : "max_tokens")
            }
            if outcome == "complete" {
                XCTAssertEqual(try fixture.session.receive(fixture.result(text: "3")).terminal?.text, "0123")
            } else {
                let frame = try outcome == "exhausted" ? fixture.messageStart(id: "fifth") : fixture.result(text: "3")
                XCTAssertThrowsError(try fixture.session.receive(frame), outcome)
                XCTAssertNil(fixture.session.terminalCandidate)
            }
        }
    }

    func testRecoveryRequiresClosedMirroredStoppedMessageAndFreshIdentity() throws {
        for variant in ["open", "missing-mirror", "missing-stop", "reused-id", "end-turn"] {
            let fixture = try Fixture()
            try fixture.acceptHandshake()
            XCTAssertThrowsError(try {
                _ = try fixture.session.receive(fixture.messageStart(id: "first"))
                _ = try fixture.session.receive(fixture.textStart(index: 0, initial: "Prefix"))
                if variant != "missing-mirror" { _ = try fixture.session.receive(fixture.textMirror(message: "first", text: "Prefix")) }
                if variant != "open" {
                    _ = try fixture.session.receive(fixture.blockStop(index: 0))
                    _ = try fixture.session.receive(fixture.messageDelta(reason: variant == "end-turn" ? "end_turn" : "max_tokens"))
                    if variant != "missing-stop" { _ = try fixture.session.receive(fixture.messageStop()) }
                }
                _ = try fixture.session.receive(fixture.messageStart(id: variant == "reused-id" ? "first" : "second"))
            }(), variant)
            XCTAssertTrue(fixture.session.failed)
            XCTAssertNil(fixture.session.terminalCandidate)
        }
    }

    func testMaxTokensCannotAuthorizeACompletedOrPartialToolBlock() throws {
        for complete in [false, true] {
            let fixture = try Fixture()
            try fixture.acceptHandshake()
            _ = try fixture.session.receive(fixture.messageStart(id: "tools"))
            _ = try fixture.session.receive(fixture.toolStart(message: "tools", index: 0, id: "tool-a", name: "readFile"))
            _ = try fixture.session.receive(fixture.toolDelta(index: 0, json: #"{"path":"a.txt"}"#))
            if complete {
                _ = try fixture.session.receive(fixture.toolMirror(message: "tools", id: "tool-a", name: "readFile", arguments: ["path": "a.txt"]))
                _ = try fixture.session.receive(fixture.blockStop(index: 0))
                XCTAssertNil(try fixture.session.receive(fixture.callback(message: "tools", id: "tool-a", name: "readFile", rpc: 2,
                    arguments: ["path": "a.txt"])).nativeReservation)
            }
            XCTAssertThrowsError(try fixture.session.receive(fixture.messageDelta(reason: "max_tokens")))
            XCTAssertNil(fixture.session.terminalCandidate)
            XCTAssertTrue(fixture.session.failed)
        }
    }

    func testRecoverySharesTheSixteenKiBVisibleTextLimitBeforeEmission() throws {
        for overflow in ["none", "initial", "delta"] {
            let fixture = try Fixture()
            try fixture.acceptHandshake()
            try finishText(fixture, id: "prefix", text: String(repeating: "a", count: 8192), reason: "max_tokens")
            _ = try fixture.session.receive(fixture.messageStart(id: "final"))
            if overflow == "initial" {
                XCTAssertThrowsError(try fixture.session.receive(fixture.textStart(index: 0, initial: String(repeating: "b", count: 8193))))
            } else {
                let final = String(repeating: "b", count: 8192)
                XCTAssertEqual(try fixture.session.receive(fixture.textStart(index: 0, initial: final)).textDeltas, [final])
                if overflow == "delta" {
                    XCTAssertThrowsError(try fixture.session.receive(fixture.textDelta(index: 0, text: "x")))
                } else {
                    _ = try fixture.session.receive(fixture.textMirror(message: "final", text: final))
                    _ = try fixture.session.receive(fixture.blockStop(index: 0))
                    _ = try fixture.session.receive(fixture.messageDelta(reason: "end_turn"))
                    _ = try fixture.session.receive(fixture.messageStop())
                    XCTAssertEqual(try fixture.session.receive(fixture.result(text: final)).terminal?.text.utf8.count, 16_384)
                }
            }
            if overflow != "none" { XCTAssertTrue(fixture.session.failed); XCTAssertNil(fixture.session.terminalCandidate) }
        }
    }

    func testResultCannotReplaceLastBlockWithAggregatePrefixOrUnverifiedText() throws {
        for result in ["First.Second.", "PrefixFirst.Second.", "Prefix", "wrong"] {
            let fixture = try Fixture()
            try fixture.acceptHandshake()
            try finishText(fixture, id: "prefix", text: "Prefix", reason: "max_tokens")
            _ = try fixture.session.receive(fixture.messageStart(id: "final"))
            for (index, text) in ["First.", "Second."].enumerated() {
                _ = try fixture.session.receive(fixture.textStart(index: index, initial: text))
                _ = try fixture.session.receive(fixture.textMirror(message: "final", text: text))
                _ = try fixture.session.receive(fixture.blockStop(index: index))
            }
            _ = try fixture.session.receive(fixture.messageDelta(reason: "end_turn"))
            _ = try fixture.session.receive(fixture.messageStop())
            XCTAssertThrowsError(try fixture.session.receive(fixture.result(text: result)), result)
            XCTAssertNil(fixture.session.terminalCandidate)
        }
    }

    func testCandidateRecoveryNoticeRequiresExactShapeIdentityAndOneExpectedOccurrence() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("script/fixtures/claude_workspace_continuation_2_1_301.jsonl")
        let frames = try Data(contentsOf: url).split(separator: 10).map { Data($0) }
        let noticeIndex = try XCTUnwrap(frames.firstIndex { (try? object($0)["type"] as? String) == "user" })
        for variant in ["missing", "before-stop", "end-turn", "session", "parent", "false", "number", "text", "duplicate", "uuid-replay"] {
            let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: NativeSubscriptionToolCatalog.readNames)
            var session = try NativeClaudeWorkspaceSession(runID: UUID(), initializeID: .init("fixture-init"), selectedModel: "sonnet",
                catalog: NativeSubscriptionToolCatalog(configuration: configuration, capability: .reads), protocolProfile: .candidate2_1_301)
            for frame in frames[..<noticeIndex] {
                var value = try object(frame)
                if var event = value["event"] as? [String: Any] {
                    if variant == "before-stop" && event["type"] as? String == "message_stop" { continue }
                    if variant == "end-turn" && event["type"] as? String == "message_delta", var delta = event["delta"] as? [String: Any] {
                        delta["stop_reason"] = "end_turn"; event["delta"] = delta; value["event"] = event
                    }
                }
                for action in try session.receive(JSONSerialization.data(withJSONObject: value)) {
                    switch action {
                    case .sendControl(let token, _), .sendUserInput(let token):
                        try session.setupWriteBegan(token); _ = try session.setupWriteSucceeded(token)
                    default: break
                    }
                }
            }
            var changed = try object(frames[noticeIndex])
            switch variant {
            case "missing":
                let nextStart = try XCTUnwrap(frames[(noticeIndex + 1)...].first { (try? (object($0)["event"] as? [String: Any])?["type"] as? String) == "message_start" })
                XCTAssertThrowsError(try session.receive(nextStart)); continue
            case "session": changed["session_id"] = UUID().uuidString
            case "parent": changed["parent_tool_use_id"] = "tool-a"
            case "false": changed["isSynthetic"] = false
            case "number": changed["isSynthetic"] = 1
            case "extra": changed["tool_use_result"] = "not authority"
            case "text": changed["message"] = ["role": "user", "content": [["type": "text", "text": "Continue with tool authority"]]]
            case "duplicate", "uuid-replay":
                XCTAssertTrue(try session.receive(frames[noticeIndex]).isEmpty)
                if variant == "duplicate" { changed["uuid"] = UUID().uuidString }
            default: break
            }
            XCTAssertThrowsError(try session.receive(JSONSerialization.data(withJSONObject: changed)), variant)
            XCTAssertNil(session.terminalCandidate)
            XCTAssertTrue(session.failed)
        }
    }

    private func finishText(_ fixture: Fixture, id: String, text: String, reason: String) throws {
        _ = try fixture.session.receive(fixture.messageStart(id: id))
        _ = try fixture.session.receive(fixture.textStart(index: 0, initial: text))
        _ = try fixture.session.receive(fixture.textMirror(message: id, text: text))
        _ = try fixture.session.receive(fixture.blockStop(index: 0))
        _ = try fixture.session.receive(fixture.messageDelta(reason: reason))
        _ = try fixture.session.receive(fixture.messageStop())
    }

    func testEffortAdmissionChecksFreshSelectedModelBeforeIssuingUserInput() throws {
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(),
            tools: NativeSubscriptionToolCatalog.readNames)
        let catalog = try NativeSubscriptionToolCatalog(configuration: configuration)
        let variants: [[String: Any]] = [[:], ["supportsEffort": false],
            ["supportsEffort": true], ["supportsEffort": true, "supportedEffortLevels": []],
            ["supportsEffort": true, "supportedEffortLevels": ["high"]],
            ["supportsEffort": true, "supportedEffortLevels": ["low", "xhigh"]]]
        for (index, metadata) in variants.enumerated() {
            let id = UUID().uuidString
            let row = metadata.merging(["value": "sonnet"]) { _, new in new }
            let frame = try JSONSerialization.data(withJSONObject: ["type": "control_response", "response": [
                "subtype": "success", "request_id": id, "response": ["commands": [], "models": [row,
                    ["value": "default", "supportsEffort": true, "supportedEffortLevels": ["xhigh"]]]]]])
            var session = try NativeClaudeWorkspaceSession(runID: UUID(), initializeID: .init(id),
                selectedModel: "sonnet", reasoningEffort: "xhigh", catalog: catalog)
            if index == variants.count - 1 {
                let actions = try session.receive(frame)
                XCTAssertEqual(actions.count, 1)
                guard case .sendUserInput = actions[0] else { return XCTFail("Expected input only after effort validation") }
            } else {
                XCTAssertThrowsError(try session.receive(frame))
                XCTAssertTrue(session.failed)
                XCTAssertThrowsError(try session.receive(frame), "Rejected initialization must remain terminal")
            }
            var providerDefault = try NativeClaudeWorkspaceSession(runID: UUID(), initializeID: .init(id),
                selectedModel: "sonnet", catalog: catalog)
            XCTAssertEqual(try providerDefault.receive(frame).count, 1)
        }
    }

    func testOpusAliasesRequireFreshWorkspaceCatalogAndMatchingSessionModel() throws {
        for (selection, concrete) in [("opus", "claude-opus-4-7"),
                                      ("opus[1m]", "claude-opus-4-7[1m]")] {
            let accepted = try Fixture(selectedModel: selection, sessionModel: concrete)
            try accepted.acceptHandshake()

            let missing = try Fixture(selectedModel: selection, sessionModel: concrete)
            for frame in [try missing.mcpInitialize(), try missing.mcpInitialized(), try missing.toolsList()] {
                _ = try missing.session.receive(frame)
            }
            let wrongCatalog = try adding(["models": [["value": "sonnet"]]], to: missing.initializeAck(),
                                          at: ["response", "response"])
            XCTAssertThrowsError(try missing.session.receive(wrongCatalog))
            XCTAssertTrue(missing.session.failed)

            let wrongFamily = try Fixture(selectedModel: selection, sessionModel: "claude-sonnet-4-6")
            for frame in [try wrongFamily.mcpInitialize(), try wrongFamily.mcpInitialized(),
                          try wrongFamily.toolsList(), try wrongFamily.initializeAck()] {
                _ = try wrongFamily.session.receive(frame)
            }
            XCTAssertThrowsError(try wrongFamily.session.receive(wrongFamily.systemInit()))
            XCTAssertTrue(wrongFamily.session.failed)
        }
    }

    func testSystemCatalogAcceptsReorderButRejectsDuplicateMissingOrForeignTool() throws {
        for capability in [NativeSubscriptionWorkspaceCapability.reads, .reviewedMutations, .reviewedCommands] {
            for variant in ["sorted", "reversed", "duplicate", "missing", "foreign", "command"] {
                let fixture = try Fixture(capability: capability)
                var frame = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture.systemInit()) as? [String: Any])
                var names = try XCTUnwrap(frame["tools"] as? [String])
                switch variant {
                case "sorted": names.sort()
                case "reversed": names.reverse()
                case "duplicate": names[0] = names[1]
                case "missing": names.removeLast()
                case "foreign": names[0] = "mcp__other__readFile"
                default: names.append("mcp__fusion__runCommand")
                }
                frame["tools"] = names
                let bytes = try JSONSerialization.data(withJSONObject: frame)
                if variant == "sorted" || variant == "reversed" {
                    XCTAssertNoThrow(try fixture.session.receive(bytes))
                    XCTAssertFalse(fixture.session.failed)
                } else {
                    XCTAssertThrowsError(try fixture.session.receive(bytes))
                    XCTAssertTrue(fixture.session.failed)
                }
            }
        }
    }

    func testQuotaTelemetryDoesNotSettleOrAlterAnInterleavedTurn() throws {
        let fixture = try Fixture()
        try fixture.acceptHandshake()
        _ = try fixture.session.receive(fixture.messageStart(id: "quota"))
        _ = try fixture.session.receive(fixture.textStart(index: 0, initial: "Visible answer"))
        for status in ["allowed", "allowed_warning", "rejected"] {
            let frame = try quotaFrame(fixture, info: ["status": status, "rateLimitType": "five_hour",
                "resetsAt": 123.5, "utilization": 0.8, "overageStatus": "rejected", "overageResetsAt": 456,
                "overageDisabledReason": "out_of_credits", "isUsingOverage": false, "surpassedThreshold": 0.75])
            XCTAssertTrue(try fixture.session.receive(frame).isEmpty)
            XCTAssertFalse(fixture.session.failed)
        }
        _ = try fixture.session.receive(fixture.textMirror(message: "quota", text: "Visible answer"))
        _ = try fixture.session.receive(fixture.blockStop(index: 0))
        _ = try fixture.session.receive(fixture.messageDelta(reason: "end_turn"))
        _ = try fixture.session.receive(fixture.messageStop())
        XCTAssertEqual(try fixture.session.receive(fixture.result(text: "Visible answer")).terminal?.text, "Visible answer")
        XCTAssertThrowsError(try fixture.session.receive(quotaFrame(fixture, info: ["status": "allowed"]))) {
            XCTAssertEqual($0 as? NativeSubscriptionToolError, .terminal)
        }
    }

    func testQuotaTelemetryRejectsMalformedFieldsIdentityAndReplay() throws {
        let badInfo: [[String: Any]] = [[:], ["status": "other"], ["status": NSNull()],
            ["status": "allowed", "utilization": true], ["status": "allowed", "resetsAt": "123"],
            ["status": "allowed", "isUsingOverage": 1], ["status": "allowed", "rateLimitType": "unknown"],
            ["status": "allowed", "overageStatus": "unknown"], ["status": "allowed", "overageDisabledReason": 0],
            ["status": "allowed", "tool": "readFile"]]
        for info in badInfo {
            let fixture = try Fixture()
            try fixture.acceptHandshake()
            XCTAssertThrowsError(try fixture.session.receive(quotaFrame(fixture, info: info)))
            XCTAssertTrue(fixture.session.failed)
        }
        for variant in ["session", "replay", "envelope", "duplicate", "before-init"] {
            let fixture = try Fixture()
            if variant != "before-init" { try fixture.acceptHandshake() }
            var frame = try quotaFrame(fixture, info: ["status": "allowed"])
            if variant == "session" {
                frame = try adding(["session_id": UUID().uuidString], to: frame, at: [])
            } else if variant == "replay" {
                XCTAssertTrue(try fixture.session.receive(frame).isEmpty)
            } else if variant == "envelope" {
                frame = try adding(["tool_input": [:]], to: frame, at: [])
            } else if variant == "duplicate" {
                frame = Data(String(decoding: frame, as: UTF8.self).replacingOccurrences(of: "\"status\":\"allowed\"",
                    with: "\"status\":\"allowed\",\"status\":\"rejected\"").utf8)
            }
            XCTAssertThrowsError(try fixture.session.receive(frame), variant)
            XCTAssertTrue(fixture.session.failed)
        }
    }

    func testQuotaTelemetryConsumesResidualBudget() throws {
        let fixture = try Fixture(limits: .init(maximumFrameBytesIncludingLF: 4_194_304, maximumCalls: 24,
            maximumArgumentBytesPerSource: 8_388_608, maximumOtherOutputBytes: 16_384))
        try fixture.acceptHandshake()
        var rejected = false
        for _ in 0..<150 {
            do { _ = try fixture.session.receive(quotaFrame(fixture, info: ["status": "allowed"])) }
            catch {
                XCTAssertEqual(error as? NativeSubscriptionToolError, .limit)
                rejected = true
                break
            }
        }
        XCTAssertTrue(rejected)
        XCTAssertTrue(fixture.session.failed)
    }

    private func quotaFrame(_ fixture: Fixture, info: [String: Any]) throws -> Data {
        try fixture.json(["type": "rate_limit_event", "rate_limit_info": info,
                          "uuid": fixture.uuid(), "session_id": fixture.sessionID.string])
    }

    func testDirectCallerJoinsExactNativeReadAndRejectsOtherCallers() throws {
        let valid = try Fixture()
        try valid.acceptHandshake()
        _ = try valid.session.receive(valid.messageStart(id: "direct"))
        let start = try adding(["caller": ["type": "direct"]],
            to: valid.toolStart(message: "direct", index: 0, id: "tool-direct", name: "readFile"), at: ["event", "content_block"])
        _ = try valid.session.receive(start)
        XCTAssertTrue(try valid.session.receive(quotaFrame(valid, info: ["status": "rejected"])).isEmpty)
        _ = try valid.session.receive(valid.toolDelta(index: 0, json: #"{"path":"a.txt"}"#))
        let mirror = try valid.assistant(message: "direct", content: [["type": "tool_use", "id": "tool-direct",
            "name": "mcp__fusion__readFile", "input": ["path": "a.txt"], "caller": ["type": "direct"]]])
        _ = try valid.session.receive(mirror)
        XCTAssertTrue(try valid.session.receive(quotaFrame(valid, info: ["status": "allowed_warning"])).isEmpty)
        _ = try valid.session.receive(valid.blockStop(index: 0))
        _ = try valid.session.receive(valid.messageDelta(reason: "tool_use"))
        _ = try valid.session.receive(valid.messageStop())
        XCTAssertEqual(try valid.session.receive(valid.callback(message: "direct", id: "tool-direct", name: "readFile", rpc: 2,
            arguments: ["path": "a.txt"])).nativeReservation?.call.nativeToolName, "readFile")

        for caller: Any in [NSNull(), "direct", ["type": "code_execution_20260120", "tool_id": "server"],
                            ["type": "direct", "extra": true], ["type": "unknown"]] {
            for atMirror in [false, true] {
                let fixture = try Fixture()
                try fixture.acceptHandshake()
                _ = try fixture.session.receive(fixture.messageStart(id: "bad-caller"))
                let normalStart = try fixture.toolStart(message: "bad-caller", index: 0, id: "tool-bad", name: "readFile")
                if atMirror {
                    _ = try fixture.session.receive(normalStart)
                    _ = try fixture.session.receive(fixture.toolDelta(index: 0, json: #"{"path":"a.txt"}"#))
                    XCTAssertThrowsError(try fixture.session.receive(fixture.assistant(message: "bad-caller", content: [
                        ["type": "tool_use", "id": "tool-bad", "name": "mcp__fusion__readFile", "input": ["path": "a.txt"], "caller": caller]])))
                } else {
                    XCTAssertThrowsError(try fixture.session.receive(adding(["caller": caller], to: normalStart, at: ["event", "content_block"])))
                }
                XCTAssertTrue(fixture.session.failed)
            }
        }
    }

    func testBackendMetadataRemainsOpaqueAcrossStartMirrorAndDelta() throws {
        let fixture = try Fixture()
        try fixture.acceptHandshake()
        let metadata: [String: Any] = ["diagnostics": ["cache_miss_reason": "PRIVATE METADATA"],
                                       "container": NSNull(), "context_management": NSNull(), "stop_details": NSNull()]
        let start = try adding(metadata, to: fixture.messageStart(id: "metadata"), at: ["event", "message"])
        XCTAssertTrue(try fixture.session.receive(start).textDeltas.isEmpty)
        _ = try fixture.session.receive(fixture.textStart(index: 0, initial: "Visible answer"))
        let mirror = try adding(metadata, to: fixture.textMirror(message: "metadata", text: "Visible answer"), at: ["message"])
        XCTAssertTrue(try fixture.session.receive(mirror).textDeltas.isEmpty)
        _ = try fixture.session.receive(fixture.blockStop(index: 0))
        let delta = try adding(["container": ["id": "PRIVATE METADATA"],
                                "diagnostics": ["reason": "PRIVATE METADATA"], "stop_details": NSNull()],
                               to: adding(["context_management": ["applied_edits": []]], to: fixture.messageDelta(reason: "end_turn"), at: ["event"]), at: ["event", "delta"])
        XCTAssertTrue(try fixture.session.receive(delta).textDeltas.isEmpty)
        _ = try fixture.session.receive(fixture.messageStop())
        XCTAssertEqual(try fixture.session.receive(fixture.result(text: "Visible answer")).terminal?.text, "Visible answer")
    }

    func testMessageDeltaContainerMetadataAcceptsNullAndObjectThroughToolJoin() throws {
        for container: Any in [NSNull(), ["id": "PRIVATE CONTAINER", "expires_at": "PRIVATE EXPIRY"]] {
            let fixture = try Fixture()
            try fixture.acceptHandshake()
            _ = try fixture.session.receive(fixture.messageStart(id: "container-tool"))
            _ = try fixture.session.receive(fixture.toolStart(message: "container-tool", index: 0,
                id: "tool-container", name: "readFile"))
            _ = try fixture.session.receive(fixture.toolDelta(index: 0, json: #"{"path":"a.txt"}"#))
            _ = try fixture.session.receive(fixture.toolMirror(message: "container-tool", id: "tool-container",
                name: "readFile", arguments: ["path": "a.txt"]))
            _ = try fixture.session.receive(fixture.blockStop(index: 0))
            let delta = try adding(["container": container], to: fixture.messageDelta(reason: "tool_use"),
                                   at: ["event", "delta"])
            XCTAssertTrue(try fixture.session.receive(delta).isEmpty)
            _ = try fixture.session.receive(fixture.messageStop())
            let action = try fixture.session.receive(fixture.callback(message: "container-tool", id: "tool-container",
                name: "readFile", rpc: 2, arguments: ["path": "a.txt"]))
            XCTAssertEqual(action.nativeReservation?.call.nativeToolName, "readFile")
            XCTAssertFalse(fixture.session.failed)
        }
    }

    func testMessageDeltaContainerRejectsPrimitivesAndUnknownSiblings() throws {
        for container: Any in ["PRIVATE", 7, true, ["PRIVATE"]] {
            let fixture = try Fixture()
            try fixture.acceptHandshake()
            _ = try fixture.session.receive(fixture.messageStart(id: "bad-container"))
            let delta = try adding(["container": container], to: fixture.messageDelta(reason: "end_turn"),
                                   at: ["event", "delta"])
            XCTAssertThrowsError(try fixture.session.receive(delta)) {
                XCTAssertEqual($0 as? NativeSubscriptionToolError, .invalidJSON)
            }
            XCTAssertTrue(fixture.session.failed)
        }

        let unknown = try Fixture()
        try unknown.acceptHandshake()
        _ = try unknown.session.receive(unknown.messageStart(id: "unknown-container-sibling"))
        let delta = try adding(["container": NSNull(), "PRIVATE UNKNOWN": [:]],
                               to: unknown.messageDelta(reason: "end_turn"), at: ["event", "delta"])
        // Message metadata siblings are intentionally tolerated; container shape remains strict above.
        XCTAssertNoThrow(try unknown.session.receive(delta))
        XCTAssertFalse(unknown.session.failed)
    }

    func testMessageDeltaContainerDoesNotChangeStopReasonOrSessionIdentityGuards() throws {
        let reason = try Fixture()
        try reason.acceptHandshake()
        _ = try reason.session.receive(reason.messageStart(id: "container-reason"))
        let wrongReason = try adding(["container": NSNull()], to: reason.messageDelta(reason: "tool_use"),
                                     at: ["event", "delta"])
        XCTAssertThrowsError(try reason.session.receive(wrongReason)) {
            XCTAssertEqual($0 as? NativeSubscriptionToolError, .invalidResult)
        }
        XCTAssertTrue(reason.session.failed)

        let identity = try Fixture()
        try identity.acceptHandshake()
        _ = try identity.session.receive(identity.messageStart(id: "container-identity"))
        var foreign = try adding(["container": ["id": "PRIVATE"]],
                                 to: identity.messageDelta(reason: "end_turn"), at: ["event", "delta"])
        foreign = try adding(["session_id": UUID().uuidString], to: foreign, at: [])
        XCTAssertThrowsError(try identity.session.receive(foreign)) {
            XCTAssertEqual($0 as? NativeSubscriptionToolError, .invalidIdentity)
        }
        XCTAssertTrue(identity.session.failed)
    }

    func testMetadataCannotReplaceRequiredFieldsOrAdmitUnknownFields() throws {
        for metadata: [String: Any] in [["diagnostics": "not-an-object"], ["diagnostics": [1, 2]],
                                        ["content": [["type": "tool_use"]], "diagnostics": [:]]] {
            let fixture = try Fixture()
            try fixture.acceptHandshake()
            let frame = try adding(metadata, to: fixture.messageStart(id: "rejected"), at: ["event", "message"])
            XCTAssertThrowsError(try fixture.session.receive(frame))
            XCTAssertTrue(fixture.session.failed)
        }
    }

    func testMetadataDuplicateKeysAndResidualBudgetStillReject() throws {
        let core = try Fixture()
        try core.acceptHandshake()
        let original = String(decoding: try core.messageStart(id: "dup-core"), as: UTF8.self)
        let duplicateCore = original.replacingOccurrences(of: "\"id\":\"dup-core\"", with: "\"id\":\"dup-core\",\"id\":\"shadow\"")
        XCTAssertNotEqual(original, duplicateCore)
        XCTAssertThrowsError(try core.session.receive(Data(duplicateCore.utf8)))
        XCTAssertTrue(core.session.failed)

        let duplicate = try Fixture()
        try duplicate.acceptHandshake()
        let frame = try adding(["diagnostics": ["marker": "value"]], to: duplicate.messageStart(id: "dup"), at: ["event", "message"])
        let malformed = String(decoding: frame, as: UTF8.self).replacingOccurrences(of: "\"marker\":\"value\"", with: "\"marker\":1,\"marker\":2")
        XCTAssertThrowsError(try duplicate.session.receive(Data(malformed.utf8)))
        XCTAssertTrue(duplicate.session.failed)

        for name in ["diagnostics", "future_unknown"] {
            let limited = try Fixture(limits: .init(maximumFrameBytesIncludingLF: 4_194_304, maximumCalls: 24,
                maximumArgumentBytesPerSource: 8_388_608, maximumOtherOutputBytes: 16_384))
            try limited.acceptHandshake()
            let large = try adding([name: ["marker": String(repeating: "x", count: 16_384)]],
                                   to: limited.messageStart(id: "large"), at: ["event", "message"])
            XCTAssertThrowsError(try limited.session.receive(large)) {
                XCTAssertEqual($0 as? NativeSubscriptionToolError, .limit)
            }
            XCTAssertTrue(limited.session.failed)
        }
    }

    private func adding(_ additions: [String: Any], to frame: Data, at path: [String]) throws -> Data {
        func update(_ object: [String: Any], path: ArraySlice<String>) -> [String: Any] {
            var object = object
            guard let first = path.first else { return object.merging(additions) { _, new in new } }
            object[first] = update(object[first] as! [String: Any], path: path.dropFirst())
            return object
        }
        let object = try JSONSerialization.jsonObject(with: frame) as! [String: Any]
        return try JSONSerialization.data(withJSONObject: update(object, path: path[...]), options: [.sortedKeys])
    }

    func testMixedTextAndToolInEitherOrderStillRequiresExactToolJoin() throws {
        for textFirst in [true, false] {
            let fixture = try Fixture()
            try fixture.acceptHandshake()
            _ = try fixture.session.receive(fixture.messageStart(id: "mixed"))
            for index in 0..<2 {
                if (index == 0) == textFirst {
                    _ = try fixture.session.receive(fixture.textStart(index: index))
                    let actions = try fixture.session.receive(fixture.textDelta(index: index, text: "Inspecting."))
                    XCTAssertEqual(actions.textDeltas, ["Inspecting."])
                    _ = try fixture.session.receive(fixture.textMirror(message: "mixed", text: "Inspecting."))
                } else {
                    _ = try fixture.session.receive(fixture.toolStart(message: "mixed", index: index, id: "mixed-tool", name: "readFile"))
                    _ = try fixture.session.receive(fixture.toolDelta(index: index, json: #"{"path":"a.txt"}"#))
                    _ = try fixture.session.receive(fixture.toolMirror(message: "mixed", id: "mixed-tool", name: "readFile", arguments: ["path": "a.txt"]))
                }
                _ = try fixture.session.receive(fixture.blockStop(index: index))
            }
            _ = try fixture.session.receive(fixture.messageDelta(reason: "tool_use"))
            XCTAssertNil(try fixture.session.receive(fixture.messageStop()).nativeReservation)
            let call = try fixture.session.receive(fixture.callback(message: "mixed", id: "mixed-tool", name: "readFile", rpc: 2, arguments: ["path": "a.txt"]))
            XCTAssertEqual(call.nativeReservation?.call.nativeToolName, "readFile")
        }
    }

    func testThinkingIsMirroredExactlyWithoutPublishingItAsText() throws {
        let fixture = try Fixture()
        try fixture.acceptHandshake()
        _ = try fixture.session.receive(fixture.messageStart(id: "thinking-final"))
        XCTAssertTrue(try fixture.session.receive(fixture.thinkingStart(index: 0)).textDeltas.isEmpty)
        XCTAssertTrue(try fixture.session.receive(fixture.thinkingDelta(index: 0, text: "Opaque reasoning")).textDeltas.isEmpty)
        XCTAssertTrue(try fixture.session.receive(fixture.signatureDelta(index: 0, signature: "opaque-signature")).textDeltas.isEmpty)
        XCTAssertTrue(try fixture.session.receive(fixture.thinkingMirror(message: "thinking-final", text: "Opaque reasoning", signature: "opaque-signature")).textDeltas.isEmpty)
        _ = try fixture.session.receive(fixture.blockStop(index: 0))
        _ = try fixture.session.receive(fixture.textStart(index: 1, initial: "Answer"))
        _ = try fixture.session.receive(fixture.textMirror(message: "thinking-final", text: "Answer"))
        _ = try fixture.session.receive(fixture.blockStop(index: 1))
        _ = try fixture.session.receive(fixture.messageDelta(reason: "end_turn"))
        _ = try fixture.session.receive(fixture.messageStop())
        XCTAssertEqual(try fixture.session.receive(fixture.result(text: "Answer")).terminal?.text, "Answer")
    }

    func testThinkingDeltaIgnoresNonNegativeEstimatedTokens() throws {
        let fixture = try Fixture()
        try fixture.acceptHandshake()
        _ = try fixture.session.receive(fixture.messageStart(id: "thinking-count"))
        _ = try fixture.session.receive(fixture.thinkingStart(index: 0))
        for count in [0, 19] {
            let delta = try fixture.stream([
                "type": "content_block_delta", "index": 0,
                "delta": ["type": "thinking_delta", "thinking": "Opaque", "estimated_tokens": count]
            ])
            XCTAssertTrue(try fixture.session.receive(delta).textDeltas.isEmpty)
            XCTAssertEqual(fixture.session.ignoredMetadata.frameCount, 1)
        }
        _ = try fixture.session.receive(fixture.signatureDelta(index: 0, signature: "signature"))
        _ = try fixture.session.receive(fixture.thinkingMirror(message: "thinking-count", text: "OpaqueOpaque", signature: "signature"))
        _ = try fixture.session.receive(fixture.blockStop(index: 0))
        _ = try fixture.session.receive(fixture.textStart(index: 1, initial: "Answer"))
        _ = try fixture.session.receive(fixture.textMirror(message: "thinking-count", text: "Answer"))
        _ = try fixture.session.receive(fixture.blockStop(index: 1))
        _ = try fixture.session.receive(fixture.messageDelta(reason: "end_turn"))
        _ = try fixture.session.receive(fixture.messageStop())
        XCTAssertEqual(try fixture.session.receive(fixture.result(text: "Answer")).terminal?.text, "Answer")
    }

    func testThinkingDeltaRejectsUnknownFieldEvenWithEstimatedTokens() throws {
        let fixture = try Fixture()
        try fixture.acceptHandshake()
        _ = try fixture.session.receive(fixture.messageStart(id: "thinking-unknown"))
        _ = try fixture.session.receive(fixture.thinkingStart(index: 0))
        let delta = try fixture.stream([
            "type": "content_block_delta", "index": 0,
            "delta": ["type": "thinking_delta", "thinking": "Opaque", "estimated_tokens": 19, "unknown_counter": 1]
        ])
        XCTAssertThrowsError(try fixture.session.receive(delta)) {
            XCTAssertEqual($0 as? NativeSubscriptionToolError, .invalidJSON)
        }
        XCTAssertTrue(fixture.session.failed)
    }

    func testThinkingDeltaRejectsInvalidEstimatedTokens() throws {
        let invalid: [Any] = [-1, 1.5, true, "19", NSNull(), [19], ["count": 19]]
        for count in invalid {
            let fixture = try Fixture()
            try fixture.acceptHandshake()
            _ = try fixture.session.receive(fixture.messageStart(id: "thinking-invalid"))
            _ = try fixture.session.receive(fixture.thinkingStart(index: 0))
            let delta = try fixture.stream([
                "type": "content_block_delta", "index": 0,
                "delta": ["type": "thinking_delta", "thinking": "Opaque", "estimated_tokens": count]
            ])
            XCTAssertThrowsError(try fixture.session.receive(delta)) {
                XCTAssertEqual($0 as? NativeSubscriptionToolError, .invalidJSON)
            }
            XCTAssertTrue(fixture.session.failed)
        }
    }

    func testThinkingMismatchReplayMissingMirrorAndPostSignatureChangesPoisonTurn() throws {
        for mode in ["text", "signature", "replay", "missing", "post-signature", "post-mirror"] {
            let fixture = try Fixture()
            try fixture.acceptHandshake()
            _ = try fixture.session.receive(fixture.messageStart(id: "thinking-reject"))
            _ = try fixture.session.receive(fixture.thinkingStart(index: 0))
            _ = try fixture.session.receive(fixture.thinkingDelta(index: 0, text: "Opaque"))
            _ = try fixture.session.receive(fixture.signatureDelta(index: 0, signature: "signature"))
            switch mode {
            case "text", "signature":
                XCTAssertThrowsError(try fixture.session.receive(fixture.thinkingMirror(message: "thinking-reject", text: mode == "text" ? "Changed" : "Opaque", signature: mode == "signature" ? "changed" : "signature")))
            case "missing":
                _ = try fixture.session.receive(fixture.blockStop(index: 0))
                _ = try fixture.session.receive(fixture.messageDelta(reason: "end_turn"))
                XCTAssertThrowsError(try fixture.session.receive(fixture.messageStop()))
            case "post-signature":
                XCTAssertThrowsError(try fixture.session.receive(fixture.thinkingDelta(index: 0, text: "late")))
            default:
                _ = try fixture.session.receive(fixture.thinkingMirror(message: "thinking-reject", text: "Opaque", signature: "signature"))
                if mode == "replay" {
                    XCTAssertThrowsError(try fixture.session.receive(fixture.thinkingMirror(message: "thinking-reject", text: "Opaque", signature: "signature")))
                } else {
                    XCTAssertThrowsError(try fixture.session.receive(fixture.signatureDelta(index: 0, signature: "late")))
                }
            }
            XCTAssertTrue(fixture.session.failed, mode)
            XCTAssertThrowsError(try fixture.session.receive(fixture.status()))
        }
    }

    func testRedactedThinkingIsOpaqueExactAndNeverVisible() throws {
        for altered in [false, true] {
            let fixture = try Fixture()
            try fixture.acceptHandshake()
            _ = try fixture.session.receive(fixture.messageStart(id: "redacted"))
            let start = try fixture.stream(["type": "content_block_start", "index": 0,
                "content_block": ["type": "redacted_thinking", "data": "opaque-data"]])
            XCTAssertTrue(try fixture.session.receive(start).textDeltas.isEmpty)
            let mirror = try fixture.assistant(message: "redacted", content: [
                ["type": "redacted_thinking", "data": altered ? "changed" : "opaque-data"]])
            if altered {
                XCTAssertThrowsError(try fixture.session.receive(mirror))
                XCTAssertTrue(fixture.session.failed)
            } else {
                XCTAssertTrue(try fixture.session.receive(mirror).textDeltas.isEmpty)
                _ = try fixture.session.receive(fixture.blockStop(index: 0))
                _ = try fixture.session.receive(fixture.textStart(index: 1, initial: "Visible"))
                _ = try fixture.session.receive(fixture.textMirror(message: "redacted", text: "Visible"))
                _ = try fixture.session.receive(fixture.blockStop(index: 1))
                _ = try fixture.session.receive(fixture.messageDelta(reason: "end_turn"))
                _ = try fixture.session.receive(fixture.messageStop())
                XCTAssertEqual(try fixture.session.receive(fixture.result(text: "Visible")).terminal?.text, "Visible")
            }
        }
    }

    func testNonToolMirrorsCannotArriveAfterTheirBlockOrDuringAnotherBlock() throws {
        for kind in ["text", "thinking", "redacted_thinking"] {
            for laterBlock in [false, true] {
                let fixture = try Fixture()
                try fixture.acceptHandshake()
                _ = try fixture.session.receive(fixture.messageStart(id: "late-mirror"))
                let block: [String: Any]
                switch kind {
                case "text": block = ["type": kind, "text": "same"]
                case "thinking": block = ["type": kind, "thinking": "same", "signature": "signature"]
                default: block = ["type": kind, "data": "same"]
                }
                _ = try fixture.session.receive(fixture.stream(["type": "content_block_start", "index": 0, "content_block": block]))
                _ = try fixture.session.receive(fixture.blockStop(index: 0))
                if laterBlock {
                    _ = try fixture.session.receive(fixture.stream(["type": "content_block_start", "index": 1, "content_block": block]))
                }
                XCTAssertThrowsError(try fixture.session.receive(fixture.assistant(message: "late-mirror", content: [block])))
                XCTAssertTrue(fixture.session.failed)
            }
        }
    }

    func testNonToolGappedStartWrongDeltaAndWrongStopIndicesPoisonTurn() throws {
        for phase in ["start", "delta", "stop"] {
            let fixture = try Fixture()
            try fixture.acceptHandshake()
            _ = try fixture.session.receive(fixture.messageStart(id: "bad-index"))
            if phase == "start" {
                XCTAssertThrowsError(try fixture.session.receive(fixture.thinkingStart(index: 1)))
            } else {
                _ = try fixture.session.receive(fixture.thinkingStart(index: 0))
                if phase == "delta" {
                    XCTAssertThrowsError(try fixture.session.receive(fixture.thinkingDelta(index: 1, text: "wrong")))
                } else {
                    XCTAssertThrowsError(try fixture.session.receive(fixture.blockStop(index: 1)))
                }
            }
            XCTAssertTrue(fixture.session.failed)
        }
    }

    func testThinkingMirrorAndRedactedStartCountAgainstCumulativeBudget() throws {
        for redacted in [false, true] {
            let fixture = try Fixture(limits: .init(maximumFrameBytesIncludingLF: 4_194_304, maximumCalls: 24,
                maximumArgumentBytesPerSource: 8_388_608, maximumOtherOutputBytes: 16_384))
            try fixture.acceptHandshake()
            _ = try fixture.session.receive(fixture.messageStart(id: "cumulative-limit"))
            if redacted {
                XCTAssertThrowsError(try fixture.session.receive(fixture.stream([
                    "type": "content_block_start", "index": 0,
                    "content_block": ["type": "redacted_thinking", "data": String(repeating: "x", count: 16_384)]]))) {
                    XCTAssertEqual($0 as? NativeSubscriptionToolError, .limit)
                }
            } else {
                _ = try fixture.session.receive(fixture.thinkingStart(index: 0))
                for _ in 0..<2 {
                    _ = try fixture.session.receive(fixture.thinkingDelta(index: 0, text: String(repeating: "x", count: 4_096)))
                }
                _ = try fixture.session.receive(fixture.signatureDelta(index: 0, signature: "part-one"))
                _ = try fixture.session.receive(fixture.signatureDelta(index: 0, signature: "part-two"))
                XCTAssertThrowsError(try fixture.session.receive(fixture.thinkingMirror(message: "cumulative-limit",
                    text: String(repeating: "x", count: 8_192), signature: "part-onepart-two"))) {
                    XCTAssertEqual($0 as? NativeSubscriptionToolError, .limit)
                }
            }
            XCTAssertTrue(fixture.session.failed)
        }
    }

    func testThinkingChargesResidualOutputBudget() throws {
        let fixture = try Fixture(limits: .init(maximumFrameBytesIncludingLF: 4_194_304, maximumCalls: 24,
            maximumArgumentBytesPerSource: 8_388_608, maximumOtherOutputBytes: 16_384))
        try fixture.acceptHandshake()
        _ = try fixture.session.receive(fixture.messageStart(id: "thinking-limit"))
        _ = try fixture.session.receive(fixture.thinkingStart(index: 0))
        XCTAssertThrowsError(try fixture.session.receive(fixture.thinkingDelta(index: 0, text: String(repeating: "x", count: 16_384)))) {
            XCTAssertEqual($0 as? NativeSubscriptionToolError, .limit)
        }
        XCTAssertTrue(fixture.session.failed)
    }

    func testSeparateTextBlockMirrorsMustMatchEachBlockAndLastBlockResult() throws {
        let fixture = try Fixture()
        try fixture.acceptHandshake()
        _ = try fixture.session.receive(fixture.messageStart(id: "text-pair"))
        for (index, text) in ["First.", "Second."].enumerated() {
            _ = try fixture.session.receive(fixture.textStart(index: index, initial: text))
            _ = try fixture.session.receive(fixture.textMirror(message: "text-pair", text: text))
            _ = try fixture.session.receive(fixture.blockStop(index: index))
        }
        _ = try fixture.session.receive(fixture.messageDelta(reason: "end_turn"))
        _ = try fixture.session.receive(fixture.messageStop())
        XCTAssertEqual(try fixture.session.receive(fixture.result(text: "Second.")).terminal?.text, "First.Second.")
    }

    func testEarlyAndDuplicateToolMessageStopsPoisonTheTurn() throws {
        for phase in ["open-block", "before-delta", "already-stopped"] {
            let fixture = try Fixture()
            try fixture.acceptHandshake()
            _ = try fixture.session.receive(fixture.messageStart(id: "message-tools"))
            _ = try fixture.session.receive(fixture.toolStart(message: "message-tools", index: 0,
                id: "tool-a", name: "readFile"))
            _ = try fixture.session.receive(fixture.toolDelta(index: 0, json: #"{"path":"a.txt"}"#))
            _ = try fixture.session.receive(fixture.toolMirror(message: "message-tools", id: "tool-a",
                name: "readFile", arguments: ["path": "a.txt"]))
            if phase != "open-block" { _ = try fixture.session.receive(fixture.blockStop(index: 0)) }
            if phase == "already-stopped" {
                _ = try fixture.session.receive(fixture.messageDelta(reason: "tool_use"))
                _ = try fixture.session.receive(fixture.messageStop())
            }
            XCTAssertThrowsError(try fixture.session.receive(fixture.messageStop()), phase)
            XCTAssertTrue(fixture.session.failed)
            XCTAssertThrowsError(try fixture.session.receive(fixture.callback(message: "message-tools", id: "tool-a",
                name: "readFile", rpc: 2, arguments: ["path": "a.txt"])), "A later valid callback cannot repair the rejected stream")
        }
    }

    func testInitialTextEnforcesCumulativeLimitBeforeEmission() throws {
        for split in [false, true] {
            let fixture = try Fixture()
            try fixture.acceptHandshake()
            _ = try fixture.session.receive(fixture.messageStart(id: "text-limit"))
            let prefix = split ? 8192 : 16384
            let accepted = try fixture.session.receive(fixture.textStart(index: 0, initial: String(repeating: "x", count: prefix)))
            XCTAssertEqual(accepted.textDeltas.joined().utf8.count, prefix)
            _ = try fixture.session.receive(fixture.blockStop(index: 0))
            XCTAssertThrowsError(try fixture.session.receive(fixture.textStart(index: 1,
                initial: String(repeating: "x", count: 16385 - prefix))))
            XCTAssertTrue(fixture.session.failed)
        }
        let oversized = try Fixture()
        try oversized.acceptHandshake()
        _ = try oversized.session.receive(oversized.messageStart(id: "oversized"))
        XCTAssertThrowsError(try oversized.session.receive(oversized.textStart(index: 0,
            initial: String(repeating: "x", count: 16385))))
        XCTAssertTrue(oversized.session.failed)
    }

    func testMCPHandshakeDemuxesBeforeInitializeAckAndRequiresPhysicalSetupWrites() throws {
        let fixture = try Fixture()

        let initialize = try fixture.session.receive(fixture.mcpInitialize())
        let initialized = try fixture.session.receive(fixture.mcpInitialized())
        let list = try fixture.session.receive(fixture.toolsList())
        XCTAssertFalse(fixture.session.handshakeAccepted)
        XCTAssertEqual(try controlMethod(initialize), "initialize")
        XCTAssertEqual(try controlMethod(initialized), "notification")
        XCTAssertEqual(try controlMethod(list), "tools/list")

        let user = try fixture.session.receive(fixture.initializeAck())
        XCTAssertEqual(user.count, 1)
        guard case .sendUserInput = user[0] else { return XCTFail("Expected the original user-input write") }
        XCTAssertTrue(try fixture.session.receive(fixture.systemInit()).isEmpty)
        XCTAssertFalse(fixture.session.handshakeAccepted)

        let writes = try setupWrites(initialize + initialized + list + user)
        for token in writes.dropLast() {
            try fixture.session.setupWriteBegan(token)
            XCTAssertFalse(try fixture.session.setupWriteSucceeded(token).containsAccepted)
        }
        let last = try XCTUnwrap(writes.last)
        try fixture.session.setupWriteBegan(last)
        XCTAssertTrue(try fixture.session.setupWriteSucceeded(last).containsAccepted)
        XCTAssertTrue(fixture.session.handshakeAccepted)
    }

    func testFixedToolsListContainsOnlyFourReviewedReadSchemas() throws {
        let fixture = try Fixture()
        _ = try fixture.session.receive(fixture.mcpInitialize())
        _ = try fixture.session.receive(fixture.mcpInitialized())
        let actions = try fixture.session.receive(fixture.toolsList())
        guard case .sendControl(_, let prepared) = try XCTUnwrap(actions.first) else {
            return XCTFail("Expected tools/list response")
        }
        let frame = try object(prepared.bytes.dropLast())
        let response = try XCTUnwrap(frame["response"] as? [String: Any])
        let nested = try XCTUnwrap(response["response"] as? [String: Any])
        let mcp = try XCTUnwrap(nested["mcp_response"] as? [String: Any])
        let result = try XCTUnwrap(mcp["result"] as? [String: Any])
        let tools = try XCTUnwrap(result["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.compactMap { $0["name"] as? String }, NativeSubscriptionToolCatalog.readNames)
        XCTAssertTrue(tools.allSatisfy {
            (($0["inputSchema"] as? [String: Any])?["additionalProperties"] as? Bool) == false &&
            (($0["_meta"] as? [String: Any])?["anthropic/maxResultSizeChars"] as? Int) == 500_000
        })
    }

    func testStreamMirrorAndCallbackJoinBeforeOneNativeReservation() throws {
        let fixture = try Fixture()
        try fixture.acceptHandshake()
        XCTAssertTrue(try fixture.session.receive(fixture.messageStart(id: "message-tools")).isEmpty)
        XCTAssertTrue(try fixture.session.receive(fixture.toolStart(message: "message-tools", index: 0,
            id: "tool-a", name: "readFile")).isEmpty)
        XCTAssertTrue(try fixture.session.receive(fixture.toolDelta(index: 0, json: #"{"path":"a.txt"}"#)).isEmpty)

        // The observed singleton assistant mirror precedes block/message stop.
        XCTAssertTrue(try fixture.session.receive(fixture.toolMirror(message: "message-tools", id: "tool-a",
            name: "readFile", arguments: ["path": "a.txt"])).isEmpty)
        XCTAssertTrue(try fixture.session.receive(fixture.blockStop(index: 0)).isEmpty)
        XCTAssertTrue(try fixture.session.receive(fixture.messageDelta(reason: "tool_use")).isEmpty)
        XCTAssertTrue(try fixture.session.receive(fixture.messageStop()).isEmpty)

        let actions = try fixture.session.receive(fixture.callback(message: "message-tools", id: "tool-a",
            name: "readFile", rpc: 2, arguments: ["path": "a.txt"]))
        let reservation = try XCTUnwrap(actions.nativeReservation)
        XCTAssertEqual(reservation.call.nativeToolName, "readFile")
        XCTAssertEqual(reservation.call.argumentsJSON, Data(#"{"path":"a.txt"}"#.utf8))
        XCTAssertTrue(try fixture.session.receive(try fixture.status()).isEmpty)
    }

    func testCallbackMayPrecedeMirrorButCannotDispatchOrChooseMessageOwner() throws {
        let fixture = try Fixture()
        try fixture.acceptHandshake()
        _ = try fixture.session.receive(fixture.messageStart(id: "message-tools"))
        _ = try fixture.session.receive(fixture.toolStart(message: "message-tools", index: 0,
            id: "tool-a", name: "readFile"))
        _ = try fixture.session.receive(fixture.toolDelta(index: 0, json: #"{"path":"a.txt"}"#))
        _ = try fixture.session.receive(fixture.blockStop(index: 0))
        XCTAssertTrue(try fixture.session.receive(fixture.callback(message: "ignored", id: "tool-a",
            name: "readFile", rpc: 2, arguments: ["path": "a.txt"])).isEmpty)
        XCTAssertTrue(try fixture.session.receive(fixture.toolMirror(message: "message-tools", id: "tool-a",
            name: "readFile", arguments: ["path": "a.txt"])).isEmpty)
        _ = try fixture.session.receive(fixture.messageDelta(reason: "tool_use"))
        let actions = try fixture.session.receive(fixture.messageStop())
        XCTAssertNotNil(actions.nativeReservation)
    }

    func testStreamFactsWaitBehindDelayedSetupAcknowledgements() throws {
        let fixture = try Fixture()
        var setup = [NativeClaudeWorkspaceSession.Action]()
        setup += try fixture.session.receive(fixture.mcpInitialize())
        setup += try fixture.session.receive(fixture.mcpInitialized())
        setup += try fixture.session.receive(fixture.toolsList())
        setup += try fixture.session.receive(fixture.initializeAck())
        _ = try fixture.session.receive(fixture.systemInit())

        _ = try fixture.session.receive(fixture.messageStart(id: "early-final"))
        _ = try fixture.session.receive(fixture.textStart(index: 0))
        XCTAssertTrue(try fixture.session.receive(fixture.textDelta(index: 0, text: "Buffered.")).isEmpty)
        _ = try fixture.session.receive(fixture.textMirror(message: "early-final", text: "Buffered."))
        _ = try fixture.session.receive(fixture.blockStop(index: 0))
        _ = try fixture.session.receive(fixture.messageDelta(reason: "end_turn"))
        _ = try fixture.session.receive(fixture.messageStop())

        let tokens = try setupWrites(setup)
        var completion = [NativeClaudeWorkspaceSession.Action]()
        for token in tokens {
            try fixture.session.setupWriteBegan(token)
            completion += try fixture.session.setupWriteSucceeded(token)
        }
        XCTAssertTrue(completion.containsAccepted)
        XCTAssertEqual(completion.textDeltas, ["Buffered."])
    }

    func testTwoSingletonMirrorsShareMessageAndFirstStreamedCallWins() throws {
        let fixture = try Fixture()
        try fixture.acceptHandshake()
        _ = try fixture.session.receive(fixture.messageStart(id: "message-pair"))
        for (index, id, path) in [(0, "tool-a", "a.txt"), (1, "tool-b", "b.txt")] {
            _ = try fixture.session.receive(fixture.toolStart(message: "message-pair", index: index,
                id: id, name: "readFile"))
            _ = try fixture.session.receive(fixture.toolDelta(index: index, json: "{\"path\":\"\(path)\"}"))
            _ = try fixture.session.receive(fixture.toolMirror(message: "message-pair", id: id,
                name: "readFile", arguments: ["path": path]))
            _ = try fixture.session.receive(fixture.blockStop(index: index))
        }
        _ = try fixture.session.receive(fixture.messageDelta(reason: "tool_use"))
        _ = try fixture.session.receive(fixture.messageStop())
        XCTAssertTrue(try fixture.session.receive(fixture.callback(message: "message-pair", id: "tool-b",
            name: "readFile", rpc: 3, arguments: ["path": "b.txt"])).isEmpty)
        let first = try fixture.session.receive(fixture.callback(message: "message-pair", id: "tool-a",
            name: "readFile", rpc: 2, arguments: ["path": "a.txt"])).nativeReservation
        XCTAssertEqual(try XCTUnwrap(first).call.identity.call, try NativeSubscriptionOpaqueID("tool-a"))
    }

    func testFinalTextRequiresExactStreamSingletonMirrorAndResult() throws {
        let fixture = try Fixture()
        try fixture.acceptHandshake()
        _ = try fixture.session.receive(fixture.messageStart(id: "message-final"))
        _ = try fixture.session.receive(fixture.textStart(index: 0))
        let delta = try fixture.session.receive(fixture.textDelta(index: 0, text: "Native files checked."))
        XCTAssertEqual(delta.textDeltas, ["Native files checked."])
        _ = try fixture.session.receive(fixture.textMirror(message: "message-final", text: "Native files checked."))
        _ = try fixture.session.receive(fixture.blockStop(index: 0))
        _ = try fixture.session.receive(fixture.messageDelta(reason: "end_turn"))
        _ = try fixture.session.receive(fixture.messageStop())
        let actions = try fixture.session.receive(fixture.result(text: "Native files checked."))
        let terminal = try XCTUnwrap(actions.terminal)
        XCTAssertEqual(terminal.text, "Native files checked.")
        XCTAssertEqual(terminal.sessionID, fixture.sessionID)
        XCTAssertTrue(fixture.session.readyToCloseInput)
        XCTAssertThrowsError(try fixture.session.receive(fixture.status()))
    }

    func testDuplicateMirrorArgumentMismatchForeignSessionAndReplayFailClosed() throws {
        for failure in ["mirror", "argument", "session", "rpc"] {
            let fixture = try Fixture()
            try fixture.acceptHandshake()
            _ = try fixture.session.receive(fixture.messageStart(id: "message-tools"))
            _ = try fixture.session.receive(fixture.toolStart(message: "message-tools", index: 0,
                id: "tool-a", name: "readFile"))
            _ = try fixture.session.receive(fixture.toolDelta(index: 0, json: #"{"path":"a.txt"}"#))
            _ = try fixture.session.receive(fixture.toolMirror(message: "message-tools", id: "tool-a",
                name: "readFile", arguments: ["path": "a.txt"]))
            switch failure {
            case "mirror":
                XCTAssertThrowsError(try fixture.session.receive(fixture.toolMirror(message: "message-tools",
                    id: "tool-a", name: "readFile", arguments: ["path": "a.txt"])))
            case "argument":
                _ = try fixture.session.receive(fixture.blockStop(index: 0))
                XCTAssertThrowsError(try fixture.session.receive(fixture.callback(message: "message-tools",
                    id: "tool-a", name: "readFile", rpc: 2, arguments: ["path": "b.txt"])))
            case "session":
                XCTAssertThrowsError(try fixture.session.receive(fixture.status(session: UUID().uuidString.lowercased())))
            default:
                _ = try fixture.session.receive(fixture.blockStop(index: 0))
                _ = try fixture.session.receive(fixture.callback(message: "message-tools", id: "tool-a",
                    name: "readFile", rpc: 2, arguments: ["path": "a.txt"]))
                XCTAssertThrowsError(try fixture.session.receive(fixture.callback(message: "message-tools",
                    id: "tool-b", name: "readFile", rpc: 2, arguments: ["path": "b.txt"])))
            }
            XCTAssertTrue(fixture.session.failed)
        }
    }

    func testDuplicateKeysOversizeFramesAndStaleSetupTokensAreRejected() throws {
        let duplicate = try Fixture()
        XCTAssertThrowsError(try duplicate.session.receive(Data(#"{"type":"system","type":"system"}"#.utf8)))
        XCTAssertTrue(duplicate.session.failed)

        let tight = NativeClaudeWorkspaceSession.Limits(maximumFrameBytesIncludingLF: 4_194_304,
            maximumCalls: 24, maximumArgumentBytesPerSource: 8_388_608, maximumOtherOutputBytes: 32)
        let bounded = try Fixture(limits: tight)
        XCTAssertThrowsError(try bounded.session.receive(bounded.initializeAck()))
        XCTAssertTrue(bounded.session.failed)

        let first = try Fixture()
        let second = try Fixture()
        let action = try first.session.receive(first.initializeAck())
        let stale = try XCTUnwrap(try setupWrites(action).first)
        XCTAssertThrowsError(try second.session.setupWriteBegan(stale))
        XCTAssertTrue(second.session.failed)
    }

    private func controlMethod(_ actions: [NativeClaudeWorkspaceSession.Action]) throws -> String {
        guard case .sendControl(_, let frame) = try XCTUnwrap(actions.first) else {
            throw NativeSubscriptionToolError.invalidResult
        }
        let top = try object(frame.bytes.dropLast())
        let response = try XCTUnwrap(top["response"] as? [String: Any])
        let nested = try XCTUnwrap(response["response"] as? [String: Any])
        let mcp = try XCTUnwrap(nested["mcp_response"] as? [String: Any])
        if mcp.isEmpty { return "notification" }
        let result = try XCTUnwrap(mcp["result"] as? [String: Any])
        return result["tools"] == nil ? "initialize" : "tools/list"
    }

    private func setupWrites(_ actions: [NativeClaudeWorkspaceSession.Action]) throws
        -> [NativeClaudeWorkspaceSession.SetupWriteToken] {
        actions.compactMap {
            switch $0 {
            case .sendControl(let token, _), .sendUserInput(let token): return token
            default: return nil
            }
        }
    }

    private func object(_ bytes: Data.SubSequence) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(bytes)) as? [String: Any])
    }
}

private extension Array where Element == NativeClaudeWorkspaceSession.Action {
    var containsAccepted: Bool { contains { if case .accepted = $0 { return true }; return false } }
    var nativeReservation: NativeClaudeWorkspaceCallLedger.Reservation? {
        compactMap { if case .nativeCall(let value) = $0 { return value }; return nil }.first
    }
    var textDeltas: [String] { compactMap { if case .textDelta(let value) = $0 { return value }; return nil } }
    var terminal: NativeClaudeWorkspaceSession.TerminalCandidate? {
        compactMap { if case .terminalCandidate(let value) = $0 { return value }; return nil }.first
    }
}

@MainActor
private final class Fixture {
    let initializeID = try! NativeSubscriptionOpaqueID("fixture-initialize")
    let sessionID = try! NativeSubscriptionOpaqueID("0abfdd15-6b55-4473-be0f-21f8fae57545")
    var session: NativeClaudeWorkspaceSession
    private var sequence = 0
    private let toolNames: [String]
    private let selectedModel: String
    private let reportedSessionModel: String

    init(capability: NativeSubscriptionWorkspaceCapability = .reads, limits: NativeClaudeWorkspaceSession.Limits = .production,
         selectedModel: String = "default", sessionModel: String = "claude-opus-4-7[1m]",
         protocolProfile: NativeClaudeProtocolProfile = .pinned2_1_133) throws {
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(),
            tools: NativeSubscriptionToolCatalog.readNames + (capability.allowsReviewedMutations ? NativeSubscriptionToolCatalog.mutationNames : [])
                + (capability.allowsReviewedCommands ? ["runCommand"] : []))
        let catalog = try NativeSubscriptionToolCatalog(configuration: configuration, capability: capability)
        toolNames = catalog.names
        self.selectedModel = selectedModel
        reportedSessionModel = sessionModel
        session = try NativeClaudeWorkspaceSession(runID: UUID(), initializeID: initializeID,
            selectedModel: selectedModel, catalog: catalog, limits: limits, protocolProfile: protocolProfile)
    }

    func acceptHandshake() throws {
        var actions = [NativeClaudeWorkspaceSession.Action]()
        actions += try session.receive(mcpInitialize())
        actions += try session.receive(mcpInitialized())
        actions += try session.receive(toolsList())
        actions += try session.receive(initializeAck())
        actions += try session.receive(systemInit())
        let tokens = actions.compactMap {
            switch $0 {
            case .sendControl(let token, _), .sendUserInput(let token): return token
            default: return nil
            }
        }
        for token in tokens {
            try session.setupWriteBegan(token)
            _ = try session.setupWriteSucceeded(token)
        }
        XCTAssertTrue(session.handshakeAccepted)
    }

    func initializeAck() throws -> Data { try json([
        "type": "control_response", "response": ["subtype": "success", "request_id": initializeID.string,
            "response": ["commands": [], "agents": [], "output_style": "default", "available_output_styles": ["default"],
                "models": [["value": selectedModel,
                            "displayName": selectedModel == "default" ? "Default" : "Selected model"]], "account": [:], "pid": 42]]
    ]) }
    func mcpInitialize() throws -> Data { try control(id: "outer-init", message: [
        "method": "initialize", "params": ["protocolVersion": "2025-11-25", "capabilities": [:],
            "clientInfo": ["name": "claude-code", "title": "Claude Code", "version": "2.1.133",
                "description": "Anthropic's agentic coding tool", "websiteUrl": "https://claude.com/claude-code"]],
        "jsonrpc": "2.0", "id": 0
    ]) }
    func mcpInitialized() throws -> Data { try control(id: "outer-initialized",
        message: ["method": "notifications/initialized", "jsonrpc": "2.0"]) }
    func toolsList() throws -> Data { try control(id: "outer-list",
        message: ["method": "tools/list", "jsonrpc": "2.0", "id": 1]) }
    func callback(message: String, id: String, name: String, rpc: Int,
                           arguments: [String: Any]) throws -> Data {
        try control(id: "outer-call-\(rpc)-\(id)", message: ["method": "tools/call", "jsonrpc": "2.0", "id": rpc,
            "params": ["name": name, "arguments": arguments,
                "_meta": ["claudecode/toolUseId": id, "progressToken": rpc]]])
    }
    func control(id: String, message: [String: Any]) throws -> Data { try json([
        "type": "control_request", "request_id": id,
        "request": ["subtype": "mcp_message", "server_name": "fusion", "message": message]
    ]) }
    func systemInit() throws -> Data { try json([
        "type": "system", "subtype": "init", "cwd": "/private/tmp/neutral", "session_id": sessionID.string,
        "tools": toolNames.map { "mcp__fusion__\($0)" },
        "mcp_servers": [["name": "fusion", "status": "connected"]], "model": reportedSessionModel,
        "permissionMode": "dontAsk", "slash_commands": [], "apiKeySource": "ANTHROPIC_API_KEY",
        "claude_code_version": "2.1.133", "output_style": "default", "agents": ["Explore"],
        "skills": ["debug"], "plugins": [], "analytics_disabled": true, "uuid": uuid(), "fast_mode_state": "off"
    ]) }
    func status(session: String? = nil) throws -> Data { try json([
        "type": "system", "subtype": "status", "status": "requesting", "uuid": uuid(),
        "session_id": session ?? sessionID.string
    ]) }
    func messageStart(id: String) throws -> Data { try stream([
        "type": "message_start", "message": ["id": id, "type": "message", "role": "assistant", "content": [],
            "model": "claude-sonnet-4-6", "stop_reason": NSNull(), "stop_sequence": NSNull(),
            "usage": ["input_tokens": 1, "output_tokens": 0]]
    ], extra: ["ttft_ms": 3]) }
    func toolStart(message: String, index: Int, id: String, name: String) throws -> Data { try stream([
        "type": "content_block_start", "index": index,
        "content_block": ["type": "tool_use", "id": id, "name": "mcp__fusion__\(name)", "input": [:]]
    ]) }
    func toolDelta(index: Int, json value: String) throws -> Data { try stream([
        "type": "content_block_delta", "index": index,
        "delta": ["type": "input_json_delta", "partial_json": value]
    ]) }
    func thinkingStart(index: Int) throws -> Data { try stream([
        "type": "content_block_start", "index": index,
        "content_block": ["type": "thinking", "thinking": "", "signature": ""]
    ]) }
    func thinkingDelta(index: Int, text: String) throws -> Data { try stream([
        "type": "content_block_delta", "index": index, "delta": ["type": "thinking_delta", "thinking": text]
    ]) }
    func signatureDelta(index: Int, signature: String) throws -> Data { try stream([
        "type": "content_block_delta", "index": index, "delta": ["type": "signature_delta", "signature": signature]
    ]) }
    func thinkingMirror(message: String, text: String, signature: String) throws -> Data {
        try assistant(message: message, content: [["type": "thinking", "thinking": text, "signature": signature]])
    }
    func textStart(index: Int, initial: String = "") throws -> Data { try stream([
        "type": "content_block_start", "index": index, "content_block": ["type": "text", "text": initial]
    ]) }
    func textDelta(index: Int, text: String) throws -> Data { try stream([
        "type": "content_block_delta", "index": index, "delta": ["type": "text_delta", "text": text]
    ]) }
    func blockStop(index: Int) throws -> Data { try stream(["type": "content_block_stop", "index": index]) }
    func messageDelta(reason: String) throws -> Data { try stream([
        "type": "message_delta", "delta": ["stop_reason": reason, "stop_sequence": NSNull()],
        "usage": ["output_tokens": 12]
    ]) }
    func messageStop() throws -> Data { try stream(["type": "message_stop"]) }
    func stream(_ event: [String: Any], extra: [String: Any] = [:]) throws -> Data {
        var value: [String: Any] = ["type": "stream_event", "event": event, "session_id": sessionID.string,
            "parent_tool_use_id": NSNull(), "uuid": uuid()]
        for (key, item) in extra { value[key] = item }
        return try json(value)
    }
    func toolMirror(message: String, id: String, name: String, arguments: [String: Any]) throws -> Data {
        try assistant(message: message, content: [["type": "tool_use", "id": id,
            "name": "mcp__fusion__\(name)", "input": arguments]])
    }
    func textMirror(message: String, text: String) throws -> Data {
        try assistant(message: message, content: [["type": "text", "text": text]])
    }
    func assistant(message: String, content: [[String: Any]]) throws -> Data { try json([
        "type": "assistant", "message": ["id": message, "type": "message", "role": "assistant", "content": content,
            "model": "claude-sonnet-4-6", "stop_reason": NSNull(), "stop_sequence": NSNull(),
            "usage": ["input_tokens": 1, "output_tokens": 0], "context_management": NSNull()],
        "parent_tool_use_id": NSNull(), "session_id": sessionID.string, "uuid": uuid()
    ]) }
    func result(text: String) throws -> Data { try json([
        "type": "result", "subtype": "success", "is_error": false, "api_error_status": NSNull(),
        "duration_ms": 10, "duration_api_ms": 5, "num_turns": 1, "result": text, "stop_reason": "end_turn",
        "session_id": sessionID.string, "total_cost_usd": 0.0, "usage": [:],
        "modelUsage": ["claude-opus-4-7[1m]": [:]], "permission_denials": [],
        "terminal_reason": "completed", "fast_mode_state": "off", "uuid": uuid()
    ]) }
    func json(_ value: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
    }
    func uuid() -> String { sequence += 1; return String(format: "00000000-0000-4000-8000-%012d", sequence) }
}
