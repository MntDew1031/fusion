import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexTextRuntimeTests: XCTestCase {
    func testModerationMetadataIsDiscardedOnlyInsideTheOwnedActiveTurn() throws {
        let frame = try JSONSerialization.data(withJSONObject: ["method": "turn/moderationMetadata", "params": ["threadId": "t", "turnId": "u", "metadata": ["approval": "not authority"]]])
        var s = try session()
        XCTAssertThrowsError(try s.receive(method: "turn/moderationMetadata", frame: frame))
        _ = try receive(&s, "turn/started", ["turn": ["id": "u", "status": "inProgress"]])
        for _ in 0..<2 { XCTAssertNil(try s.receive(method: "turn/moderationMetadata", frame: frame)) }
        XCTAssertEqual(s.text, ""); XCTAssertFalse(s.completed)
        _ = try receive(&s, "item/started", ["item": ["type": "agentMessage", "id": "m", "text": ""]])
        XCTAssertEqual(try receive(&s, "item/agentMessage/delta", ["itemId": "m", "delta": "323"]), .delta("323"))
        _ = try receive(&s, "item/completed", ["item": ["type": "agentMessage", "id": "m", "text": "323"]])
        XCTAssertNil(try s.receive(method: "turn/moderationMetadata", frame: frame))
        XCTAssertEqual(try receive(&s, "turn/completed", ["turn": ["id": "u", "status": "completed", "items": [["type": "agentMessage", "id": "m", "text": "323"]]]]), .completed("323"))
        XCTAssertThrowsError(try s.receive(method: "turn/moderationMetadata", frame: frame))
    }

    func testModerationMetadataStillConsumesTextNotificationBudget() throws {
        var s = try session()
        _ = try receive(&s, "turn/started", ["turn": ["id": "u", "status": "inProgress"]])
        let frame = try JSONSerialization.data(withJSONObject: ["method": "turn/moderationMetadata", "params": ["threadId": "t", "turnId": "u", "metadata": NSNull()]])
        for _ in 0..<4095 { XCTAssertNil(try s.receive(method: "turn/moderationMetadata", frame: frame)) }
        XCTAssertThrowsError(try s.receive(method: "turn/moderationMetadata", frame: frame))
        XCTAssertFalse(s.completed); XCTAssertEqual(s.text, "")
    }

    func testCatalogPreservesVendorIdentityAndRejectsDuplicateOrInvalidLabels() throws {
        let data = Data(#"{"data":[{"id":"choice-a","model":"model-a","displayName":"Friendly name"}]}"#.utf8)
        XCTAssertEqual(try NativeCodexModel.parse(data), [.init(id: "choice-a", displayName: "Friendly name", model: "model-a")])
        for body in [#"{"data":[{"displayName":"no id"}]}"#,
                     #"{"data":[{"id":"a","model":"a","displayName":"A"},{"id":"a","model":"b","displayName":"B"}]}"#,
                     #"{"data":[{"id":"a","model":"a","displayName":"A","inputModalities":1}]}"#,
                     #"{"data":[{"id":"a","model":"a","displayName":"bad\u202e"}]}"#] {
            XCTAssertThrowsError(try NativeCodexModel.parse(Data(body.utf8)))
        }
    }
    func testCatalogRequestsBoundedPageAndRefusesIncompleteResponse() throws {
        let data = try NativeCodexProtocol.Request.models().envelope(id: 1)
        let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual((frame["params"] as? [String: Any])?["limit"] as? Int, 100)
        XCTAssertEqual(try NativeCodexModel.parse(Data(#"{"data":[],"nextCursor":null}"#.utf8)), [])
        for cursor in ["next-page"] {
            let response = try JSONSerialization.data(withJSONObject: ["data": [], "nextCursor": cursor] as [String: Any])
            XCTAssertThrowsError(try NativeCodexModel.parse(response)) { error in
                XCTAssertTrue(error is NativeCodexModelCatalogError)
            }
        }
        XCTAssertThrowsError(try NativeCodexModel.parse(Data(#"{"data":[],"nextCursor":""}"#.utf8)))
        XCTAssertThrowsError(try NativeCodexModel.parse(Data(#"{"data":[],"nextCursor":123}"#.utf8)))
    }
    func testTextRequestsHaveNoEnvironmentToolsOrFallbackAndTranscriptPreservesRoles() throws {
        let frame = try NativeCodexProtocol.Request.textThread(model: "model-a").envelope(id: 1)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: frame) as? [String: Any])
        let p = try XCTUnwrap(object["params"] as? [String: Any])
        for key in ["dynamicTools", "environments", "runtimeWorkspaceRoots"] { XCTAssertEqual((p[key] as? [String])?.count, 0) }
        XCTAssertEqual(p["allowProviderModelFallback"] as? Bool, false)
        XCTAssertEqual(p["ephemeral"] as? Bool, true)
        XCTAssertEqual(p["approvalPolicy"] as? String, "never")
        let request = try request(history: [.init(role: .user, content: "Earlier question"), .init(role: .assistant, content: "Earlier answer")])
        let transcript = try NativeCodexChatRuntime.transcript(request)
        let messages = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(transcript.utf8)) as? [[String: String]])
        XCTAssertEqual(messages.map { $0["role"]! }, ["user", "assistant", "user"])
        XCTAssertEqual(messages.last?["content"], "Hello")
        XCTAssertThrowsError(try NativeCodexChatRuntime.transcript(self.request(provider: .claude)))
    }
    func testSummaryTranscriptPreservesEscapedHistoryAndFinalPromptBytes() throws {
        let history = [NativeChatHistoryMessage(role: .assistant, content: "Quoted \\\"note\\\" and e\u{301}")]
        let prompt = "Summarize \\\"this\\\" 😀"
        let request = try NativeRuntimeGenerateRequest(prompt: prompt, history: history,
            provider: .init(kind: .codex, providerId: "codex", modelId: "choice-a", baseUrl: ""),
            maximumOutputTokens: 1_024, subscriptionConnectionID: UUID().uuidString,
            subscriptionPurpose: .summary)
        let transcript = try NativeCodexChatRuntime.transcript(request)
        let decoded = try JSONDecoder().decode([NativeChatHistoryMessage].self, from: Data(transcript.utf8))
        XCTAssertEqual(decoded.map(\.role), [.assistant, .user])
        for (actual, expected) in zip(decoded, history + [.init(role: .user, content: prompt)]) {
            XCTAssertEqual(Data(actual.content.utf8), Data(expected.content.utf8))
        }
    }
    func testExactTextIdentityCompletionAndUnicodeByteBound() throws {
        var s = try session()
        XCTAssertEqual(try receive(&s, "turn/started", ["turn": ["id": "u", "status": "inProgress"]]), .accepted)
        _ = try receive(&s, "item/started", ["item": ["type": "agentMessage", "id": "m", "text": ""]])
        let text = String(repeating: "😀", count: 4096)
        XCTAssertEqual(try receive(&s, "item/agentMessage/delta", ["itemId": "m", "delta": text]), .delta(text))
        var overflowing = s
        XCTAssertThrowsError(try receive(&overflowing, "item/agentMessage/delta", ["itemId": "m", "delta": "x"]))
        _ = try receive(&s, "item/completed", ["item": ["type": "agentMessage", "id": "m", "text": text]])
        let terminal: [String: Any] = ["turn": ["id": "u", "status": "completed", "items": [["type": "agentMessage", "id": "m", "text": text]]]]
        XCTAssertEqual(try receive(&s, "turn/completed", terminal), .completed(text))
        XCTAssertThrowsError(try receive(&s, "turn/completed", terminal))
    }
    func testForeignIDsToolItemsAndMismatchedTerminalFailClosed() throws {
        for kind in ["commandExecution", "fileChange", "mcpToolCall", "dynamicToolCall", "webSearch"] {
            var s = try session(); _ = try receive(&s, "turn/started", ["turn": ["id": "u", "status": "inProgress"]])
            XCTAssertThrowsError(try receive(&s, "item/started", ["item": ["type": kind, "id": "m"]]))
        }
        var s = try session(); _ = try receive(&s, "turn/started", ["turn": ["id": "u", "status": "inProgress"]])
        _ = try receive(&s, "item/started", ["item": ["type": "agentMessage", "id": "m", "text": ""]])
        XCTAssertThrowsError(try receive(&s, "item/agentMessage/delta", ["threadId": "foreign", "itemId": "m", "delta": "x"]))
        XCTAssertThrowsError(try receive(&s, "item/agentMessage/delta", ["turnId": "foreign", "itemId": "m", "delta": "x"]))
        _ = try receive(&s, "item/agentMessage/delta", ["itemId": "m", "delta": "x"])
        XCTAssertNil(try receive(&s, "item/completed", ["item": ["type": "agentMessage", "id": "m", "text": "invented"]]))
    }
    func testEarlyTurnStartedRequiresMatchingCorrelatedTurnResponse() async throws {
        for mode in ["early-turn-start", "foreign-early-turn-start"] {
            let fixture = try TextChild(mode: mode)
            let client = NativeCodexAppServerClient(allowTextOperations: true)
            try await fixture.start(client)
            _ = try await client.request(.initialize)
            var events: [NativeCodexTextEvent] = []
            do {
                for try await event in try await client.textEvents(model: "model-a", transcript: "[]", timeout: .seconds(2)) {
                    events.append(event)
                }
                XCTAssertEqual(mode, "early-turn-start")
                XCTAssertEqual(events, [.accepted, .delta("Hello 😀"), .completed("Hello 😀")])
            } catch {
                XCTAssertEqual(mode, "foreign-early-turn-start")
                XCTAssertTrue(events.isEmpty, "A notification cannot accept a turn before its matching RPC reply")
            }
            await client.cancel()
            if await client.isStopped { fixture.remove() }
            else { XCTFail("The fixture's exact child and pipes must settle") }
        }
    }

    func testFakeChildCompletesAndUnloadsFreshThreadsOnSameAccountTransport() async throws {
        let f = try TextChild(mode: "success"); defer { f.remove() }
        let c = NativeCodexAppServerClient(allowTextOperations: true)
        try await f.start(c); _ = try await c.request(.initialize)
        for _ in 0..<2 {
            var result: [NativeCodexTextEvent] = []
            for try await event in try await c.textEvents(model: "model-a", transcript: "[]", timeout: .seconds(2)) { result.append(event) }
            XCTAssertEqual(result, [.accepted, .delta("Hello 😀"), .completed("Hello 😀")])
        }
        await c.cancel()
        let log = try String(contentsOf: f.directory.appendingPathComponent("methods"), encoding: .utf8)
        XCTAssertEqual(log.components(separatedBy: "thread/start").count - 1, 2)
        XCTAssertEqual(log.components(separatedBy: "thread/unsubscribe").count - 1, 2)
        XCTAssertFalse(log.contains("account/login"))
    }
    func testTextTransportCapturesExplicitEffortAndOmitsProviderDefault() async throws {
        let fixture = try TextChild(mode: "success"); defer { fixture.remove() }
        let client = NativeCodexAppServerClient(allowTextOperations: true)
        try await fixture.start(client); _ = try await client.request(.initialize)
        for effort in ["vendor-custom", nil] as [String?] {
            for try await _ in try await client.textEvents(model: "model-a", reasoningEffort: effort, transcript: "[]", timeout: .seconds(2)) {}
        }
        await client.cancel()
        let data = try Data(contentsOf: fixture.directory.appendingPathComponent("turns"))
        let requests = try data.split(separator: 10).map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]) }
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.first?["effort"] as? String, "vendor-custom")
        XCTAssertNil(requests.last?["effort"])
    }
    func testTextTimeoutAndUnexpectedToolRequestStopChild() async throws {
        for mode in ["hang", "tool", "foreign"] {
            let f = try TextChild(mode: mode); defer { f.remove() }
            let c = NativeCodexAppServerClient(allowTextOperations: true)
            try await f.start(c); _ = try await c.request(.initialize)
            do {
                for try await _ in try await c.textEvents(model: "model-a", transcript: "[]", timeout: .seconds(1)) {}
                XCTFail(mode)
            } catch { XCTAssertTrue(error is NativeCodexTransportError, mode) }
            await c.cancel(); let stopped = await c.isStopped; XCTAssertTrue(stopped)
        }
    }
    func testModerationMetadataDoesNotCompleteOrExtendATextDeadline() async throws {
        let f = try TextChild(mode: "metadata-hang"); defer { f.remove() }
        let c = NativeCodexAppServerClient(allowTextOperations: true)
        try await f.start(c); _ = try await c.request(.initialize)
        var events: [NativeCodexTextEvent] = []
        do {
            for try await event in try await c.textEvents(model: "model-a", transcript: "[]", timeout: .seconds(1)) { events.append(event) }
            XCTFail("Metadata alone cannot complete a turn")
        } catch { XCTAssertEqual(error as? NativeCodexTransportError, .timedOut) }
        XCTAssertEqual(events, [.accepted])
        await c.cancel(); let stopped = await c.isStopped; XCTAssertTrue(stopped)
    }
    func testSessionBudgetIsReservedBeforeStartingAnyTextThread() async throws {
        let f = try TextChild(mode: "success"); defer { f.remove() }
        let c = NativeCodexAppServerClient(allowTextOperations: true)
        try await f.start(c); _ = try await c.request(.initialize)
        for _ in 0..<(NativeCodexProtocol.maximumRequests - 3) { _ = try await c.request(.models()) }
        do { _ = try await c.textEvents(model: "model-a", transcript: "[]", timeout: .seconds(1)); XCTFail() }
        catch { XCTAssertEqual(error as? NativeCodexTransportError, .sessionExhausted) }
        await c.cancel()
        let log = try String(contentsOf: f.directory.appendingPathComponent("methods"), encoding: .utf8)
        XCTAssertFalse(log.contains("thread/start"))
    }
    func testNumericEphemeralDoesNotConfirmPrivateThread() {
        var s = NativeCodexTextSession(id: UUID(), model: "model-a")
        XCTAssertThrowsError(try s.startedThread(Data(#"{"thread":{"id":"t","ephemeral":1},"model":"model-a","approvalPolicy":"never","runtimeWorkspaceRoots":[],"sandbox":{"type":"readOnly","networkAccess":false}}"#.utf8)))
    }
    func testGeneralClientCannotInvokeScopedText() async {
        do { _ = try await NativeCodexAppServerClient().textEvents(model: "x", transcript: "[]", timeout: .seconds(1)); XCTFail() }
        catch { XCTAssertEqual(error as? NativeCodexTransportError, .capabilityNotAdmitted) }
    }
    func testThreadRejectionNamesExactGuardWithoutRetainingVendorValues() throws {
        let baseline: [String: Any] = ["thread": ["id": "t", "ephemeral": true], "model": "model-a",
            "approvalPolicy": "never", "runtimeWorkspaceRoots": [], "sandbox": ["type": "readOnly", "networkAccess": false]]
        let cases: [(String, Any, NativeCodexTextDiagnostic)] = [
            ("thread", 1, .threadShape),
            ("thread", ["id": "t", "ephemeral": 1], .threadEphemeral),
            ("model", "PRIVATE_VENDOR_VALUE", .threadModel),
            ("approvalPolicy", "untrusted", .threadApproval),
            ("runtimeWorkspaceRoots", ["/PRIVATE_ROOT"], .threadRoots),
            ("sandbox", ["type": "readOnly", "networkAccess": true], .threadSandbox),
            ("thread", ["id": "", "ephemeral": true], .threadIdentity)
        ]
        for (field, value, diagnostic) in cases {
            var object = baseline; object[field] = value
            var session = NativeCodexTextSession(id: UUID(), model: "model-a")
            XCTAssertThrowsError(try session.startedThread(JSONSerialization.data(withJSONObject: object))) {
                XCTAssertEqual($0 as? NativeCodexTransportError, .textProtocolRejected(diagnostic))
            }
            XCTAssertNil(session.threadID)
            guard case NativeRuntimeError.runtimeFailure(let code, let message, _) = NativeCodexChatRuntime.failure(NativeCodexTransportError.textProtocolRejected(diagnostic)) else {
                return XCTFail("Expected fixed user-visible diagnostic")
            }
            XCTAssertEqual(code, "codex-text-" + diagnostic.rawValue)
            XCTAssertTrue(message.isEmpty)
            XCTAssertFalse(message.contains("PRIVATE"))
        }
    }

    func testUnknownAndPostTerminalNotificationsPreserveAnswerAndDrainChild() async throws {
        for mode in ["unknown-notification", "post-terminal-metadata"] {
            let fixture = try TextChild(mode: mode); defer { fixture.remove() }
            let client = NativeCodexAppServerClient(allowTextOperations: true)
            try await fixture.start(client); _ = try await client.request(.initialize)
            var events: [NativeCodexTextEvent] = []
            for try await event in try await client.textEvents(model: "model-a", transcript: "[]", timeout: .seconds(2)) { events.append(event) }
            XCTAssertEqual(events, [.accepted, .delta("Hello 😀"), .completed("Hello 😀")])
            await client.cancel()
            let stopped = await client.isStopped; XCTAssertTrue(stopped)
            XCTAssertFalse(NativeCLIDisplayDiagnostics.shared.records.last?.summary.contains("PRIVATE") ?? false)
        }
    }

    func testFailedTurnKeepsPartialAndDoesNotExposeVendorFailureOrRetry() async throws {
        let fixture = try TextChild(mode: "failed-after-delta"); defer { fixture.remove() }
        let client = NativeCodexAppServerClient(allowTextOperations: true)
        try await fixture.start(client); _ = try await client.request(.initialize)
        var events: [NativeCodexTextEvent] = []
        do {
            for try await event in try await client.textEvents(model: "model-a", transcript: "[]", timeout: .seconds(2)) { events.append(event) }
            XCTFail("Failed turn must not complete")
        } catch {
            XCTAssertEqual(error as? NativeCodexTransportError, .remoteFailure)
            let failure = NativeCodexChatRuntime.failure(error) as? NativeRuntimeError
            XCTAssertEqual(failure, .runtimeFailure(code: "codex-text-reply-failed", message: ""))
            XCTAssertEqual(failure?.localizedDescription, "Codex could not complete this reply. Any answer received so far is kept. Check the selected model and subscription usage in Models settings, then retry.")
            assertNoSyntheticSecrets(error)
            assertNoSyntheticSecrets(failure)
        }
        XCTAssertEqual(events, [.accepted, .delta("Hello 😀")])
        await client.cancel()
        let methods = try String(contentsOf: fixture.directory.appendingPathComponent("methods"), encoding: .utf8)
        XCTAssertEqual(methods.components(separatedBy: "turn/start").count - 1, 1)
    }

    func testChildExitAndMalformedEventAfterDeltaDoNotCompleteOrExposePayload() async throws {
        for mode in ["exit-after-delta", "malformed-after-delta"] {
            let fixture = try TextChild(mode: mode); defer { fixture.remove() }
            let client = NativeCodexAppServerClient(allowTextOperations: true)
            try await fixture.start(client); _ = try await client.request(.initialize)
            var events: [NativeCodexTextEvent] = []
            do {
                for try await event in try await client.textEvents(model: "model-a", transcript: "[]", timeout: .seconds(2)) { events.append(event) }
                XCTFail(mode)
            } catch {
                let mapped = NativeCodexChatRuntime.failure(error)
                assertNoSyntheticSecrets(error)
                assertNoSyntheticSecrets(mapped)
                if mode == "exit-after-delta" {
                    XCTAssertEqual(error as? NativeCodexTransportError, .childExited)
                    XCTAssertEqual(mapped as? NativeRuntimeError,
                                   .runtimeFailure(code: "codex-text-process-exit", message: ""))
                    XCTAssertTrue(mapped.localizedDescription.contains("Models settings"))
                } else {
                    XCTAssertTrue(error is NativeCodexTransportError)
                    XCTAssertNotNil(mapped as? NativeRuntimeError)
                }
            }
            XCTAssertEqual(events, [.accepted, .delta("Hello 😀")], mode)
            await client.cancel()
        }
    }

    func testPreflightNotificationIsDiagnosedBeforeTextSessionButAccountOnlyStaysUnchanged() async throws {
        for textEnabled in [true, false] {
            let fixture = try TextChild(mode: "preflight-notification"); defer { fixture.remove() }
            let client = NativeCodexAppServerClient(allowTextOperations: textEnabled)
            try await fixture.start(client); _ = try await client.request(.initialize)
            do { _ = try await client.request(.models()); XCTFail("Unadmitted notification must reject preflight") }
            catch {
                XCTAssertEqual(error as? NativeCodexTransportError,
                               textEnabled ? .textProtocolRejected(.rateLimits) : .unexpectedResponse)
            }
            await client.cancel()
            let stopped = await client.isStopped; XCTAssertTrue(stopped)
        }
    }

    func testPinnedNotificationDiagnosticsAreExactAndPayloadFree() {
        let cases: [(String, NativeCodexTextDiagnostic, String)] = [
            ("thread/settings/updated", .threadSettings, "codex-text-thread-settings"),
            ("model/verification", .modelVerification, "codex-text-model-verification"),
            ("turn/moderationMetadata", .turnModerationMetadata, "codex-text-turn-moderation-metadata"),
            ("model/safetyBuffering/updated", .modelSafetyBuffering, "codex-text-model-safety-buffering")
        ]
        for (method, expected, expectedCode) in cases {
            let diagnostic = NativeCodexTextDiagnostic.notification(method)
            XCTAssertEqual(diagnostic, expected)
            let rejected = NativeCodexTextDiagnostic.decorate(.unexpectedResponse, at: diagnostic)
            XCTAssertEqual(rejected, .textProtocolRejected(expected))
            guard case NativeRuntimeError.runtimeFailure(let code, let message, _) = NativeCodexChatRuntime.failure(rejected) else {
                return XCTFail("Expected fixed notification diagnostic")
            }
            XCTAssertEqual(code, expectedCode)
            XCTAssertTrue(message.isEmpty)
            let unknown = NativeCodexTextDiagnostic.notification(method + "?secret=PRIVATE")
            XCTAssertEqual(unknown, .unknownNotification)
            XCTAssertFalse(unknown.message.contains("PRIVATE"))
        }
        let arbitrary = NativeCodexTextDiagnostic.notification("https://PRIVATE.invalid/?secret=PRIVATE")
        XCTAssertEqual(arbitrary, .unknownNotification)
        XCTAssertFalse(arbitrary.message.contains("PRIVATE"))
    }

    func testDiagnosticDecorationPreservesSafetyAndCancellationErrors() {
        let errors: [NativeCodexTransportError] = [.cancelled, .timedOut, .outputLimit, .capabilityNotAdmitted, .remoteFailure, .textProtocolRejected(.threadModel)]
        for error in errors {
            XCTAssertEqual(NativeCodexTextDiagnostic.decorate(error, at: .unknownNotification), error)
        }
        XCTAssertEqual(NativeCodexTextDiagnostic.notification("https://PRIVATE.invalid/?secret=PRIVATE"), .unknownNotification)
        XCTAssertEqual(NativeCodexTextDiagnostic.decorate(.unexpectedResponse, at: .turnStarted), .textProtocolRejected(.turnStarted))
    }
    func testWarningsBeforeAndAfterThreadResponseCannotEstablishAuthority() throws {
        let response = Data(#"{"thread":{"id":"t","ephemeral":true},"model":"model-a","approvalPolicy":"never","runtimeWorkspaceRoots":[],"sandbox":{"type":"readOnly","networkAccess":false}}"#.utf8)
        let targets: [Any] = [NSNull(), "t"]
        for target in targets {
            var s = NativeCodexTextSession(id: UUID(), model: "model-a")
            let frame = try JSONSerialization.data(withJSONObject: ["params": ["message": "Untrusted warning", "threadId": target]])
            XCTAssertNil(try s.receive(method: "warning", frame: frame))
            XCTAssertNil(s.threadID); XCTAssertFalse(s.started); XCTAssertFalse(s.completed)
            try s.startedThread(response)
            XCTAssertNil(try s.receive(method: "warning", frame: frame))
            XCTAssertEqual(s.threadID, "t"); XCTAssertFalse(s.started); XCTAssertTrue(s.text.isEmpty)
        }
        var foreign = NativeCodexTextSession(id: UUID(), model: "model-a")
        _ = try foreign.receive(method: "warning", frame: JSONSerialization.data(withJSONObject: ["params": ["message": "x", "threadId": "foreign"]]))
        XCTAssertThrowsError(try foreign.startedThread(response))
        XCTAssertNil(foreign.threadID)
    }

    func testAdditiveWarningFieldsAreDiscardedAndCounted() throws {
        var s = try session()
        let frame = try JSONSerialization.data(withJSONObject: ["params": ["message": "x", "PRIVATE_KEY": true]])
        XCTAssertNil(try s.receive(method: "warning", frame: frame))
        XCTAssertEqual(s.displayCounts.ignoredFields, 1)
        XCTAssertEqual(s.text, ""); XCTAssertFalse(s.completed)
    }

    func testMalformedForeignAndFloodWarningsFailClosedWithoutChangingText() throws {
        let malformed: [[String: Any]] = [["message": "x", "threadId": 1], ["message": "x", "threadId": "foreign"]]
        for params in malformed {
            var s = try session()
            XCTAssertThrowsError(try s.receive(method: "warning", frame: JSONSerialization.data(withJSONObject: ["params": params])))
            XCTAssertFalse(s.started); XCTAssertTrue(s.text.isEmpty)
        }
        var flood = try session()
        let frame = try JSONSerialization.data(withJSONObject: ["params": ["message": "x"]])
        for _ in 0..<16 { XCTAssertNil(try flood.receive(method: "warning", frame: frame)) }
        XCTAssertThrowsError(try flood.receive(method: "warning", frame: frame))
        XCTAssertFalse(flood.completed)
    }

    func testFakeChildWarningResponseBatchStillRequiresExactTextAndNoTools() async throws {
        let fixture = try TextChild(mode: "warnings"); defer { fixture.remove() }
        let client = NativeCodexAppServerClient(allowTextOperations: true)
        try await fixture.start(client); _ = try await client.request(.initialize)
        var events: [NativeCodexTextEvent] = []
        for try await event in try await client.textEvents(model: "model-a", transcript: "[]", timeout: .seconds(2)) { events.append(event) }
        XCTAssertEqual(events, [.accepted, .delta("Hello 😀"), .completed("Hello 😀")])
        let count = await client.discardedTextWarningCount; XCTAssertEqual(count, 2)
        await client.cancel()
        let stopped = await client.isStopped; XCTAssertTrue(stopped)
    }
    // MARK: 57B2 failure classification and the Codex half of the 2 x 7 secret table

    private static let generalFailure = NativeRuntimeError.runtimeFailure(code: "codex-text-reply-failed", message: "")
    private static let secretMarkers = ["SYNTHETIC_SECRET", "fake-token", "fake-cookie", "Bearer fake", "Authorization", "account@example.invalid"]
    private static let secretText = "SYNTHETIC_SECRET token=fake-token Cookie: fake-cookie Authorization: Bearer fake account@example.invalid"

    func testErrorNotificationUsesOnlyTheClosedCodexErrorInfoLabel() throws {
        let cases: [(Any, NativeRuntimeError)] = [
            ("unauthorized", .runtimeFailure(code: "codex-text-signed-out", message: "")),
            ("modelNotFound", .runtimeFailure(code: "codex-text-model-unavailable", message: "")),
            ("usageLimitExceeded", .runtimeFailure(code: "codex-text-usage-limit", message: "")),
            (["responseStreamDisconnected": ["httpStatusCode": NSNull()]], .runtimeFailure(code: "codex-text-connection-dropped", message: "")),
            (["responseStreamConnectionFailed": ["httpStatusCode": 502]], .runtimeFailure(code: "codex-text-connection-dropped", message: "")),
            (["httpConnectionFailed": ["httpStatusCode": 401]], .runtimeFailure(code: "codex-text-connection-dropped", message: "")),
            // No trusted signal: these stay the general failure. Free text is never matched.
            ("contextWindowExceeded", Self.generalFailure), ("badRequest", Self.generalFailure),
            ("other", Self.generalFailure), ("a-future-label", Self.generalFailure), (NSNull(), Self.generalFailure),
        ]
        for (info, expected) in cases {
            var s = try session()
            _ = try receive(&s, "turn/started", ["turn": ["id": "u", "status": "inProgress"]])
            let failure: [String: Any] = ["message": "unauthorized usage limit signed out " + Self.secretText,
                                          "codexErrorInfo": info, "additionalDetails": Self.secretText]
            XCTAssertThrowsError(try receive(&s, "error", ["error": failure, "willRetry": false]), "\(info)") { error in
                XCTAssertEqual(NativeCodexChatRuntime.failure(error) as? NativeRuntimeError, expected, "\(info)")
                assertNoSyntheticSecrets(error); assertNoSyntheticSecrets(NativeCodexChatRuntime.failure(error))
            }
        }
        // A retrying notice is not terminal, and a failed turn carries the same closed label.
        var s = try session()
        _ = try receive(&s, "turn/started", ["turn": ["id": "u", "status": "inProgress"]])
        XCTAssertNil(try receive(&s, "error", ["error": ["message": Self.secretText, "codexErrorInfo": "unauthorized"], "willRetry": true]))
        XCTAssertThrowsError(try receive(&s, "turn/completed", ["turn": ["id": "u", "status": "failed", "items": [],
            "error": ["message": Self.secretText, "codexErrorInfo": "unauthorized"]]])) { error in
            XCTAssertEqual(NativeCodexChatRuntime.failure(error) as? NativeRuntimeError,
                           .runtimeFailure(code: "codex-text-signed-out", message: ""))
        }
        // Malformed or foreign notices fail closed and are never classified.
        for extra: [String: Any] in [["error": "unauthorized", "willRetry": false], ["error": ["codexErrorInfo": "unauthorized"], "willRetry": false],
                                     ["error": ["message": "m", "codexErrorInfo": "unauthorized"]],
                                     ["error": ["message": "m", "codexErrorInfo": "unauthorized"], "willRetry": false, "turnId": "foreign"]] {
            var s = try session()
            _ = try receive(&s, "turn/started", ["turn": ["id": "u", "status": "inProgress"]])
            XCTAssertThrowsError(try receive(&s, "error", extra)) { error in
                XCTAssertNotEqual(NativeCodexChatRuntime.failure(error) as? NativeRuntimeError,
                                  .runtimeFailure(code: "codex-text-signed-out", message: ""))
            }
        }
    }

    func testSignedOutAndUsageLimitGuidanceIsFixedAndPointsToModelsSettings() {
        let signedOut = NativeRuntimeError.runtimeFailure(code: "codex-text-signed-out", message: Self.secretText)
        let usage = NativeRuntimeError.runtimeFailure(code: "codex-text-usage-limit", message: Self.secretText)
        let dropped = NativeRuntimeError.runtimeFailure(code: "codex-text-connection-dropped", message: Self.secretText)
        XCTAssertTrue(signedOut.localizedDescription.contains("Sign in again in Models settings"), signedOut.localizedDescription)
        XCTAssertTrue(signedOut.localizedDescription.contains("[codex-text-signed-out]"))
        XCTAssertTrue(usage.localizedDescription.contains("usage limit"), usage.localizedDescription)
        XCTAssertTrue(usage.localizedDescription.contains("Models settings"))
        XCTAssertTrue(dropped.localizedDescription.contains("Any answer received so far is kept"), dropped.localizedDescription)
        XCTAssertNotEqual(dropped.localizedDescription, NativeRuntimeFailurePresentation.message(code: "codex-text-process-exit"))
        for error in [signedOut, usage, dropped] {
            // The message field above is this test's own input. Only the fixed text is ever shown.
            XCTAssertFalse(Self.secretMarkers.contains(where: error.localizedDescription.contains))
        }
    }

    /// Positive control for the stderr column: a child that inherits this process's
    /// stderr is captured, so a clean capture above means nothing was relayed.
    func testStandardErrorCaptureSeesAnInheritingChild() async throws {
        let captured = try await SubscriptionSecretCapture.standardError {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/bin/sh")
            child.arguments = ["-c", "echo SYNTHETIC_CAPTURE_CONTROL >&2"]
            try child.run(); child.waitUntilExit()
        }
        XCTAssertTrue(captured.contains("SYNTHETIC_CAPTURE_CONTROL"))
    }

    /// Seven failure cases through the real app-server client and a fake child that
    /// prints synthetic secrets to stderr and inside every failure payload.
    func testSecretTableCodexRouteSevenCasesThroughTheFakeChild() async throws {
        let expected: [(mode: String, label: String, failure: NativeRuntimeError?)] = [
            ("signed-out", "signed out", .runtimeFailure(code: "codex-text-signed-out", message: "")),
            ("usage-limit", "usage limit", .runtimeFailure(code: "codex-text-usage-limit", message: "")),
            ("unknown-model", "unknown model", Self.generalFailure),
            ("unclassified", "unclassified failure", Self.generalFailure),
            ("exit-after-delta", "child exit", .runtimeFailure(code: "codex-text-process-exit", message: "")),
            ("dropped", "dropped connection", .runtimeFailure(code: "codex-text-connection-dropped", message: "")),
            ("malformed-after-delta", "malformed event", nil),
        ]
        for (mode, label, failure) in expected {
            let fixture = try TextChild(mode: mode); defer { fixture.remove() }
            let client = NativeCodexAppServerClient(allowTextOperations: true)
            var events: [NativeCodexTextEvent] = [], thrown: Error?
            let stderrText = try await SubscriptionSecretCapture.standardError {
                try await fixture.start(client); _ = try await client.request(.initialize)
                do {
                    for try await event in try await client.textEvents(model: "model-a", transcript: "[]", timeout: .seconds(2)) { events.append(event) }
                } catch { thrown = error }
                await client.cancel()
            }
            let error = try XCTUnwrap(thrown, mode)
            let mapped = NativeCodexChatRuntime.failure(error)
            if let failure { XCTAssertEqual(mapped as? NativeRuntimeError, failure, mode) }
            else { XCTAssertNotNil(mapped as? NativeRuntimeError, mode) }
            XCTAssertEqual(events, [.accepted, .delta("Hello 😀")], mode)
            let methods = try String(contentsOf: fixture.directory.appendingPathComponent("methods"), encoding: .utf8)
            XCTAssertEqual(methods.components(separatedBy: "turn/start").count - 1, 1, "No automatic resend: " + mode)
            XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("stderr-written").path),
                          "The fake child must actually have written its secret to stderr: " + mode)
            let decoded = String(describing: error) + String(reflecting: error) + error.localizedDescription
                + String(describing: mapped) + String(reflecting: mapped) + mapped.localizedDescription
            var diagnostics = ""
            if case .runtimeFailure(let code, _, _)? = mapped as? NativeRuntimeError {
                diagnostics = code + " " + NativeRuntimeFailurePresentation.message(code: code)
            }
            if case .textProtocolRejected(let point)? = error as? NativeCodexTransportError { diagnostics += " " + point.rawValue + " " + point.message }
            let clean = { (text: String) in !Self.secretMarkers.contains(where: text.contains) }
            XCTAssertTrue(clean(decoded), "decoded failure: " + mode)
            XCTAssertTrue(clean(diagnostics), "diagnostics: " + mode)
            XCTAssertTrue(clean(stderrText), "captured stderr: " + mode)
            print("SECRET-TABLE route=codex case=\"\(label)\" decoded=\(clean(decoded) ? "clean" : "LEAK") diagnostics=\(clean(diagnostics) ? "clean" : "LEAK") stderr=\(clean(stderrText) ? "clean" : "LEAK")")
        }
    }

    private func request(provider: NativeLocalProviderKind = .codex, history: [NativeChatHistoryMessage] = []) throws -> NativeRuntimeGenerateRequest {
        try .init(prompt: "Hello", history: history, provider: .init(kind: provider, providerId: provider.rawValue, modelId: "choice-a", baseUrl: ""), subscriptionConnectionID: UUID().uuidString)
    }
    private func assertNoSyntheticSecrets(_ error: Error?) {
        let decoded = String(describing: error) + " " + (error?.localizedDescription ?? "")
        for secret in ["SYNTHETIC_SECRET", "fake-token", "fake-cookie", "Bearer fake", "account@example.invalid"] {
            XCTAssertFalse(decoded.contains(secret), secret)
        }
    }
    private func session() throws -> NativeCodexTextSession {
        var s = NativeCodexTextSession(id: UUID(), model: "model-a")
        try s.startedThread(Data(#"{"thread":{"id":"t","ephemeral":true},"model":"model-a","approvalPolicy":"never","runtimeWorkspaceRoots":[],"sandbox":{"type":"readOnly","networkAccess":false}}"#.utf8))
        try s.startedTurn(Data(#"{"turn":{"id":"u","status":"inProgress"}}"#.utf8)); return s
    }
    private func receive(_ s: inout NativeCodexTextSession, _ method: String, _ extra: [String: Any]) throws -> NativeCodexTextEvent? {
        var p: [String: Any] = ["threadId": "t", "turnId": "u"]; p.merge(extra, uniquingKeysWith: { _, b in b })
        return try s.receive(method: method, frame: JSONSerialization.data(withJSONObject: ["params": p]))
    }
}

private struct TextChild {
    let directory: URL
    let mode: String
    init(mode: String) throws {
        self.mode = mode; directory = FileManager.default.temporaryDirectory.appendingPathComponent("fusion-text-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try Self.source.write(to: directory.appendingPathComponent("child.py"), atomically: true, encoding: .utf8)
    }
    func start(_ c: NativeCodexAppServerClient) async throws {
        try await c.start(executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: [directory.appendingPathComponent("child.py").path, mode], directory: directory, version: NativeCodexProtocol.supportedVersion)
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }
    static let source = #"""
import sys,json
mode=sys.argv[1]; count=0
def emit(x): print(json.dumps(x),flush=True)
def note(m,p): emit({'method':m,'params':p})
for line in sys.stdin:
 q=json.loads(line); m=q.get('method')
 with open('methods','a') as f:f.write(str(m)+'\n')
 if m=='initialized':continue
 i=q.get('id')
 if m=='initialize': emit({'id':i,'result':{'codexHome':'/fake','platformFamily':'unix','platformOs':'macos','userAgent':'fixture'}})
 elif m=='model/list':
  if mode=='preflight-notification':note('account/rateLimits/updated',{'private':'PRIVATE_PAYLOAD'});continue
  emit({'id':i,'result':{'data':[]}})
 elif m=='thread/start':
  count+=1;t='t'+str(count)
  result={'id':i,'result':{'thread':{'id':t,'ephemeral':True},'model':'model-a','approvalPolicy':'never','runtimeWorkspaceRoots':[],'sandbox':{'type':'readOnly','networkAccess':False}}}
  if mode=='warnings':
   warning={'method':'warning','params':{'message':'PRIVATE_DISCARDED_WARNING','threadId':t}}
   sys.stdout.write('\n'.join(json.dumps(x) for x in [warning,result,warning])+'\n');sys.stdout.flush()
  else:emit(result)
  note('thread/started',{'thread':{'id':t}})
 elif m=='turn/start':
  with open('turns','a') as f:f.write(json.dumps(q['params'])+'\n')
  p={'threadId':t,'turnId':'u'}
  early=mode in ('early-turn-start','foreign-early-turn-start')
  if early:
   early_id='foreign' if mode=='foreign-early-turn-start' else 'u'
   note('turn/started',dict(p,turnId=early_id,turn={'id':early_id,'status':'inProgress'}))
  emit({'id':i,'result':{'turn':{'id':'u','status':'inProgress'}}})
  if not early:note('turn/started',dict(p,turn={'id':'u','status':'inProgress'}))
  if mode=='metadata-hang':
   for _ in range(3):note('turn/moderationMetadata',dict(p,metadata={'opaque':'discarded'}))
   continue
  if mode=='unknown-notification':
   note('PRIVATE_UNRECOGNIZED_METHOD',dict(p,secret='PRIVATE_PAYLOAD'))
  if mode=='hang':continue
  if mode=='tool':emit({'id':'tool-1','method':'item/commandExecution/requestApproval','params':p});continue
  note('item/started',dict(p,item={'type':'agentMessage','id':'m','text':''}))
  note('item/agentMessage/delta',dict(p,itemId='m',delta='Hello 😀',threadId='foreign' if mode=='foreign' else t))
  if mode in ('exit-after-delta','malformed-after-delta','failed-after-delta','signed-out','usage-limit','unknown-model','unclassified','dropped'):
   print('SYNTHETIC_335_CODEX_STDERR SYNTHETIC_SECRET token=fake-token cookie=fake-cookie Authorization: Bearer fake account@example.invalid',file=sys.stderr,flush=True)
   open('stderr-written','w').close()
  if mode in ('signed-out','usage-limit','unknown-model','unclassified','dropped'):
   secret='SYNTHETIC_SECRET token=fake-token Cookie: fake-cookie Authorization: Bearer fake account@example.invalid'
   info={'signed-out':'unauthorized','usage-limit':'usageLimitExceeded','unknown-model':'badRequest','unclassified':'other','dropped':{'responseStreamDisconnected':{'httpStatusCode':None}}}[mode]
   failure={'message':secret,'codexErrorInfo':info,'additionalDetails':secret}
   note('error',dict(p,error=failure,willRetry=False))
   if mode!='dropped':note('turn/completed',dict(p,turn={'id':'u','status':'failed','items':[],'error':failure}))
   continue
  if mode=='exit-after-delta':sys.exit(7)
  if mode=='malformed-after-delta':emit({'method':42,'params':dict(p,secret='SYNTHETIC_SECRET',token='fake-token',cookie='fake-cookie',authorization='Bearer fake',email='account@example.invalid')});continue
  if mode=='failed-after-delta':
   note('turn/completed',dict(p,turn={'id':'u','status':'failed','error':{'code':'SYNTHETIC_SECRET','message':'SYNTHETIC_SECRET fake-token fake-cookie Bearer fake account@example.invalid'}}));continue
  item={'type':'agentMessage','id':'m','text':'wrong' if mode=='mismatch' else 'Hello 😀'}
  note('item/completed',dict(p,item=item))
  note('turn/completed',dict(p,turn={'id':'u','status':'completed','items':[item]}))
  if mode=='post-terminal-metadata':note('future/metadata',dict(p,private='PRIVATE_PAYLOAD'))
 elif m=='thread/unsubscribe': emit({'id':i,'result':{'status':'unsubscribed'}})
"""#
}
