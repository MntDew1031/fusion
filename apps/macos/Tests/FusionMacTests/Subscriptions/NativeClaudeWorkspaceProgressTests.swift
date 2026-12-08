import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class NativeClaudeWorkspaceProgressTests: XCTestCase {
    func testActualCandidateCLIProgressTranscriptCompletesExactNativePublication() async throws {
        try await replayNativePublication(frames(), expected: "Synthetic delayed tool finished.")
    }

    func testPinned318SyntheticHaikuTranscriptCompletesExactNativePublication() async throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/claude_2_1_318_synthetic_haiku_workspace.ndjson")
        let frames = try Data(contentsOf: url).split(separator: 10).map(Data.init)
        XCTAssertEqual(frames.count, 24)
        try await replayNativePublication(frames, expected: "Synthetic delayed tool finished.",
            selectedModel: "haiku", protocolProfile: .current("2.1.318"), expectedProgressCount: 0)
    }

    func testPreToolVisibleTextSurvivesSuccessfulNativePublication() async throws {
        let all = try frames()
        let echoIndex = try XCTUnwrap(all.firstIndex { (try? object($0)["type"] as? String) == "user" })
        let textFrames = try all[(echoIndex + 1)...].filter { frame in
            let value = try object(frame)
            if let message = value["message"] as? [String: Any], value["type"] as? String == "assistant" {
                return message["id"] as? String == "msg_fixture_2"
            }
            guard let event = value["event"] as? [String: Any] else { return false }
            return ["content_block_start", "content_block_delta", "content_block_stop"].contains(event["type"] as? String ?? "")
        }.map { frame -> Data in
            var value = try object(Data(String(decoding: frame, as: UTF8.self)
                .replacingOccurrences(of: "msg_fixture_2", with: "msg_fixture_1")
                .replacingOccurrences(of: "Synthetic delayed tool finished.", with: "Before native read. ").utf8))
            value["uuid"] = UUID().uuidString
            return try json(value)
        }
        var augmented: [Data] = []
        var beforeToolStop = true
        for frame in all {
            var value = try object(frame)
            if var event = value["event"] as? [String: Any], beforeToolStop {
                if event["type"] as? String == "content_block_start" { augmented += textFrames }
                if event["index"] != nil { event["index"] = 1; value["event"] = event }
                if event["type"] as? String == "message_stop" { beforeToolStop = false }
            }
            augmented.append(try json(value))
        }
        try await replayNativePublication(augmented, expected: "Before native read. Synthetic delayed tool finished.")
    }

    private func replayNativePublication(_ frames: [Data], expected: String,
        selectedModel: String = "sonnet", protocolProfile: NativeClaudeProtocolProfile = .candidate2_1_301,
        expectedProgressCount: Int = 1) async throws {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-claude-progress-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data("Synthetic file content.".utf8).write(to: root.appendingPathComponent("synthetic.txt"))
        let host = try NativeAgentWorkspaceHost(rootURL: root)
        addTeardownBlock { await host.revoke(); try FileManager.default.removeItem(at: root) }
        let configuration = try NativeWorkspaceConfiguration(grantID: host.grantID,
            tools: NativeSubscriptionToolCatalog.readNames)
        let binding = try NativeWorkspaceRunBinding(configuration: configuration) { call, _ in await host.execute(call) }
        var replay = try Replay(configuration: configuration, selectedModel: selectedModel,
            protocolProfile: protocolProfile)
        var reply: NativeSubscriptionPreparedReply?
        var reservation: NativeClaudeWorkspaceCallLedger.Reservation?
        var progressCount = 0
        for (index, frame) in frames.enumerated() {
            let type = try object(frame)["type"] as? String
            if type == "user" {
                let reservation = try XCTUnwrap(reservation), reply = try XCTUnwrap(reply)
                let echo = try object(frame)
                let blocks = try XCTUnwrap(echo["tool_use_result"] as? [[String: String]])
                XCTAssertEqual(blocks.compactMap { $0["text"] }, reply.projection.textBlocks)
                let admission = NativeSubscriptionPublicationAdmission(cancellation: .init(
                    fence: binding.publicationFence, deadline: .now.advanced(by: .seconds(20))))
                let write = try replay.session.publicationBegan(reservation, admission: admission)
                try admission.perform {}
                XCTAssertTrue(try replay.session.publicationSucceeded(write).isEmpty)
                XCTAssertFalse(replay.session.readyToCloseInput)
            }
            let before = replay.calls.count
            do { try replay.receive(frame) }
            catch { return XCTFail("Exact synthetic progress frame \(index + 1) rejected: \(error)") }
            if type == "tool_progress" {
                progressCount += 1
                XCTAssertEqual(replay.calls.count, before)
                XCTAssertNil(replay.session.terminalCandidate)
            }
            if replay.calls.count > before {
                XCTAssertNil(reservation)
                let callReservation = try XCTUnwrap(replay.calls.last)
                reservation = callReservation
                try replay.session.nativeStarted(callReservation)
                let vendor = callReservation.call
                let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(),
                    grantID: configuration.grantId, toolName: vendor.nativeToolName,
                    arguments: try JSONDecoder().decode(NativeWorkspaceToolArguments.self, from: vendor.argumentsJSON))
                let result = await binding.handler(call, .unmanaged)
                XCTAssertTrue(result.success)
                let projection = try NativeSubscriptionToolProjection.make(call: call, result: result,
                    configuration: configuration, expectedPublicationFence: binding.publicationFence,
                    strategy: .claudeWholeFileBlocks)
                let prepared = try NativeSubscriptionPreparedReply.encode(identity: vendor.identity, projection: projection)
                reply = prepared
                try replay.session.prepared(prepared, for: callReservation)
            }
        }
        XCTAssertEqual(progressCount, expectedProgressCount)
        XCTAssertEqual(replay.calls.count, 1)
        XCTAssertEqual(replay.visible, expected)
        XCTAssertEqual(replay.session.terminalCandidate?.text, replay.visible)
        XCTAssertTrue(replay.session.readyToCloseInput)
    }

    func testHeartbeatRejectsForeignIdentityMalformedShapeAndReplay() throws {
        let all = try frames()
        let index = try XCTUnwrap(all.firstIndex { (try? object($0)["type"] as? String) == "tool_progress" })
        let original = try object(all[index])
        for variant in ["session", "parent", "name", "heartbeat-false", "heartbeat-number", "missing", "uuid-replay", "heartbeat-replay"] {
            var replay = try Replay()
            for frame in all[..<index] { try replay.receive(frame) }
            var changed = original
            switch variant {
            case "session": changed["session_id"] = UUID().uuidString
            case "parent": changed["parent_tool_use_id"] = "foreign-call"
            case "name": changed["tool_name"] = "mcp__fusion__listDirectory"
            case "heartbeat-false": changed["heartbeat"] = false
            case "heartbeat-number": changed["heartbeat"] = 1
            case "extra": changed["result"] = "cannot complete native work"
            case "missing": changed.removeValue(forKey: "tool_use_id")
            default:
                try replay.receive(all[index])
                if variant == "heartbeat-replay" { changed["uuid"] = UUID().uuidString }
            }
            XCTAssertThrowsError(try replay.receive(json(changed)), variant)
            XCTAssertTrue(replay.session.failed, variant)
            XCTAssertNil(replay.session.terminalCandidate, variant)
            XCTAssertEqual(replay.calls.count, 1, variant)
        }
    }

    func testHeartbeatDisplayTimingCanChangeWithoutCompletingNativeWork() throws {
        let all = try frames()
        let index = try XCTUnwrap(all.firstIndex { (try? object($0)["type"] as? String) == "tool_progress" })
        for value: Any? in [nil, -1, true, 30.5] {
            var replay = try Replay()
            for frame in all[..<index] { try replay.receive(frame) }
            var progress = try object(all[index])
            progress["elapsed_time_seconds"] = value
            progress["future_display"] = "quiet"
            XCTAssertNoThrow(try replay.receive(json(progress)))
            XCTAssertEqual(replay.calls.count, 1)
            XCTAssertNil(replay.session.terminalCandidate)
        }
    }

    func testHeartbeatRequiresCompleteAssociationAndStoppedMessage() throws {
        let all = try frames()
        let progress = try XCTUnwrap(all.first { (try? object($0)["type"] as? String) == "tool_progress" })
        for missing in ["mirror", "callback", "message-stop"] {
            var replay = try Replay()
            for frame in all {
                let value = try object(frame), type = value["type"] as? String
                if type == "tool_progress" { break }
                if missing == "mirror" && type == "assistant" { continue }
                if missing == "callback" &&
                   ((value["request"] as? [String: Any])?["message"] as? [String: Any])?["method"] as? String == "tools/call" { continue }
                if missing == "message-stop" && (value["event"] as? [String: Any])?["type"] as? String == "message_stop" { continue }
                try replay.receive(frame)
            }
            XCTAssertThrowsError(try replay.receive(progress), missing)
            XCTAssertTrue(replay.calls.isEmpty)
            XCTAssertNil(replay.session.terminalCandidate)
        }
    }

    func testFullyAssociatedQueuedCallHeartbeatCannotDispatchOrOvertakeActiveCall() throws {
        let all = try frames()
        var replay = try Replay()
        var duplicateBlocks: [Data] = []
        for frame in all {
            let value = try object(frame), type = value["type"] as? String
            if type == "tool_progress" { break }
            let kind = (value["event"] as? [String: Any])?["type"] as? String
            if kind == "message_delta" {
                for duplicate in duplicateBlocks { try replay.receive(duplicate) }
            }
            try replay.receive(frame)
            if ["content_block_start", "content_block_delta", "content_block_stop"].contains(kind ?? "") || type == "assistant" ||
                ((value["request"] as? [String: Any])?["message"] as? [String: Any])?["method"] as? String == "tools/call" {
                var copied = try object(Data(String(decoding: frame, as: UTF8.self)
                    .replacingOccurrences(of: "toolu_fixture_progress", with: "toolu_fixture_queued").utf8))
                if copied["uuid"] != nil { copied["uuid"] = UUID().uuidString }
                if var event = copied["event"] as? [String: Any] { event["index"] = 1; copied["event"] = event }
                if var request = copied["request"] as? [String: Any], var message = request["message"] as? [String: Any],
                   var params = message["params"] as? [String: Any], var meta = params["_meta"] as? [String: Any] {
                    message["id"] = 3; meta["progressToken"] = 3; params["_meta"] = meta
                    message["params"] = params; request["message"] = message; copied["request"] = request
                    copied["request_id"] = UUID().uuidString
                }
                duplicateBlocks.append(try json(copied))
            }
        }
        XCTAssertEqual(replay.calls.count, 1)
        XCTAssertEqual(replay.calls.first?.call.identity.call.string, "toolu_fixture_progress")
        let progress = try XCTUnwrap(all.first { (try? object($0)["type"] as? String) == "tool_progress" })
        var queued = try object(Data(String(decoding: progress, as: UTF8.self)
            .replacingOccurrences(of: "toolu_fixture_progress", with: "toolu_fixture_queued").utf8))
        queued["uuid"] = UUID().uuidString
        try replay.receive(json(queued))
        XCTAssertEqual(replay.calls.count, 1)
        XCTAssertNil(replay.session.terminalCandidate)
    }

    private func frames() throws -> [Data] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("script/fixtures/claude_workspace_progress_2_1_301.jsonl")
        return try Data(contentsOf: url).split(separator: 10).map { Data($0) }
    }
    private func object(_ frame: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: frame) as? [String: Any])
    }
    private func json(_ value: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: value) }

    private struct Replay {
        var session: NativeClaudeWorkspaceSession
        var calls: [NativeClaudeWorkspaceCallLedger.Reservation] = []
        var visible = ""
        init(configuration: NativeWorkspaceConfiguration? = nil, selectedModel: String = "sonnet",
             protocolProfile: NativeClaudeProtocolProfile = .candidate2_1_301) throws {
            let configuration = try configuration ?? NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(),
                tools: NativeSubscriptionToolCatalog.readNames)
            session = try NativeClaudeWorkspaceSession(runID: UUID(), initializeID: .init("fixture-init"), selectedModel: selectedModel,
                catalog: NativeSubscriptionToolCatalog(configuration: configuration, capability: .reads), protocolProfile: protocolProfile)
        }
        mutating func receive(_ frame: Data) throws {
            var actions = try session.receive(frame)
            while !actions.isEmpty {
                let action = actions.removeFirst()
                switch action {
                case .sendControl(let token, _), .sendUserInput(let token):
                    try session.setupWriteBegan(token)
                    actions += try session.setupWriteSucceeded(token)
                case .nativeCall(let call): calls.append(call)
                case .textDelta(let text): visible += text
                default: break
                }
            }
        }
    }
}
