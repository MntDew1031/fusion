import Foundation
import XCTest
@testable import FusionMac

/// 57D: Claude Code 2.1.318 and the Retry top-level user frame, driven through the
/// real text client and a fake child. Frame shapes follow the published stream-json
/// schema of each version; no vendor program, account or network is used.
final class NativeClaude2_1_318ProtocolTests: XCTestCase {
    private let requestID = "profile-request"
    private let sessionID = "E57E01A0-A645-44B5-959A-590706CDA613"
    private static let secret = "SYNTHETIC_SECRET"

    private let initMarker = Data("INIT".utf8)
    private struct Outcome { var deltas = [String](); var completions = [String](); var code: String? }

    // MARK: 2.1.318

    func testVersion318SecondTurnStreamsTextAndKeepsThinkingTokensAsMetadata() async throws {
        let outcome = try await run(version: "2.1.318", history: true, post: [
            systemInit("2.1.318"),
            thinkingTokens(estimated: 12, delta: 12),
            stream(["type": "message_start", "message": ["id": "m1", "role": "assistant", "model": "claude-opus-5-5"]]),
            stream(["type": "content_block_start", "index": 0, "content_block": ["type": "thinking", "thinking": ""]]),
            stream(["type": "content_block_delta", "index": 0, "delta": ["type": "thinking_delta", "thinking": Self.secret]]),
            thinkingTokens(estimated: 40, delta: 28),
            mirror("m1", ["type": "thinking", "thinking": Self.secret, "signature": "sig"]),
            stream(["type": "content_block_stop", "index": 0]),
            stream(["type": "content_block_start", "index": 1, "content_block": ["type": "text", "text": ""]]),
            stream(["type": "content_block_delta", "index": 1, "delta": ["type": "text_delta", "text": "reply"]]),
            mirror("m1", ["type": "text", "text": "reply"]),
            stream(["type": "content_block_stop", "index": 1]),
            stream(["type": "message_delta", "delta": ["stop_reason": "end_turn"]]),
            stream(["type": "message_stop"]),
            result("reply", extra: ["credential_expires_at": "2026-11-16T00:00:00Z"])
        ])
        XCTAssertNil(outcome.code)
        XCTAssertEqual(outcome.deltas, ["reply"])
        XCTAssertEqual(outcome.completions, ["reply"])
    }

    func testRetryBranchWithHistoryHidesTheMaxTokensRecoveryFrameOnBothVersions() async throws {
        for version in ["2.1.301", "2.1.318"] {
            let outcome = try await run(version: version, history: true, post: maxTokensRecovery(recovery: [syntheticUser()]))
            XCTAssertNil(outcome.code, version)
            XCTAssertEqual(outcome.deltas, ["part one", " part two"], version)
            XCTAssertEqual(outcome.completions, ["part one part two"], version)
        }
    }

    func testExactEchoOfTheSentTurnIsAcceptedOnceAndNeverShown() async throws {
        for version in ["2.1.301", "2.1.318"] {
            let outcome = try await run(version: version, history: true, post: [systemInit(version), Data("ECHO".utf8)] + ordinaryReply())
            XCTAssertNil(outcome.code, version)
            XCTAssertEqual(outcome.deltas, ["reply"], version)
            XCTAssertEqual(outcome.completions, ["reply"], version)
        }
    }

    func testMismatchedEchoAndOutOfPlaceUserFramesAreRefused() async throws {
        let cases: [(String, [Data])] = [
            ("mismatched echo", [initMarker, Data("ECHO-MISMATCH".utf8)] + ordinaryReply()),
            ("second echo", [initMarker, Data("ECHO".utf8), Data("ECHO".utf8)] + ordinaryReply()),
            ("synthetic before any max_tokens stop", [initMarker, try syntheticUser()] + ordinaryReply()),
            ("two recovery frames for one stop", maxTokensRecovery(recovery: [try syntheticUser(), try syntheticUser()])),
            ("plain user frame", [initMarker, try user(["isSynthetic": false])] + ordinaryReply()),
            ("echo with attachments", [initMarker, Data("ECHO-ATTACHMENT".utf8)] + ordinaryReply()),
            ("tool result user frame", [initMarker, try user(["isSynthetic": false],
                content: [["type": "tool_result", "tool_use_id": "t", "content": Self.secret]])] + ordinaryReply())
        ]
        for version in ["2.1.301", "2.1.318"] {
            for (label, post) in cases {
                let outcome = try await run(version: version, history: true, post: post)
                XCTAssertEqual(outcome.code, "rejected:claude-text-top-user-echo", version + " " + label)
                XCTAssertFalse(outcome.deltas.joined().contains(Self.secret), version + " " + label)
                XCTAssertTrue(outcome.completions.isEmpty, version + " " + label)
            }
        }
    }

    func testThinkingTelemetryPayloadIsInertButInvalidEnvelopeIsRefused() async throws {
        let cases: [(String, [String: Any])] = [
            ("text-bearing field", ["text": Self.secret]),
            ("string estimate", ["estimated_tokens": "12"]),
            ("negative total", ["estimated_tokens": -1]),
            ("fractional delta", ["estimated_tokens_delta": 1.5]),
            ("bad uuid", ["uuid": "not-a-uuid"]),
            ("bad user message uuid", ["user_message_uuid": Self.secret])
        ]
        for version in ["2.1.301", "2.1.318"] {
            for (label, change) in cases {
                var frame = try XCTUnwrap(JSONSerialization.jsonObject(with: thinkingTokens(estimated: 3, delta: 3)) as? [String: Any])
                frame.merge(change) { $1 }
                let outcome = try await run(version: version, history: false,
                    post: [systemInit(version), json(frame),
                           stream(["type": "display_progress", "hint": "synthetic"])] + ordinaryReply())
                if label == "bad uuid" {
                    XCTAssertEqual(outcome.code, "rejected:claude-text-system-thinking-tokens", version + " " + label)
                    XCTAssertTrue(outcome.completions.isEmpty, version + " " + label)
                } else {
                    XCTAssertNil(outcome.code, version + " " + label)
                    XCTAssertEqual(outcome.completions, ["reply"], version + " " + label)
                    XCTAssertFalse(outcome.deltas.joined().contains(Self.secret), version + " " + label)
                }
            }
        }
    }

    func testVersion318AcknowledgementNeedsItsOwnProfileAndEmptyElicitations() async throws {
        // A 2.1.318 acknowledgement is refused by the 2.1.301 profile, and a pending
        // elicitation is never silently dropped.
        let wrong = try await run(version: "2.1.318", profileVersion: "2.1.301", history: false,
                                  post: [systemInit("2.1.318")] + ordinaryReply())
        XCTAssertEqual(wrong.code, "rejected:claude-text-initialize-identity")
        let pending = try await run(version: "2.1.318", history: false, post: [systemInit("2.1.318")] + ordinaryReply(),
                                    pendingElicitations: [["id": "e"]])
        XCTAssertEqual(pending.code, "rejected:claude-text-initialize-identity")
    }

    // MARK: Harness

    private func run(version: String, profileVersion: String? = nil, history: Bool, post: [Data],
                     pendingElicitations: [Any] = []) async throws -> Outcome {
        let profile = try XCTUnwrap(NativeClaudeProtocolProfile(rawValue: profileVersion ?? version),
                                    "Fusion has no protocol profile for Claude Code " + (profileVersion ?? version))
        let root = URL(fileURLWithPath: "/private/tmp/FusionClaude318-" + UUID().uuidString)
        let base = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: root)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(Self.peer.utf8).write(to: root.appendingPathComponent("peer.py"))
        try (try ack(version: version, pendingElicitations: pendingElicitations) + Data("\n".utf8))
            .write(to: root.appendingPathComponent("pre.jsonl"))
        let frames = try post.map { $0 == initMarker ? try systemInit(version) : $0 }
        try frames.reduce(Data()) { $0 + $1 + Data("\n".utf8) }.write(to: root.appendingPathComponent("post.jsonl"))
        let sandbox = "(version 1)(allow default)(deny network*)(deny file-write*)(allow file-write* (subpath \"" + root.path + "\") (literal \"/dev/null\"))"
        let launch = NativeClaudeAccountLaunch(directory: base.directory, environment: base.environment,
            prefixArguments: ["-p", sandbox, "/usr/bin/python3", root.appendingPathComponent("peer.py").path, root.path, sessionID],
            lease: base.lease, protocolProfile: profile)
        let client = NativeClaudeAccountClient(launch: launch)
        let earlier: [NativeChatHistoryMessage] = history
            ? [.init(role: .user, content: "first question"), .init(role: .assistant, content: "first reply")] : []
        let request = try NativeRuntimeGenerateRequest(requestID: requestID, prompt: "current question",
            history: earlier, provider: .init(kind: .claude, providerId: "claude", modelId: "opus", baseUrl: ""),
            timeout: .seconds(5), subscriptionConnectionID: UUID().uuidString)
        var outcome = Outcome()
        do {
            try await client.generateText(request) { event in
                switch event {
                case .delta(let text): outcome.deltas.append(text)
                case .completed(let text, _, _): outcome.completions.append(text)
                default: break
                }
            }
        } catch let error as NativeRuntimeError {
            switch error {
            case .runtimeFailure(let value, _, _): outcome.code = value
            case .claudeTextProtocolRejected(let diagnostic): outcome.code = "rejected:claude-text-" + diagnostic.rawValue
            default: outcome.code = "other:" + String(describing: error)
            }
        }
        _ = await client.disconnectState()
        return outcome
    }

    private func ordinaryReply() -> [Data] {
        [stream(["type": "message_start", "message": ["id": "m1", "role": "assistant", "model": "claude-opus-5-5"]]),
         stream(["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]]),
         stream(["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "reply"]]),
         mirror("m1", ["type": "text", "text": "reply"]),
         stream(["type": "content_block_stop", "index": 0]),
         stream(["type": "message_delta", "delta": ["stop_reason": "end_turn"]]),
         stream(["type": "message_stop"]),
         result("reply")]
    }

    /// One message stopped by max_tokens, the CLI's recovery user row(s), then the continuation.
    private func maxTokensRecovery(recovery: [Data]) -> [Data] {
        [initMarker,
         stream(["type": "message_start", "message": ["id": "m1", "role": "assistant", "model": "claude-opus-5-5"]]),
         stream(["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]]),
         stream(["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "part one"]]),
         mirror("m1", ["type": "text", "text": "part one"]),
         stream(["type": "content_block_stop", "index": 0]),
         stream(["type": "message_delta", "delta": ["stop_reason": "max_tokens"]]),
         stream(["type": "message_stop"])]
        + recovery
        + [(try? json(["type": "system", "subtype": "status", "status": "requesting", "session_id": sessionID,
                       "uuid": UUID().uuidString])) ?? Data(),
           stream(["type": "message_start", "message": ["id": "m2", "role": "assistant", "model": "claude-opus-5-5"]]),
           stream(["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]]),
           stream(["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": " part two"]]),
           mirror("m2", ["type": "text", "text": " part two"]),
           stream(["type": "content_block_stop", "index": 0]),
           stream(["type": "message_delta", "delta": ["stop_reason": "end_turn"]]),
           stream(["type": "message_stop"]),
           result(" part two")]
    }

    private func syntheticUser() throws -> Data { try user(["isSynthetic": true]) }
    private func user(_ flags: [String: Any], content: Any = "SYNTHETIC_SECRET recovery prompt") throws -> Data {
        var frame: [String: Any] = ["type": "user", "message": ["role": "user", "content": content],
            "parent_tool_use_id": NSNull(), "session_id": sessionID, "uuid": UUID().uuidString,
            "timestamp": "2026-11-15T13:03:29.524Z"]
        frame.merge(flags) { $1 }
        return try json(frame)
    }
    private func thinkingTokens(estimated: Int, delta: Int) throws -> Data {
        try json(["type": "system", "subtype": "thinking_tokens", "estimated_tokens": estimated,
                  "estimated_tokens_delta": delta, "user_message_uuid": UUID().uuidString,
                  "uuid": UUID().uuidString, "session_id": sessionID])
    }
    private func mirror(_ id: String, _ block: [String: Any]) -> Data {
        (try? json(["type": "assistant", "session_id": sessionID, "parent_tool_use_id": NSNull(), "uuid": UUID().uuidString,
                    "message": ["id": id, "role": "assistant", "model": "claude-opus-5-5", "content": [block]]])) ?? Data()
    }
    private func result(_ text: String, extra: [String: Any] = [:]) -> Data {
        var frame: [String: Any] = ["type": "result", "session_id": sessionID, "subtype": "success", "is_error": false,
                                    "result": text, "uuid": UUID().uuidString]
        frame.merge(extra) { $1 }
        return (try? json(frame)) ?? Data()
    }
    private func stream(_ event: [String: Any]) -> Data {
        (try? json(["type": "stream_event", "event": event, "session_id": sessionID,
                    "uuid": UUID().uuidString, "parent_tool_use_id": NSNull()])) ?? Data()
    }
    private func ack(version: String, pendingElicitations: [Any]) throws -> Data {
        var response: [String: Any] = ["subtype": "success", "request_id": requestID,
            "response": ["commands": [], "models": [["value": "opus"]], "claude_code_version": version],
            "pending_permission_requests": [Any](), "pending_user_dialog_requests": [Any]()]
        if version == "2.1.318" { response["pending_elicitation_requests"] = pendingElicitations }
        return try json(["type": "control_response", "response": response])
    }
    private func systemInit(_ version: String) throws -> Data {
        try json(["type": "system", "subtype": "init", "cwd": "/private/tmp/neutral", "session_id": sessionID,
            "tools": [], "mcp_servers": [], "model": "claude-opus-5-5", "permissionMode": "dontAsk",
            "slash_commands": [], "apiKeySource": "none", "output_style": "default", "agents": [], "skills": [],
            "plugins": [], "uuid": UUID().uuidString, "claude_code_version": version])
    }
    private func json(_ value: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) }

    /// Writes the pre-input frames, reads Fusion's one input frame, then writes the
    /// post-input frames. ECHO lines become top-level user frames built from the exact
    /// text Fusion sent (or a changed copy), as Claude Code's replay emitter does.
    private static let peer = #"""
import json, os, sys, uuid
root, session = sys.argv[1:3]
def lines(name):
    with open(os.path.join(root, name)) as f:
        return f.read().splitlines()
sys.stdin.readline()
for line in lines('pre.jsonl'): print(line, flush=True)
sent = json.loads(sys.stdin.readline())['message']['content']
def echo(content, extra={}):
    frame = {'type': 'user', 'message': {'role': 'user', 'content': content}, 'session_id': session,
             'parent_tool_use_id': None, 'uuid': str(uuid.uuid4()).upper(),
             'timestamp': '2026-11-15T13:03:29.524Z', 'isReplay': True}
    frame.update(extra)
    return json.dumps(frame)
for line in lines('post.jsonl'):
    if line == 'ECHO': line = echo(sent)
    elif line == 'ECHO-MISMATCH': line = echo(sent + ' ')
    elif line == 'ECHO-ATTACHMENT': line = echo(sent, {'file_attachments': [{'file_uuid': 'x'}]})
    print(line, flush=True)
sys.exit(0)
"""#
}
