import Foundation
import XCTest
@testable import FusionMac

/// Deterministic protocol qualification, with no executable, account or network.
final class NativeClaudeProtocolProfileTests: XCTestCase {
    private let requestID = "profile-request"
    private let sessionID = "E57E01A0-A645-44B5-959A-590706CDA613"
    private let prefaceID = "B51923D9-0C7E-4C45-AE6F-DB93CE42F7CC"

    func testVerifiedNewerClaudeVersionKeepsItsExactHandshakeIdentity() throws {
        let profile = try NativeClaudeProtocolProfile.verified(version: "2.1.319")
        XCTAssertEqual(profile.rawValue, "2.1.319")
        XCTAssertTrue(profile.acceptsReportedVersion("2.1.319", required: true))
        XCTAssertFalse(profile.acceptsReportedVersion("2.1.318", required: true))
        XCTAssertNoThrow(try workspace(profile))
        for version in ["2.2.0", "3.0.0"] {
            let newer = try NativeClaudeProtocolProfile.verified(version: version)
            XCTAssertEqual(newer.rawValue, version)
            XCTAssertTrue(newer.acceptsReportedVersion(version, required: true))
            XCTAssertFalse(newer.acceptsReportedVersion("2.1.318", required: true))
        }
        for version in ["2.1.300", "2.2", "2.1.319-extra", "not-a-version"] {
            XCTAssertThrowsError(try NativeClaudeProtocolProfile.verified(version: version))
        }
    }

    func testNewerWorkspaceInitIgnoresCapabilityMetadataBeforeAnyNativeCall() throws {
        let profile = try NativeClaudeProtocolProfile.verified(version: "2.1.319")
        var session = try workspace(profile)
        var frame = try XCTUnwrap(JSONSerialization.jsonObject(with: systemInit(version: profile.rawValue)) as? [String: Any])
        frame["capabilities"] = NativeClaudeProtocolProfile.candidateCapabilities + ["new_optional_capability"]
        frame["new_metadata"] = ["private_value": "never log this"]
        let actions = try session.receive(json(frame))
        XCTAssertFalse(actions.contains { if case .nativeCall = $0 { true } else { false } })
        XCTAssertFalse(session.handshakeAccepted)
        XCTAssertGreaterThanOrEqual(session.ignoredMetadata.frameCount, 1)

        var missing = try workspace(profile)
        frame["capabilities"] = Array(NativeClaudeProtocolProfile.candidateCapabilities.dropLast())
        XCTAssertNoThrow(try missing.receive(json(frame)))
        XCTAssertFalse(missing.failed)
        XCTAssertFalse(missing.handshakeAccepted)
        var malformed = try workspace(profile)
        frame["permissionMode"] = "bypassPermissions"
        XCTAssertThrowsError(try malformed.receive(json(frame))) {
            XCTAssertEqual($0 as? NativeSubscriptionToolError, .unsupported)
            XCTAssertNil($0 as? NativeClaudeWorkspaceCapabilityUnavailable)
        }
    }

    func testCurrentWorkspaceInitializeAcceptsAdditiveFieldsAndCountsThem() throws {
        let profile = try NativeClaudeProtocolProfile.verified(version: "2.1.319")
        var session = try workspace(profile)
        var frame = try XCTUnwrap(JSONSerialization.jsonObject(with: ack(version: profile.rawValue)) as? [String: Any])
        var response = try XCTUnwrap(frame["response"] as? [String: Any])
        response["future_ack"] = ["private": "never log"]
        frame["response"] = response
        XCTAssertNoThrow(try session.receive(json(frame)))
        XCTAssertGreaterThanOrEqual(session.ignoredMetadata.frameCount, 1)
    }

    func testCurrentClaudeParsersAcceptInertFramesAndUnactionedToolShapedExtras() throws {
        let profile = try NativeClaudeProtocolProfile.verified(version: "2.1.319")
        var preface = prefaceObject()
        preface["future_hint"] = ["private": "never log"]
        var workspace = try self.workspace(profile)
        XCTAssertNoThrow(try workspace.receive(json(preface)))
        XCTAssertEqual(workspace.ignoredMetadata.frameCount, 1)
        var text = NativeClaudeTextResponse(requestID: requestID, model: "opus", protocolProfile: profile)
        XCTAssertNoThrow(try text.consume(json(preface)))

        var quota = try quotaFrame(candidateQuotaInfo)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: quota) as? [String: Any])
        object["future_hint"] = ["private": "never log"]
        quota = try json(object)
        var workspaceQuota = try quotaWorkspace(profile)
        XCTAssertNoThrow(try workspaceQuota.receive(quota))
        XCTAssertEqual(workspaceQuota.ignoredMetadata.frameCount, 1)
        var textQuota = try quotaTextParser(profile)
        XCTAssertNoThrow(try textQuota.consume(quota))
        object["tool_input"] = ["command": "never run"]
        object["uuid"] = UUID().uuidString
        XCTAssertNoThrow(try workspaceQuota.receive(json(object)))
        XCTAssertNoThrow(try textQuota.consume(json(object)))
    }

    func testLegacyFixtureProfilesAndStringCapabilityAdmission() throws {
        XCTAssertEqual(NativeClaudeProtocolProfile(rawValue: "2.1.302"), .current("2.1.302"))
        XCTAssertEqual(NativeClaudeProtocolProfile(rawValue: "2.2.0"), .current("2.2.0"))
        let transfer = try NativeSubscriptionTransferLimits(frameBytes: 4_194_304, replyBytesPerTurn: 33_554_432,
                                                            maximumProjectedTextUTF16Units: 500_000)
        for profile in NativeClaudeProtocolProfile.allCases {
            let capability = NativeSubscriptionReadCapability(claudeProfile: profile, transfer: transfer)
            XCTAssertEqual(capability.version, profile.rawValue)
            XCTAssertEqual(capability.workspaceCapability, .reads)
        }
        XCTAssertNoThrow(try NativeSubscriptionReadCapability(provider: .claude, verifiedVersion: "2.1.301", transfer: transfer))
        XCTAssertNoThrow(try NativeSubscriptionReadCapability(provider: .claude, verifiedVersion: "2.1.133", transfer: transfer))
        XCTAssertNoThrow(try NativeSubscriptionReadCapability(provider: .claude, verifiedVersion: "2.1.319", transfer: transfer))
        XCTAssertNoThrow(try NativeSubscriptionReadCapability(provider: .codex, verifiedVersion: NativeCodexProtocol.supportedVersion, transfer: transfer))
        XCTAssertThrowsError(try NativeSubscriptionReadCapability(provider: .codex, verifiedVersion: "2.1.301", transfer: transfer))
    }

    func testTextOldHandshakeAndCandidatePrefaceProduceNoPrematureAcceptance() throws {
        for profile in NativeClaudeProtocolProfile.allCases {
            var parser = NativeClaudeTextResponse(requestID: requestID, model: "opus", protocolProfile: profile)
            if profile.isCandidate {
                guard case .none = try parser.consume(preface()) else { return XCTFail("Preface must be inert") }
                XCTAssertNil(parser.result)
            }
            guard case .initialized = try parser.consume(ack(version: profile == .pinned2_1_133 ? nil : profile.rawValue)) else {
                return XCTFail("Expected request-bound initialization")
            }
            guard case .none = try parser.consume(systemInit(version: profile.rawValue, workspace: false)) else {
                return XCTFail("System init must not emit text")
            }
            XCTAssertNil(parser.result)
        }
    }

    func testTextRejectsOldPrefaceMalformedRepeatedLateAndUnknownFrames() throws {
        var old = NativeClaudeTextResponse(requestID: requestID, model: "opus")
        XCTAssertThrowsError(try old.consume(preface()))
        for frame in try malformedPrefaces() {
            var parser = NativeClaudeTextResponse(requestID: requestID, model: "opus", protocolProfile: .candidate2_1_301)
            XCTAssertThrowsError(try parser.consume(frame))
        }
        var repeated = NativeClaudeTextResponse(requestID: requestID, model: "opus", protocolProfile: .candidate2_1_301)
        _ = try repeated.consume(preface())
        XCTAssertThrowsError(try repeated.consume(preface()))
        for afterSystem in [false, true] {
            var late = NativeClaudeTextResponse(requestID: requestID, model: "opus", protocolProfile: .candidate2_1_301)
            _ = try late.consume(ack(version: "2.1.301"))
            if afterSystem { _ = try late.consume(systemInit(version: "2.1.301", workspace: false)) }
            XCTAssertThrowsError(try late.consume(preface()))
            XCTAssertNil(late.result)
        }
    }

    func testTextVersionMustConfirmCapturedProfileAndSelectedModelStillGatesInput() throws {
        for profile in NativeClaudeProtocolProfile.allCases {
            let versions: [Any?] = ["2.1.302", profile == .pinned2_1_133 ? "2.1.301" : "2.1.133", NSNull(), 21301]
            for version in versions {
                var parser = NativeClaudeTextResponse(requestID: requestID, model: "opus", protocolProfile: profile)
                XCTAssertThrowsError(try parser.consume(ack(version: version, candidateShape: profile.isCandidate)))
                var initialized = NativeClaudeTextResponse(requestID: requestID, model: "opus", protocolProfile: profile)
                _ = try initialized.consume(ack(version: profile.rawValue))
                XCTAssertThrowsError(try initialized.consume(systemInit(version: version, workspace: false)))
            }
        }
        var missing = NativeClaudeTextResponse(requestID: requestID, model: "opus", protocolProfile: .candidate2_1_301)
        XCTAssertThrowsError(try missing.consume(ack(candidateShape: true)))
        for model in ["sonnet", "fable"] {
            var parser = NativeClaudeTextResponse(requestID: requestID, model: "opus", protocolProfile: .candidate2_1_301)
            _ = try parser.consume(preface())
            XCTAssertThrowsError(try parser.consume(ack(version: "2.1.301", model: model)))
        }
    }

    func testWorkspaceOldAndCandidateHandshakeRetainSetupWriteAcceptanceFence() throws {
        for profile in NativeClaudeProtocolProfile.allCases + [try NativeClaudeProtocolProfile.verified(version: "2.1.319")] {
            var session = try workspace(profile)
            if profile.isCandidate {
                XCTAssertTrue(try session.receive(preface()).isEmpty)
                XCTAssertFalse(session.handshakeAccepted)
            }
            var actions = try session.receive(mcpInitialize(version: profile.rawValue))
            actions += try session.receive(control("initialized", message: ["method": "notifications/initialized", "jsonrpc": "2.0"]))
            actions += try session.receive(control("tools", message: ["method": "tools/list", "jsonrpc": "2.0", "id": 1]))
            actions += try session.receive(ack(version: profile == .pinned2_1_133 ? nil : profile.rawValue))
            actions += try session.receive(systemInit(version: profile.rawValue))
            XCTAssertFalse(session.handshakeAccepted)
            XCTAssertEqual(actions.count, 4)
            var accepted = 0
            for action in actions {
                let token: NativeClaudeWorkspaceSession.SetupWriteToken
                switch action {
                case .sendControl(let value, _), .sendUserInput(let value): token = value
                default: return XCTFail("No native call or acceptance before setup writes settle")
                }
                try session.setupWriteBegan(token)
                for next in try session.setupWriteSucceeded(token) {
                    guard case .accepted = next else { return XCTFail("Unexpected post-handshake action") }
                    accepted += 1
                }
            }
            XCTAssertEqual(accepted, 1)
            XCTAssertTrue(session.handshakeAccepted)
        }
    }

    func testWorkspaceRejectsMalformedDuplicateLateAndReplayedPrefacesTerminally() throws {
        var old = try workspace(.pinned2_1_133)
        XCTAssertThrowsError(try old.receive(preface()))
        for frame in try malformedPrefaces() {
            var session = try workspace(.candidate2_1_301)
            XCTAssertThrowsError(try session.receive(frame))
            XCTAssertTrue(session.failed)
            XCTAssertThrowsError(try session.receive(ack(version: "2.1.301")))
        }
        for earlier in try [preface(), mcpInitialize(version: "2.1.301"), ack(version: "2.1.301")] {
            var session = try workspace(.candidate2_1_301)
            _ = try session.receive(earlier)
            XCTAssertThrowsError(try session.receive(preface()))
            XCTAssertTrue(session.failed)
            XCTAssertFalse(session.handshakeAccepted)
        }
        var replay = try workspace(.candidate2_1_301)
        _ = try replay.receive(preface())
        XCTAssertThrowsError(try replay.receive(systemInit(version: "2.1.301", uuid: prefaceID))) {
            XCTAssertEqual($0 as? NativeSubscriptionToolError, .replay)
        }
    }

    func testWorkspaceVersionsAndModelAreCheckedAtEachHandshakeSurface() throws {
        for profile in NativeClaudeProtocolProfile.allCases + [try NativeClaudeProtocolProfile.verified(version: "2.1.319")] {
            let other = profile == .pinned2_1_133 ? "2.1.301" : "2.1.133"
            for frame in try [mcpInitialize(version: other), ack(version: other, candidateShape: profile.isCandidate), systemInit(version: other),
                          ack(version: profile.rawValue, model: "sonnet"), ack(version: profile.rawValue, model: "fable")] {
                var session = try workspace(profile)
                XCTAssertThrowsError(try session.receive(frame))
                XCTAssertTrue(session.failed)
                XCTAssertFalse(session.handshakeAccepted)
            }
        }
        var missing = try workspace(.candidate2_1_301)
        XCTAssertThrowsError(try missing.receive(ack(candidateShape: true)))
    }

    func testCandidateAcknowledgementRejectsPendingInteractionsButAllowsAbsentMetadata() throws {
        let accepted = try ack(version: "2.1.301")
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: accepted) as? [String: Any])
        let response = try XCTUnwrap(original["response"] as? [String: Any])
        var badResponses = [[String: Any]]()
        for key in ["pending_permission_requests", "pending_user_dialog_requests"] {
            let values: [Any] = [NSNull(), false, 0, "", [String: Any](), [NSNull()],
                                 [["request_id": "pending", "request": ["subtype": "can_use_tool"]]]]
            for value in values {
                var changed = response; changed[key] = value; badResponses.append(changed)
            }
        }
        var inert = response
        inert.removeValue(forKey: "pending_permission_requests")
        inert.removeValue(forKey: "pending_user_dialog_requests")
        inert["pending_other_requests"] = [Any]()
        var inertWorkspace = try workspace(.candidate2_1_301)
        XCTAssertNoThrow(try inertWorkspace.receive(json(["type": "control_response", "response": inert])))
        var inertText = NativeClaudeTextResponse(requestID: requestID, model: "opus", protocolProfile: .candidate2_1_301)
        XCTAssertNoThrow(try inertText.consume(json(["type": "control_response", "response": inert])))
        for bad in badResponses {
            let frame = try json(["type": "control_response", "response": bad])
            var workspaceParser = try workspace(.candidate2_1_301)
            _ = try workspaceParser.receive(preface())
            XCTAssertThrowsError(try workspaceParser.receive(frame))
            XCTAssertFalse(workspaceParser.handshakeAccepted)
            XCTAssertTrue(workspaceParser.failed)
            XCTAssertThrowsError(try workspaceParser.receive(accepted))
            var textParser = NativeClaudeTextResponse(requestID: requestID, model: "opus", protocolProfile: .candidate2_1_301)
            _ = try textParser.consume(preface())
            XCTAssertThrowsError(try textParser.consume(frame))
            XCTAssertNil(textParser.result)
        }
        var workspaceParser = try workspace(.candidate2_1_301)
        let actions = try workspaceParser.receive(accepted)
        XCTAssertEqual(actions.count, 1)
        guard case .sendUserInput = actions[0] else { return XCTFail("Expected only request-bound input setup") }
        XCTAssertFalse(workspaceParser.handshakeAccepted)
        XCTAssertThrowsError(try workspaceParser.receive(accepted))
        var textParser = NativeClaudeTextResponse(requestID: requestID, model: "opus", protocolProfile: .candidate2_1_301)
        guard case .initialized = try textParser.consume(accepted) else { return XCTFail("Candidate acknowledgement rejected") }
        XCTAssertThrowsError(try textParser.consume(accepted))
    }

    func testPrefaceUsesExistingFrameAndCumulativeOutputBudgets() throws {
        let first = try preface(), next = try mcpInitialize(version: "2.1.301")
        let limits = NativeClaudeWorkspaceSession.Limits(maximumFrameBytesIncludingLF: 4_194_304,
            maximumCalls: 24, maximumArgumentBytesPerSource: 8_388_608,
            maximumOtherOutputBytes: first.count + next.count - 1)
        var session = try workspace(.candidate2_1_301, limits: limits)
        XCTAssertTrue(try session.receive(first).isEmpty)
        XCTAssertThrowsError(try session.receive(next)) { XCTAssertEqual($0 as? NativeSubscriptionToolError, .limit) }
        var oversized = first
        oversized.append(Data(repeating: 32, count: 4_194_304))
        var workspaceParser = try workspace(.candidate2_1_301)
        XCTAssertThrowsError(try workspaceParser.receive(oversized)) { XCTAssertEqual($0 as? NativeSubscriptionToolError, .limit) }
        var textParser = NativeClaudeTextResponse(requestID: requestID, model: "opus", protocolProfile: .candidate2_1_301)
        XCTAssertThrowsError(try textParser.consume(oversized)) { XCTAssertEqual($0 as? NativeRuntimeError, .frameTooLarge) }
    }

    func testCurrentAssistantEnvelopeFailuresExposeOnlyClosedFieldCategories() throws {
        let hostile = "PRIVATE-FIXTURE https://invalid.example/?token=secret <script>untrusted</script>"
        let cases: [(message: Bool, field: String, value: Any?, expected: NativeClaudeTextDiagnostic)] = [
            (false, "parent_tool_use_id", nil, .assistantParent),
            (false, "parent_tool_use_id", hostile, .assistantParent),
            (false, "error", NSNull(), .assistantErrorNull),
            (false, "error", hostile, .assistantErrorString),
            (false, "error", [hostile: hostile], .assistantErrorObject),
            (false, "error", [hostile], .assistantErrorArray),
            (false, "error", true, .assistantErrorBoolean),
            (false, "error", false, .assistantErrorBoolean),
            (false, "error", 0, .assistantErrorNumber),
            (false, "error", 1, .assistantErrorNumber),
            (false, "error", 1.5, .assistantErrorNumber),
            (false, "message", nil, .assistantMessage),
            (false, "message", [hostile], .assistantMessage),
            (true, "id", nil, .assistantIdentity),
            (true, "id", hostile, .assistantIdentity),
            (true, "role", nil, .assistantRole),
            (true, "role", hostile, .assistantRole),
            (true, "content", nil, .assistantContentShape),
            (true, "content", [hostile], .assistantContentShape),
            (true, "content", [["type": hostile]], .assistantUnknown)
        ]
        for item in cases {
            var parser = try serverFailureParser()
            _ = try parser.consume(stream(["type": "message_start", "message": ["id": "current-message", "role": "assistant"]]))
            _ = try parser.consume(stream(["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]]))
            guard case .delta("visible prefix") = try parser.consume(stream(["type": "content_block_delta", "index": 0,
                "delta": ["type": "text_delta", "text": "visible prefix"]])) else { return XCTFail("Prefix must remain visible") }
            var frame = ordinaryAssistant()
            if item.message {
                var message = try XCTUnwrap(frame["message"] as? [String: Any])
                message[item.field] = item.value; frame["message"] = message
            } else { frame[item.field] = item.value }
            XCTAssertThrowsError(try parser.consume(json(frame))) { error in
                XCTAssertEqual(error as? NativeRuntimeError, .claudeTextProtocolRejected(item.expected), item.field)
                XCTAssertEqual(error.localizedDescription, item.expected.message)
                for privateValue in [hostile, "visible prefix", "current-message", sessionID] {
                    XCTAssertFalse(error.localizedDescription.contains(privateValue))
                    XCTAssertFalse(String(reflecting: error).contains(privateValue))
                }
            }
            XCTAssertNil(parser.result)
        }
    }

    func testReportedAuthenticationModelAndQuotaFailuresGiveSafeGuidance() throws {
        let marker = "Authorization: Bearer test-token; Cookie: test-cookie; qa@example.invalid"
        for (label, guide) in [
            ("authentication_failed", "Check Claude Code in Models settings"),
            ("model_not_found", "Choose an available Claude model"),
            ("rate_limit", "2030-01-01T00:00:00Z"),
        ] {
            var parser = try quotaTextParser(.candidate2_1_301)
            if label == "rate_limit" {
                _ = try parser.consume(quotaFrame(["status": "rejected", "resetsAt": 1_893_456_000]))
            }
            var frame = ordinaryAssistant()
            var message = try XCTUnwrap(frame["message"] as? [String: Any])
            message["content"] = [["type": "text", "text": marker]]
            frame["message"] = message
            frame["error"] = label
            XCTAssertThrowsError(try parser.consume(json(frame))) { error in
                XCTAssertTrue(error.localizedDescription.contains(guide), error.localizedDescription)
                for secret in ["test-token", "test-cookie", "qa@example.invalid", "Authorization:"] {
                    XCTAssertFalse(error.localizedDescription.contains(secret))
                    XCTAssertFalse(String(reflecting: error).contains(secret))
                }
            }
            XCTAssertNil(parser.result)
        }
    }

    /// The Claude half of the decoded and diagnostics columns of the 57B2 secret
    /// table. Every vendor-supplied field carries the synthetic secret.
    func testSecretTableClaudeRouteDecodedAndDiagnosticsForSevenCases() throws {
        let secret = "SYNTHETIC_SECRET token=fake-token Cookie: fake-cookie Authorization: Bearer fake account@example.invalid"
        let markers = ["SYNTHETIC_SECRET", "fake-token", "fake-cookie", "Bearer fake", "Authorization", "account@example.invalid"]
        func reported(_ label: String) throws -> Error {
            var parser = try quotaTextParser(.candidate2_1_301)
            var frame = ordinaryAssistant()
            var message = try XCTUnwrap(frame["message"] as? [String: Any])
            message["content"] = [["type": "text", "text": secret]]
            frame["message"] = message
            frame["error"] = label
            do { _ = try parser.consume(json(frame)); XCTFail(label); return NativeRuntimeError.timedOut }
            catch { XCTAssertNil(parser.result); return error }
        }
        func malformed() throws -> Error {
            var parser = try quotaTextParser(.candidate2_1_301)
            do {
                _ = try parser.consume(json(["type": "stream_event", "event": NSNull(), "token": secret, "session_id": sessionID, "uuid": UUID().uuidString]))
                XCTFail("malformed"); return NativeRuntimeError.timedOut
            } catch { return error }
        }
        // Child exit and a stream that ends without a final event are decided by the
        // client from the process state, so their failures carry no child payload at all.
        let cases: [(String, Error, String)] = [
            ("signed out", try reported("authentication_failed"), "Models settings"),
            ("usage limit", try reported("rate_limit"), "rate limit"),
            ("unknown model", try reported("model_not_found"), "Choose an available Claude model"),
            ("unclassified failure", try reported("unknown"), "claude-text-assistant-error-reported-unknown"),
            ("child exit", NativeRuntimeError.runtimeFailure(code: "claude-text-process-exit", message: ""), "stopped before finishing"),
            ("dropped connection", NativeRuntimeError.runtimeFailure(code: "claude-text-missing-result", message: ""), "without a final result"),
            ("malformed event", try malformed(), "claude-response-"),
        ]
        for (label, error, guide) in cases {
            let decoded = String(describing: error) + String(reflecting: error) + error.localizedDescription
            var diagnostics = ""
            if case .runtimeFailure(let code, _, _)? = error as? NativeRuntimeError {
                diagnostics = code + " " + NativeRuntimeFailurePresentation.message(code: code)
            }
            XCTAssertTrue((decoded + diagnostics).contains(guide), label + ": " + decoded)
            let decodedClean = !markers.contains(where: decoded.contains), diagnosticsClean = !markers.contains(where: diagnostics.contains)
            XCTAssertTrue(decodedClean, "decoded failure: " + label)
            XCTAssertTrue(diagnosticsClean, "diagnostics: " + label)
            print("SECRET-TABLE route=claude case=\"\(label)\" decoded=\(decodedClean ? "clean" : "LEAK") diagnostics=\(diagnosticsClean ? "clean" : "LEAK")")
        }
    }

    // MARK: 57B3: the real client, one realistic ending per case, with the exact failure code

    /// The real `NativeClaudeAccountClient` launches a fake child that replays pinned
    /// 2.1.301 frames built by this file's helpers. The child writes the synthetic
    /// secret to stderr before and after input. Each case asserts the exact code.
    /// "rejected:" marks the `claudeTextProtocolRejected(diagnostic)` form, which is how
    /// the real client reports a reported assistant error and an unrecognized frame.
    func testRealClaudeClientRaisesTheExactFailureCodeForEachCaseWithCleanStderr() async throws {
        let secret = "SYNTHETIC_SECRET token=fake-token Cookie: fake-cookie Authorization: Bearer fake account@example.invalid"
        let markers = ["SYNTHETIC_SECRET", "fake-token", "fake-cookie", "Bearer fake", "Authorization", "account@example.invalid"]
        func reported(_ label: String) throws -> Data {
            var frame = ordinaryAssistant()
            var message = try XCTUnwrap(frame["message"] as? [String: Any])
            message["content"] = [["type": "text", "text": secret]]
            frame["message"] = message
            frame["error"] = label
            return try json(frame)
        }
        let initFrame = try systemInit(version: "2.1.301", workspace: false)
        let malformedFrame = try json(["type": "stream_event", "event": NSNull(), "token": secret, "session_id": sessionID, "uuid": UUID().uuidString])
        let cases: [(label: String, post: [Data], ending: String, code: String)] = [
            ("signed out", [initFrame, try reported("authentication_failed")], "stay", "rejected:claude-text-assistant-error-reported-authentication-failed"),
            ("usage limit", [initFrame, try reported("rate_limit")], "stay", "rejected:claude-text-assistant-error-reported-rate-limit"),
            ("unknown model", [initFrame, try reported("model_not_found")], "stay", "rejected:claude-text-assistant-error-reported-model-not-found"),
            ("unclassified failure", [initFrame, try reported("unknown")], "stay", "rejected:claude-text-assistant-error-reported-unknown"),
            ("child exit", [initFrame], "exit", "claude-text-process-exit"),
            // Gap 1: the child exits with code 0 and never sends a result.
            ("dropped connection", [initFrame], "end", "claude-text-missing-result"),
            ("malformed event", [initFrame, malformedFrame], "stay", "malformed:stream-envelope"),
        ]
        for (label, post, ending, code) in cases {
            let root = URL(fileURLWithPath: "/private/tmp/FusionClaudeCases-" + UUID().uuidString)
            let base = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: root)
            defer { try? FileManager.default.removeItem(at: root) }
            try Data(Self.casePeer.utf8).write(to: root.appendingPathComponent("peer.py"))
            try (try ack(version: "2.1.301") + Data("\n".utf8)).write(to: root.appendingPathComponent("pre.jsonl"))
            try post.reduce(Data()) { $0 + $1 + Data("\n".utf8) }.write(to: root.appendingPathComponent("post.jsonl"))
            let profile = "(version 1)(allow default)(deny network*)(deny file-write*)(allow file-write* (subpath \"" + root.path + "\") (literal \"/dev/null\"))"
            let launch = NativeClaudeAccountLaunch(directory: base.directory, environment: base.environment,
                prefixArguments: ["-p", profile, "/usr/bin/python3", root.appendingPathComponent("peer.py").path, root.path, ending],
                lease: base.lease, protocolProfile: base.protocolProfile)
            XCTAssertEqual(launch.protocolProfile, .candidate2_1_301)
            let client = NativeClaudeAccountClient(launch: launch, workspaceCapability: .reviewedCommands)
            var thrown: Error?
            let captured = try await SubscriptionSecretCapture.standardError {
                let request = try NativeRuntimeGenerateRequest(requestID: requestID, prompt: "fixture only",
                    provider: .init(kind: .claude, providerId: "claude", modelId: "opus", baseUrl: ""),
                    timeout: .seconds(5), subscriptionConnectionID: UUID().uuidString)
                do { try await client.generateText(request) { _ in } } catch { thrown = error }
                _ = await client.disconnectState()
            }
            let error = try XCTUnwrap(thrown, label)
            let produced: String
            switch error as? NativeRuntimeError {
            case .runtimeFailure(let value, _, _)?: produced = value
            case .claudeTextProtocolRejected(let diagnostic)?: produced = "rejected:claude-text-" + diagnostic.rawValue
            case .claudeMalformedResponse(let diagnostic)?: produced = "malformed:" + diagnostic.rawValue
            default: XCTFail("\(label): expected a closed failure, got \(error)"); continue
            }
            XCTAssertEqual(produced, code, label)
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("input-read").path),
                          "The client must have written its input before the case ended: " + label)
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("stderr-written").path), label)
            let decoded = String(describing: error) + String(reflecting: error) + error.localizedDescription
            let stderrClean = !markers.contains(where: captured.contains), decodedClean = !markers.contains(where: decoded.contains)
            XCTAssertTrue(stderrClean, "captured stderr: " + label)
            XCTAssertTrue(decodedClean, "decoded failure: " + label)
            print("CLAUDE-CASE case=\"\(label)\" ending=\(ending) code=\(produced) stderr=\(stderrClean ? "clean" : "LEAK") decoded=\(decodedClean ? "clean" : "LEAK")")
        }
    }

    func testHistoryBearingSecondTurnAndRetryIgnoreNewDisplayFrameThroughRealClient() async throws {
        let frames = try [
            systemInit(version: "2.1.301", workspace: false),
            json(["type": "system", "subtype": "display_status", "session_id": sessionID,
                  "uuid": UUID().uuidString, "private": "SYNTHETIC_SECRET"]),
            stream(["type": "message_start", "message": ["id": "second-message", "role": "assistant",
                                                        "model": "claude-opus-5-5"]]),
            stream(["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]]),
            stream(["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "reply"]]),
            json(["type": "assistant", "session_id": sessionID, "parent_tool_use_id": NSNull(),
                  "message": ["id": "second-message", "role": "assistant", "model": "claude-opus-5-5",
                              "content": [["type": "text", "text": "reply"]]]]),
            stream(["type": "content_block_stop", "index": 0]),
            stream(["type": "message_delta", "delta": ["stop_reason": "end_turn"]]),
            stream(["type": "message_stop"]),
            json(["type": "result", "session_id": sessionID, "subtype": "success", "is_error": false,
                  "result": "reply"])
        ]
        for role in ["second turn", "retry branch"] {
            let root = URL(fileURLWithPath: "/private/tmp/FusionClaudeHistory-" + UUID().uuidString)
            let base = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: root)
            defer { try? FileManager.default.removeItem(at: root) }
            try Data(Self.casePeer.utf8).write(to: root.appendingPathComponent("peer.py"))
            try (try ack(version: "2.1.301") + Data("\n".utf8)).write(to: root.appendingPathComponent("pre.jsonl"))
            try frames.reduce(Data()) { $0 + $1 + Data("\n".utf8) }.write(to: root.appendingPathComponent("post.jsonl"))
            let profile = "(version 1)(allow default)(deny network*)(deny file-write*)(allow file-write* (subpath \"" + root.path + "\") (literal \"/dev/null\"))"
            let launch = NativeClaudeAccountLaunch(directory: base.directory, environment: base.environment,
                prefixArguments: ["-p", profile, "/usr/bin/python3", root.appendingPathComponent("peer.py").path, root.path, "end"],
                lease: base.lease, protocolProfile: base.protocolProfile)
            let client = NativeClaudeAccountClient(launch: launch)
            let history: [NativeChatHistoryMessage] = [.init(role: .user, content: "first question"),
                .init(role: .assistant, content: "first reply")]
            let request = try NativeRuntimeGenerateRequest(requestID: requestID, prompt: role,
                history: history, provider: .init(kind: .claude, providerId: "claude", modelId: "opus", baseUrl: ""),
                timeout: .seconds(5), subscriptionConnectionID: UUID().uuidString)
            var deltas = [String](), completions = [String]()
            try await client.generateText(request) { event in
                switch event {
                case .delta(let text): deltas.append(text)
                case .completed(let text, _, _): completions.append(text)
                default: break
                }
            }
            XCTAssertEqual(deltas, ["reply"], role)
            XCTAssertEqual(completions, ["reply"], role)
            let input = try String(contentsOf: root.appendingPathComponent("initialize.json"), encoding: .utf8)
            XCTAssertFalse(input.contains("first question"), role)
            let state = await client.disconnectState()
            XCTAssertEqual(state, .settled)
        }
    }

    @MainActor func testMissingCapabilityMetadataDoesNotTriggerFallbackWhenChildOmitsProtocol() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/FusionClaudeFallback-" + UUID().uuidString)
        let base = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: root)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(Self.casePeer.utf8).write(to: root.appendingPathComponent("peer.py"))
        let version = "2.1.319"
        try (ack(version: version) + Data("\n".utf8)).write(to: root.appendingPathComponent("pre.jsonl"))
        try (ack(version: version) + Data("\n".utf8)).write(to: root.appendingPathComponent("workspace-pre.jsonl"))
        var missing = try XCTUnwrap(JSONSerialization.jsonObject(with: systemInit(version: version)) as? [String: Any])
        missing["capabilities"] = Array(NativeClaudeProtocolProfile.candidateCapabilities.dropLast())
        try (json(missing) + Data("\n".utf8)).write(to: root.appendingPathComponent("workspace-post.jsonl"))
        let textFrames = try [systemInit(version: version, workspace: false),
            stream(["type": "message_start", "message": ["id": "reply-id", "role": "assistant", "model": "claude-opus-5-5"]]),
            stream(["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]]),
            stream(["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "plain reply"]]),
            json(["type": "assistant", "session_id": sessionID, "parent_tool_use_id": NSNull(),
                  "message": ["id": "reply-id", "role": "assistant", "model": "claude-opus-5-5",
                              "content": [["type": "text", "text": "plain reply"]]]]),
            stream(["type": "content_block_stop", "index": 0]),
            stream(["type": "message_delta", "delta": ["stop_reason": "end_turn"]]),
            stream(["type": "message_stop"]),
            json(["type": "result", "session_id": sessionID, "subtype": "success", "is_error": false, "result": "plain reply"])]
        try textFrames.reduce(Data()) { $0 + $1 + Data("\n".utf8) }.write(to: root.appendingPathComponent("post.jsonl"))
        let sandbox = "(version 1)(allow default)(deny network*)(deny file-write*)(allow file-write* (subpath \"" + root.path + "\") (literal \"/dev/null\"))"
        let launch = NativeClaudeAccountLaunch(directory: base.directory, environment: base.environment,
            prefixArguments: ["-p", sandbox, "/usr/bin/python3", root.appendingPathComponent("peer.py").path, root.path, "end"],
            lease: base.lease, protocolProfile: try .verified(version: version))
        let client = NativeClaudeAccountClient(launch: launch)
        let runtime = NativeClaudeTextRuntime { _ in
            .init(client: client, isCurrent: { true }, admitWorkspace: { _ in })
        }
        let provider = NativeLocalModelProvider(kind: .claude, providerId: "claude", modelId: "opus", baseUrl: "")
        let ticket = UUID().uuidString
        var agentEnabled = true
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: provider,
            configuration: { .init(provider: provider, subscriptionConnectionID: ticket, supportsSubscriptionWorkspaceReads: true) },
            workspaceBinding: {
                guard agentEnabled else { return nil }
                let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: NativeSubscriptionToolCatalog.readNames)
                return try NativeWorkspaceRunBinding(configuration: configuration) { _, _ in
                    XCTFail("Missing capability reached native tool")
                    return .init(success: false, output: "")
                }
            }, claudeAgentFallback: { _, _ in agentEnabled = false })
        pane.draft = "List files"
        XCTAssertTrue(pane.send())
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while pane.isRunning && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(pane.isRunning)
        XCTAssertNotNil(pane.errorMessage, "The child omitted its MCP handshake and result")
        XCTAssertTrue(agentEnabled, "Capability telemetry must not switch the native tool mode")
        XCTAssertEqual(pane.messages.map(\.content).first, "List files")
        let workspaceInput = try String(contentsOf: root.appendingPathComponent("workspace-input.json"), encoding: .utf8)
        XCTAssertEqual(workspaceInput, "1")
        let settled = await client.disconnectState()
        XCTAssertEqual(settled, .settled)
    }

    private static let casePeer = #"""
import json, os, sys
root, ending = sys.argv[1:3]
workspace = '--allowedTools' in sys.argv
prefix = 'workspace-' if workspace else ''
secret = 'SYNTHETIC_SECRET token=fake-token Cookie: fake-cookie Authorization: Bearer fake account@example.invalid'
def lines(name):
    with open(os.path.join(root, name)) as f:
        return f.read().splitlines()
print(secret, file=sys.stderr, flush=True)
open(os.path.join(root, 'stderr-written'), 'w').close()
initialize = sys.stdin.readline()
open(os.path.join(root, 'initialize.json'), 'w').write(initialize)
request_id = json.loads(initialize)['request_id']
for line in lines(prefix + 'pre.jsonl'): print(line.replace('profile-request', request_id), flush=True)
if sys.stdin.readline():
    if workspace: open(os.path.join(root, 'workspace-input.json'), 'w').write('1')
    else: open(os.path.join(root, 'input-read'), 'w').write('1')
print(secret, file=sys.stderr, flush=True)
for line in lines(prefix + 'post.jsonl'): print(line, flush=True)
if ending == 'exit': sys.exit(7)
if ending == 'stay': sys.stdin.read()
sys.exit(0)
"""#

    func testPublishedAssistantErrorIdentifiersRemainRejectedReportedLabelsOnlyForPinnedProfile() throws {
        let cases: [(String, NativeClaudeTextDiagnostic)] = [
            ("authentication_failed", .assistantReportedAuthenticationFailed),
            ("oauth_org_not_allowed", .assistantReportedOauthOrgNotAllowed),
            ("account_on_hold", .assistantReportedAccountOnHold),
            ("verification_required", .assistantReportedVerificationRequired),
            ("billing_error", .assistantReportedBillingError),
            ("rate_limit", .assistantReportedRateLimit),
            ("overloaded", .assistantReportedOverloaded),
            ("invalid_request", .assistantReportedInvalidRequest),
            ("model_not_found", .assistantReportedModelNotFound),
            ("server_error", .assistantReportedServerError),
            ("unknown", .assistantReportedUnknown),
            ("max_output_tokens", .assistantReportedMaxOutputTokens),
            ("cloud_credential_error", .assistantReportedCloudCredentialError)
        ]
        for profile in NativeClaudeProtocolProfile.allCases {
            for (reported, diagnostic) in cases {
                var parser = try quotaTextParser(profile)
                var frame = ordinaryAssistant()
                frame["error"] = reported
                let expected: NativeClaudeTextDiagnostic = profile.isCandidate ? diagnostic : .assistantErrorString
                XCTAssertThrowsError(try parser.consume(json(frame))) { error in
                    XCTAssertEqual(error as? NativeRuntimeError, .claudeTextProtocolRejected(expected))
                    XCTAssertEqual(error.localizedDescription, expected.message)
                    XCTAssertEqual(expected.rawValue.contains("-reported-"), profile.isCandidate)
                }
                XCTAssertNil(parser.result)
            }
        }
        for value in ["not_published", "authentication_failed ", "AUTHENTICATION_FAILED", "authentication_failed\u{0000}",
                      "authentication_faıled", "max_output_toKens", "PRIVATE https://invalid.example/?token=secret"] {
            var parser = try serverFailureParser()
            var frame = ordinaryAssistant()
            frame["error"] = value
            XCTAssertThrowsError(try parser.consume(json(frame))) { error in
                XCTAssertEqual(error as? NativeRuntimeError, .claudeTextProtocolRejected(.assistantErrorString))
                XCTAssertFalse(error.localizedDescription.contains(value))
                XCTAssertFalse(String(reflecting: error).contains(value))
            }
            XCTAssertNil(parser.result)
        }
    }

    func testCurrentAssistantWithoutPriorMessageStartRemainsRefused() throws {
        var parser = try serverFailureParser()
        XCTAssertThrowsError(try parser.consume(json(ordinaryAssistant()))) {
            XCTAssertEqual($0 as? NativeRuntimeError, .claudeTextProtocolRejected(.assistantBeforeMessageStart))
        }
        XCTAssertNil(parser.result)
    }

    func testAssistantToolAndForeignSessionRefusalKeepPrecedenceOverDiagnosticFields() throws {
        for (type, expected) in [("tool_use", NativeClaudeTextDiagnostic.assistantTool), ("server_tool_use", .assistantServerTool)] {
            var frame = ordinaryAssistant(), message = try XCTUnwrap(ordinaryAssistant()["message"] as? [String: Any])
            message["content"] = [["type": type, "name": "untrusted-tool", "input": ["private": "untrusted"]]]
            frame["message"] = message; frame["error"] = "authentication_failed"; frame["parent_tool_use_id"] = "untrusted"
            var parser = try serverFailureParser()
            XCTAssertThrowsError(try parser.consume(json(frame))) {
                XCTAssertEqual($0 as? NativeRuntimeError, .claudeTextProtocolRejected(expected))
            }
            XCTAssertNil(parser.result)
            frame["session_id"] = UUID().uuidString
            var foreign = try serverFailureParser()
            XCTAssertThrowsError(try foreign.consume(json(frame))) {
                XCTAssertEqual($0 as? NativeRuntimeError, .foreignResponse(expected: "current Claude session", actual: "another session"))
            }
            XCTAssertNil(foreign.result)
        }
    }

    private func ordinaryAssistant() -> [String: Any] {
        ["type": "assistant", "session_id": sessionID, "uuid": UUID().uuidString, "parent_tool_use_id": NSNull(),
         "message": ["id": "current-message", "role": "assistant", "content": [["type": "text", "text": "visible prefix"]]]]
    }

    func test75USideChatAPIErrorWithoutHTTPStatusOrOriginUsesProviderFailure() throws {
        var parser = try serverFailureParser(profile: .candidate2_1_318)
        var frame = try serverFailure()
        frame.removeValue(forKey: "api_error_status")
        frame.removeValue(forKey: "api_error_origin")
        XCTAssertEqual(frame.keys.sorted(),
            ["error", "is_api_error_message", "message", "parent_tool_use_id", "session_id", "timestamp", "type", "uuid"])
        let text = "Claude could not start the model right now. Try again."
        var message = try XCTUnwrap(frame["message"] as? [String: Any])
        message["content"] = [["type": "text", "text": text]]
        frame["message"] = message
        XCTAssertThrowsError(try parser.consume(json(frame))) {
            XCTAssertEqual(NativeClaudePlainFailure(.streamParse, $0).code, .result(.providerResult))
            XCTAssertEqual(($0 as? LocalizedError)?.errorDescription, text)
        }
        XCTAssertNil(parser.result)
    }

    func testObservedCandidateServerFailureIsNotAnAssistantAnswer() throws {
        var parser = try serverFailureParser()
        XCTAssertThrowsError(try parser.consume(json(serverFailure()))) {
            XCTAssertEqual(($0 as? NativeClaudeReportedAPIError)?.failure, NativeClaudeTextFailure.providerResult.error)
        }
        XCTAssertNil(parser.result)
    }

    func testObservedServerFailurePreservesEarlierPartialDeltaWithoutCompletion() throws {
        var parser = try serverFailureParser()
        for event: [String: Any] in [
            ["type": "message_start", "message": ["id": "partial-message", "role": "assistant", "model": "claude-opus-5-5"]],
            ["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]]
        ] { _ = try parser.consume(stream(event)) }
        let action = try parser.consume(stream(["type": "content_block_delta", "index": 0,
                                               "delta": ["type": "text_delta", "text": "Retain this unfinished text."]]))
        guard case .delta(let text) = action else { return XCTFail("Expected the original partial text") }
        XCTAssertEqual(text, "Retain this unfinished text.")
        XCTAssertThrowsError(try parser.consume(json(serverFailure()))) {
            XCTAssertEqual(($0 as? NativeClaudeReportedAPIError)?.failure, NativeClaudeTextFailure.providerResult.error)
        }
        XCTAssertNil(parser.result)
    }

    func testServerFailureDoesNotBroadenLegacyOrUninitializedProtocol() throws {
        for initialized in [false, true] {
            var legacy = NativeClaudeTextResponse(requestID: requestID, model: "opus")
            if initialized {
                _ = try legacy.consume(ack())
                _ = try legacy.consume(systemInit(version: "2.1.133", workspace: false))
            }
            try assertNotProviderFailure(&legacy, frame: serverFailure())
        }
        var fresh = NativeClaudeTextResponse(requestID: requestID, model: "opus", protocolProfile: .candidate2_1_301)
        try assertNotProviderFailure(&fresh, frame: serverFailure())
    }

    func testServerFailureRejectsForeignIdentityReplayAndInvalidErrorSignal() throws {
        let changes: [(String, Any)] = [
            ("session_id", UUID().uuidString), ("uuid", "invalid"), ("uuid", prefaceID), ("uuid", prefaceID.lowercased()),
            ("parent_tool_use_id", "tool-private"),
            ("is_api_error_message", false), ("is_api_error_message", 1)
        ]
        for (key, value) in changes {
            var frame = try serverFailure(); frame[key] = value
            var parser = try serverFailureParser(prefaced: true)
            try assertNotProviderFailure(&parser, frame: frame)
        }
        for key in ["type", "message", "parent_tool_use_id", "session_id", "uuid", "is_api_error_message"] {
            for replacement: Any? in [nil, NSNull()] {
                if key == "parent_tool_use_id", replacement != nil { continue }
                var frame = try serverFailure(); frame[key] = replacement
                var parser = try serverFailureParser()
                try assertNotProviderFailure(&parser, frame: frame)
            }
        }
    }

    func testServerFailureRejectsChangedMessageIdentity() throws {
        for (key, value) in [("id", "invalid"), ("role", "user"), ("type", "tool_result")] {
            var frame = try serverFailure()
            var message = try XCTUnwrap(frame["message"] as? [String: Any])
            message[key] = value
            frame["message"] = message
            var parser = try serverFailureParser()
            try assertNotProviderFailure(&parser, frame: frame)
        }
        for key in ["id", "role", "type"] {
            var frame = try serverFailure()
            var message = try XCTUnwrap(frame["message"] as? [String: Any])
            message.removeValue(forKey: key)
            frame["message"] = message
            var parser = try serverFailureParser()
            try assertNotProviderFailure(&parser, frame: frame)
        }
    }

    func testReportedAPIErrorDiscardsVendorMetadataAndToolShapedDiagnostics() throws {
        var frame = try serverFailure()
        frame["error"] = "future_error_category"
        frame["api_error_status"] = ["future": 1]
        frame["timestamp"] = NSNull()
        var message = try XCTUnwrap(frame["message"] as? [String: Any])
        message["content"] = [["type": "tool_use", "id": "inert", "name": "readFile", "input": [:]]]
        message["usage"] = ["future": 123]
        frame["message"] = message
        var parser = try serverFailureParser(profile: .candidate2_1_318)
        XCTAssertThrowsError(try parser.consume(json(frame))) {
            XCTAssertEqual(($0 as? NativeClaudeReportedAPIError)?.failure, NativeClaudeTextFailure.providerResult.error)
        }
        XCTAssertNil(parser.result)
    }

    func testServerFailureRejectsPreviouslyStreamedMessageUUIDAcrossCaseVariants() throws {
        let id = "8A8C41F0-1A3C-4BF3-AB7B-177CD08E63E8"
        for earlier in [id, id.lowercased()] {
            var parser = try serverFailureParser()
            _ = try parser.consume(stream(["type": "message_start", "message": [
                "id": earlier, "role": "assistant", "model": "claude-opus-5-5"]]))
            try assertNotProviderFailure(&parser, frame: serverFailure())
        }
    }

    func testServerFailureShowsOnlyItsTextAndKeepsDiagnosticsRedacted() throws {
        var frame = try serverFailure(), message = try XCTUnwrap(frame["message"] as? [String: Any])
        let opaque = "PRIVATE-FIXTURE https://invalid.example/?token=not-real <script>untrusted</script>"
        message["content"] = [["type": "text", "text": opaque]]; frame["message"] = message
        var parser = try serverFailureParser()
        XCTAssertThrowsError(try parser.consume(json(frame))) { error in
            XCTAssertEqual((error as? NativeClaudeReportedAPIError)?.failure, NativeClaudeTextFailure.providerResult.error)
            XCTAssertEqual(error.localizedDescription, opaque)
            XCTAssertEqual(NativeClaudePlainFailure(.streamParse, error).code, .result(.providerResult))
            XCTAssertFalse(String(reflecting: error).contains(opaque))
        }
        XCTAssertNil(parser.result)
    }

    func testServerFailureIgnoresUsageAndToolCountersWithoutCompletingTheReply() throws {
        let changes: [(String, Any)] = [
            ("input_tokens", true), ("output_tokens", 1), ("cache_creation_input_tokens", "0"),
            ("cache_read_input_tokens", -1), ("iterations", []), ("unexpected", NSNull()),
            ("server_tool_use", ["web_search_requests": 1, "web_fetch_requests": 0]),
            ("server_tool_use", ["web_search_requests": 0]),
            ("cache_creation", ["ephemeral_1h_input_tokens": false, "ephemeral_5m_input_tokens": 0])
        ]
        for (key, value) in changes {
            var frame = try serverFailure(), message = try XCTUnwrap(frame["message"] as? [String: Any])
            var usage = try XCTUnwrap(message["usage"] as? [String: Any])
            usage[key] = value; message["usage"] = usage; frame["message"] = message
            var parser = try serverFailureParser()
            XCTAssertThrowsError(try parser.consume(json(frame))) {
                XCTAssertEqual(($0 as? NativeClaudeReportedAPIError)?.failure, NativeClaudeTextFailure.providerResult.error)
            }
            XCTAssertNil(parser.result)
        }
    }

    func testCandidateQuotaMetadataAfterDeltaRemainsAdvisoryUntilExactTextResult() throws {
        var parser = try quotaTextParser(.candidate2_1_301)
        _ = try parser.consume(stream(["type": "message_start", "message": ["id": "quota-message", "role": "assistant"]]))
        _ = try parser.consume(stream(["type": "content_block_start", "index": 0,
            "content_block": ["type": "text", "text": ""]]))
        guard case .delta(let text) = try parser.consume(stream(["type": "content_block_delta", "index": 0,
            "delta": ["type": "text_delta", "text": "323"]])) else { return XCTFail("Expected streamed answer") }
        XCTAssertEqual(text, "323")
        guard case .none = try parser.consume(quotaFrame(candidateQuotaInfo)) else {
            return XCTFail("Quota metadata must not emit text, authority or completion")
        }
        XCTAssertNil(parser.result)
        _ = try parser.consume(stream(["type": "content_block_stop", "index": 0]))
        _ = try parser.consume(stream(["type": "message_stop"]))
        _ = try parser.consume(json(["type": "assistant", "session_id": sessionID, "uuid": UUID().uuidString,
            "parent_tool_use_id": NSNull(), "message": ["id": "quota-message", "role": "assistant",
                "content": [["type": "text", "text": "323"]]]]))
        _ = try parser.consume(json(["type": "result", "session_id": sessionID, "uuid": UUID().uuidString,
            "subtype": "success", "is_error": false, "result": "323"]))
        XCTAssertEqual(parser.result, "323")
        XCTAssertNoThrow(try parser.consume(quotaFrame(candidateQuotaInfo)))
    }

    func testCandidateQuotaMetadataIsInertInWorkspaceAndLegacyRejectsIt() throws {
        var session = try quotaWorkspace(.candidate2_1_301)
        XCTAssertTrue(try session.receive(quotaFrame(candidateQuotaInfo)).isEmpty)
        XCTAssertTrue(session.handshakeAccepted)
        XCTAssertFalse(session.failed)
        XCTAssertNil(session.terminalCandidate)
        var oldText = try quotaTextParser(.pinned2_1_133)
        XCTAssertThrowsError(try oldText.consume(quotaFrame(candidateQuotaInfo))) {
            XCTAssertEqual($0 as? NativeRuntimeError, .claudeTextProtocolRejected(.topRateLimit))
        }
        var oldWorkspace = try quotaWorkspace(.pinned2_1_133)
        XCTAssertThrowsError(try oldWorkspace.receive(quotaFrame(candidateQuotaInfo)))
        XCTAssertTrue(oldWorkspace.failed)
        // Keep legacy fractional telemetry compatibility; current reset fields are integers.
        XCTAssertTrue(NativeClaudeRateLimitInfoValidator.accepts(["status": "allowed", "resetsAt": 123.5],
                                                                profile: .pinned2_1_133))
        XCTAssertFalse(NativeClaudeRateLimitInfoValidator.accepts(["status": "allowed", "resetsAt": 123.5],
                                                                 profile: .candidate2_1_301))
    }

    func testFamilyQuotaPayloadDriftCannotAffectAResult() throws {
        var changes: [(String, Any)] = [
            ("rateLimitType", "private-vendor"), ("limitScope", "workspace"), ("errorCode", "other"),
            ("resetsAt", 1.5), ("overageResetsAt", true), ("resetsAt", 9_007_199_254_740_992 as Int64),
            ("utilization", true), ("surpassedThreshold", "1"), ("tool", "Read"), ("grant", "approved"),
            ("unifiedWindows", NSNull()), ("unifiedWindows", []),
            ("unifiedWindows", ["seven_day_opus": ["utilization": 0.1, "resetsAt": 1]]),
            ("unifiedWindows", ["five_hour": ["utilization": 0.1]]),
            ("unifiedWindows", ["five_hour": ["utilization": false, "resetsAt": 1]]),
            ("unifiedWindows", ["five_hour": ["utilization": 0.1, "resetsAt": 1.5]]),
            ("unifiedWindows", ["five_hour": ["utilization": 0.1, "resetsAt": 1, "tool": "Read"]]),
            ("overagePeriodMonthly", [:]), ("overagePeriodChannel", ["utilization": NSNull()]),
            ("overagePeriodMonthly", ["utilization": 0.1, "approved": true])
        ]
        for key in ["overageInUse", "overageEnabled", "rateLimitGraceActive", "canUserPurchaseCredits",
                    "hasChargeableSavedPaymentMethod"] {
            changes += [(key, 1), (key, "true"), (key, NSNull())]
        }
        for (key, value) in changes {
            var info = candidateQuotaInfo; info[key] = value
            let frame = try quotaFrame(info)
            var text = try quotaTextParser(.candidate2_1_301)
            XCTAssertNoThrow(try text.consume(frame), key)
            XCTAssertNil(text.result)
            var workspace = try quotaWorkspace(.candidate2_1_301)
            XCTAssertTrue(try workspace.receive(frame).isEmpty, key)
            XCTAssertFalse(workspace.failed)
            XCTAssertNil(workspace.terminalCandidate)
        }
        for value in [Double.infinity, -Double.infinity, Double.nan] {
            XCTAssertFalse(NativeClaudeRateLimitInfoValidator.accepts(["status": "allowed", "utilization": value],
                                                                     profile: .candidate2_1_301))
        }
    }

    func testCandidateQuotaStillRejectsForeignReplayAndDuplicateNestedFields() throws {
        for variant in ["foreign", "replay", "duplicate"] {
            var frame = try quotaFrame(candidateQuotaInfo)
            if variant == "foreign" || variant == "authority" {
                var object = try XCTUnwrap(JSONSerialization.jsonObject(with: frame) as? [String: Any])
                if variant == "foreign" { object["session_id"] = UUID().uuidString }
                else { object["tool_input"] = ["command": "not authorized"] }
                frame = try json(object)
            } else if variant == "duplicate" {
                let original = frame
                let raw = String(decoding: frame, as: UTF8.self)
                frame = Data(raw.replacingOccurrences(of: "\"unifiedWindows\":{",
                    with: "\"unifiedWindows\":{\"five_hour\":{},").utf8)
                XCTAssertNotEqual(frame, original)
            }
            var text = try quotaTextParser(.candidate2_1_301)
            var workspace = try quotaWorkspace(.candidate2_1_301)
            if variant == "replay" {
                _ = try text.consume(frame)
                _ = try workspace.receive(frame)
            }
            XCTAssertThrowsError(try text.consume(frame), variant)
            XCTAssertThrowsError(try workspace.receive(frame), variant)
            XCTAssertTrue(workspace.failed)
        }
    }

    // Synthetic values from the pinned 2.1.301 schema, never a captured account frame.
    private var candidateQuotaInfo: [String: Any] {
        ["status": "rejected", "rateLimitType": "seven_day_overage_included", "resetsAt": 123,
         "utilization": 1.25, "overageStatus": "allowed", "overageResetsAt": 456,
         "isUsingOverage": false, "overageInUse": true, "overageEnabled": false,
         "rateLimitGraceActive": true, "canUserPurchaseCredits": false, "hasChargeableSavedPaymentMethod": true,
         "limitScope": "group_pool", "errorCode": "credits_required", "surpassedThreshold": 1.1,
         "unifiedWindows": ["five_hour": ["utilization": 1.25, "resetsAt": 123],
                            "seven_day": ["utilization": 0.5, "resetsAt": 456],
                            "seven_day_overage_included": ["utilization": 0.25, "resetsAt": 789]],
         "overagePeriodMonthly": ["utilization": 1.1], "overagePeriodChannel": ["utilization": 0.25]]
    }

    private func quotaFrame(_ info: [String: Any], uuid: String = UUID().uuidString) throws -> Data {
        try json(["type": "rate_limit_event", "rate_limit_info": info, "uuid": uuid, "session_id": sessionID])
    }

    private func quotaTextParser(_ profile: NativeClaudeProtocolProfile) throws -> NativeClaudeTextResponse {
        var parser = NativeClaudeTextResponse(requestID: requestID, model: "opus", protocolProfile: profile)
        _ = try parser.consume(ack(version: profile.rawValue))
        _ = try parser.consume(systemInit(version: profile.rawValue, workspace: false))
        return parser
    }

    private func quotaWorkspace(_ profile: NativeClaudeProtocolProfile) throws -> NativeClaudeWorkspaceSession {
        var session = try workspace(profile)
        var actions = try session.receive(mcpInitialize(version: profile.rawValue))
        actions += try session.receive(control("quota-initialized", message: ["method": "notifications/initialized", "jsonrpc": "2.0"]))
        actions += try session.receive(control("quota-tools", message: ["method": "tools/list", "jsonrpc": "2.0", "id": 1]))
        actions += try session.receive(ack(version: profile.rawValue))
        actions += try session.receive(systemInit(version: profile.rawValue))
        for action in actions {
            let token: NativeClaudeWorkspaceSession.SetupWriteToken
            switch action {
            case .sendControl(let value, _), .sendUserInput(let value): token = value
            default: throw NativeSubscriptionToolError.invalidPhase
            }
            try session.setupWriteBegan(token)
            _ = try session.setupWriteSucceeded(token)
        }
        XCTAssertTrue(session.handshakeAccepted)
        return session
    }

    private func serverFailure() throws -> [String: Any] {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/claude_2_1_301_server_error.json")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
    }
    private func serverFailureParser(prefaced: Bool = false, profile: NativeClaudeProtocolProfile = .candidate2_1_301)
        throws -> NativeClaudeTextResponse {
        var parser = NativeClaudeTextResponse(requestID: requestID, model: "opus", protocolProfile: profile)
        if prefaced { _ = try parser.consume(preface()) }
        _ = try parser.consume(ack(version: profile.rawValue))
        _ = try parser.consume(systemInit(version: profile.rawValue, workspace: false))
        return parser
    }
    private func stream(_ event: [String: Any]) throws -> Data {
        try json(["type": "stream_event", "event": event, "session_id": sessionID,
                  "uuid": UUID().uuidString, "parent_tool_use_id": NSNull()])
    }
    private func assertNotProviderFailure(_ parser: inout NativeClaudeTextResponse, frame: [String: Any]) throws {
        XCTAssertThrowsError(try parser.consume(json(frame))) {
            XCTAssertFalse($0 is NativeClaudeReportedAPIError)
            XCTAssertNotEqual($0 as? NativeRuntimeError, NativeClaudeTextFailure.providerResult.error)
        }
        XCTAssertNil(parser.result)
    }

    private func workspace(_ profile: NativeClaudeProtocolProfile,
                           limits: NativeClaudeWorkspaceSession.Limits = .production) throws -> NativeClaudeWorkspaceSession {
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: NativeSubscriptionToolCatalog.readNames)
        return try NativeClaudeWorkspaceSession(runID: UUID(), initializeID: .init(requestID), selectedModel: "opus",
            catalog: .init(configuration: configuration), limits: limits, protocolProfile: profile)
    }
    private func json(_ value: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: value) }
    private func prefaceObject() -> [String: Any] {
        ["type": "system", "subtype": "ui_invalidate", "event": "ui.render", "uuid": prefaceID, "session_id": sessionID]
    }
    private func preface() throws -> Data { try json(prefaceObject()) }
    private func malformedPrefaces() throws -> [Data] {
        var frames = [[String: Any]]()
        for (key, value) in [("subtype", "unknown"), ("event", "ui.other"),
                             ("uuid", "not-a-uuid"), ("session_id", "not-a-uuid")] {
            var frame = prefaceObject(); frame[key] = value; frames.append(frame)
        }
        for key in prefaceObject().keys {
            var frame = prefaceObject(); frame.removeValue(forKey: key); frames.append(frame)
        }
        var result = try frames.map(json)
        result.append(Data(#"{"type":"system","type":"system","subtype":"ui_invalidate","event":"ui.render","uuid":"B51923D9-0C7E-4C45-AE6F-DB93CE42F7CC","session_id":"E57E01A0-A645-44B5-959A-590706CDA613"}"#.utf8))
        return result
    }
    private func ack(version: Any? = nil, model: String = "opus", candidateShape: Bool? = nil) throws -> Data {
        var payload: [String: Any] = ["commands": [], "models": [["value": model]]]
        payload["claude_code_version"] = version
        var response: [String: Any] = ["subtype": "success", "request_id": requestID, "response": payload]
        if candidateShape ?? ((version as? String).map { $0 != "2.1.133" } ?? false) {
            response["pending_permission_requests"] = [Any]()
            response["pending_user_dialog_requests"] = [Any]()
            if let value = version as? String, let profile = try? NativeClaudeProtocolProfile.verified(version: value),
               profile.isAtLeast318 { response["pending_elicitation_requests"] = [Any]() }
        }
        return try json(["type": "control_response", "response": response])
    }
    private func control(_ id: String, message: [String: Any]) throws -> Data {
        try json(["type": "control_request", "request_id": id,
                  "request": ["subtype": "mcp_message", "server_name": "fusion", "message": message]])
    }
    private func mcpInitialize(version: String) throws -> Data {
        try control("mcp-initialize", message: ["method": "initialize", "jsonrpc": "2.0", "id": 0,
            "params": ["protocolVersion": "2025-11-25", "capabilities": [:], "clientInfo": [
                "name": "claude-code", "title": "Claude Code", "version": version,
                "description": "Anthropic's agentic coding tool", "websiteUrl": "https://claude.com/claude-code"]]])
    }
    private func systemInit(version: Any?, workspace: Bool = true, uuid: String = UUID().uuidString) throws -> Data {
        var frame: [String: Any] = ["type": "system", "subtype": "init", "cwd": "/private/tmp/neutral", "session_id": sessionID,
            "tools": workspace ? NativeSubscriptionToolCatalog.readNames.map { "mcp__fusion__" + $0 } : [],
            "mcp_servers": workspace ? [["name": "fusion", "status": "connected"]] : [], "model": "claude-opus-5-5",
            "permissionMode": "dontAsk", "slash_commands": [], "apiKeySource": "fixture", "output_style": "default",
            "agents": ["Explore"], "skills": [], "plugins": [], "analytics_disabled": true, "uuid": uuid, "fast_mode_state": "off"]
        frame["claude_code_version"] = version
        if version as? String != "2.1.133", workspace {
            frame["additional_directories"] = [Any]()
            frame["original_cwd"] = frame["cwd"]
            frame["capabilities"] = NativeClaudeProtocolProfile.candidateCapabilities
            frame["per_turn_effort_active"] = true
            frame["product_feedback_disabled"] = true
            frame["view_mode"] = "default"
            frame["fast_mode_disabled_reason"] = "sdk_opt_in_required"
            frame["mcp_servers"] = [["name": "fusion", "status": "connected", "source": "sdk"]]
        }
        return try json(frame)
    }
}
