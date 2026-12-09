import Foundation
import XCTest
@testable import FusionMac

final class NativeClaudeModelTests: XCTestCase {
    func testReportedResolvedModelsGiveVersionedDisplayNames() throws {
        let models = try NativeClaudeModel.parse([
            ["value": "default", "displayName": "Default (Opus)", "resolvedModel": "claude-opus-5-5"],
            ["value": "opus", "displayName": "Opus", "resolvedModel": "claude-opus-5-5"],
            ["value": "sonnet", "displayName": "Sonnet", "resolvedModel": "claude-sonnet-5-5"],
            ["value": "haiku", "displayName": "Haiku", "resolvedModel": "claude-haiku-5-5"],
            ["value": "claude-opus-4-7", "displayName": "Opus", "resolvedModel": "claude-opus-4-7"],
            ["value": "claude-opus-5-5", "displayName": "Opus 5.5"]
        ])
        XCTAssertEqual(models.map(\.displayName), ["Default (Opus 5.5)", "Opus 5.5",
                                                    "Sonnet 5.5", "Haiku 5.5", "Opus 4.7", "Opus 5.5"])
        XCTAssertTrue(models.allSatisfy(\.isSupported))
    }

    func testEffortMetadataDistinguishesUnknownFalseEmptyAndReportedSubsets() throws {
        let metadata: [[String: Any]] = [[:], ["supportsEffort": true],
            ["supportedEffortLevels": ["low"]], ["supportsEffort": false],
            ["supportsEffort": false, "supportedEffortLevels": []],
            ["supportsEffort": true, "supportedEffortLevels": []],
            ["supportsEffort": true, "supportedEffortLevels": ["low", "xhigh"]]]
        let models = try metadata.map { fields in
            try XCTUnwrap(NativeClaudeModel.parse([fields.merging(["value": "default"]) { _, new in new }]).first)
        }
        for model in models.prefix(3) { XCTAssertNil(model.reasoningEfforts) }
        for model in models[3...5] { XCTAssertEqual(model.reasoningEfforts, []) }
        let reported = models[6]
        XCTAssertEqual(reported.reasoningEfforts?.map(\.effort), ["low", "xhigh"])
        XCTAssertTrue(reported.supports(reasoningEffort: "xhigh"))
        XCTAssertFalse(reported.supports(reasoningEffort: "high"))
        XCTAssertFalse(reported.supports(reasoningEffort: "XHIGH"))
        for model in models {
            XCTAssertNil(model.defaultReasoningEffort)
            XCTAssertNoThrow(try model.validate(reasoningEffort: nil))
        }
    }

    func testMalformedOrContradictoryEffortMetadataIsRefused() {
        let fields: [[String: Any]] = [
            ["supportsEffort": 1], ["supportsEffort": "true"], ["supportsEffort": NSNull()],
            ["resolvedModel": NSNull()], ["resolvedModel": 1], ["resolvedModel": ""],
            ["resolvedModel": "claude-opus-5-5\n"], ["resolvedModel": String(repeating: "x", count: 129)],
            ["supportedEffortLevels": NSNull()], ["supportedEffortLevels": "low"],
            ["supportedEffortLevels": [true]], ["supportedEffortLevels": ["low", "low"]],
            ["supportedEffortLevels": ["LOW"]], ["supportedEffortLevels": ["future"]],
            ["supportedEffortLevels": ["high\n"]], ["supportedEffortLevels": ["--effort"]],
            ["supportedEffortLevels": Array(repeating: "low", count: 6)],
            ["supportsEffort": false, "supportedEffortLevels": ["low"]]
        ]
        for value in fields {
            XCTAssertThrowsError(try NativeClaudeModel.parse([value.merging(["value": "default"]) { _, new in new }]))
        }
    }

    func testEffortArgumentsAreExactAndLeaveNoToolRestrictionsIntact() throws {
        let settings = URL(fileURLWithPath: "/private/tmp/fixture-settings.json")
        let baseline = try NativeClaudeAccountClient.textArguments(settings: settings, model: "default")
        XCTAssertFalse(baseline.contains("--effort"))
        for effort in ["low", "medium", "high", "xhigh", "max"] {
            let arguments = try NativeClaudeAccountClient.textArguments(settings: settings, model: "default", reasoningEffort: effort)
            XCTAssertEqual(arguments, baseline + ["--effort", effort])
        }
        for invalid in ["", "High", "future", "high\n", "--permission-mode"] {
            XCTAssertThrowsError(try NativeClaudeAccountClient.textArguments(settings: settings, model: "default", reasoningEffort: invalid))
        }
        for (flag, value) in [("--tools", ""), ("--permission-mode", "dontAsk"),
                              ("--setting-sources", ""), ("--mcp-config", #"{"mcpServers":{}}"#)] {
            XCTAssertEqual(baseline[try XCTUnwrap(baseline.firstIndex(of: flag)) + 1], value)
        }
        XCTAssertTrue(baseline.contains("--no-session-persistence"))
        XCTAssertTrue(baseline.contains("--strict-mcp-config"))
    }

    func testUnknownCLILevelIsRejectedAtClaudeRequestBoundary() throws {
        let request = try NativeRuntimeGenerateRequest(prompt: "fixture",
            provider: .init(kind: .claude, providerId: "claude", modelId: "default", baseUrl: ""),
            subscriptionConnectionID: UUID().uuidString, reasoningEffort: "future")
        XCTAssertThrowsError(try NativeClaudeTextProtocol.validate(request)) {
            XCTAssertEqual($0 as? NativeRuntimeError, .unsafeCapabilities)
        }
    }

    func testFreshTextInitializeRequiresSelectedRowsExactEffortBeforeAdmission() throws {
        for fields: [String: Any] in [[:], ["supportsEffort": false],
            ["supportsEffort": true, "supportedEffortLevels": []],
            ["supportsEffort": true, "supportedEffortLevels": ["high"]]] {
            let id = UUID().uuidString
            var parser = NativeClaudeTextResponse(requestID: id, model: "sonnet", reasoningEffort: "xhigh")
            let rows = [fields.merging(["value": "sonnet"]) { _, new in new },
                        ["value": "default", "supportsEffort": true, "supportedEffortLevels": ["xhigh"]]]
            let frame = try NativeClaudeTextProtocol.frame(["type": "control_response", "response": [
                "request_id": id, "subtype": "success", "response": ["commands": [], "models": rows]]])
            XCTAssertThrowsError(try parser.consume(frame))
        }
    }

    func testReportedIDsRemainExactAndUnsupportedAliasesAreNotGuessed() throws {
        let models = try NativeClaudeModel.parse([
            ["value": "sonnet[1m]", "displayName": "Sonnet large"],
            ["value": "opus", "displayName": "Opus"],
            ["value": "opus[1m]", "displayName": "Opus large"],
            ["value": "claude-opus-4-7[1m]", "displayName": "Opus"],
            ["value": "future-alias", "displayName": "Future"]
        ])
        XCTAssertEqual(models.map(\.id), ["sonnet[1m]", "opus", "opus[1m]", "claude-opus-4-7[1m]", "future-alias"])
        XCTAssertEqual(models.map(\.isSupported), [true, true, true, true, false])
        for id in ["", "--model", "claude-", "claude-x\n", "claude-x[unknown]", "claude-../file", String(repeating: "a", count: 129)] {
            XCTAssertFalse(NativeClaudeModel.supports(id), id)
        }
        let malformed: [Any] = [
            [["value": "sonnet"], ["value": "sonnet"]],
            [["value": "haiku", "displayName": "hidden\u{202E}"]],
            [["value": "haiku", "displayName": 3]],
            [["value": " bad"]], Array(repeating: ["value": "default"], count: 101), "not a list"
        ]
        for raw in malformed { XCTAssertThrowsError(try NativeClaudeModel.parse(raw)) }
    }

    func testKnownFableRowsCannotAdmitARequestButLatestOrdinaryRowsRemainSelectable() throws {
        let rows: [[String: Any]] = [
            ["value": "fable", "resolvedModel": "claude-fable-5-1"],
            ["value": "claude-fable-5-1"],
            ["value": "claude-fable-5-1[1m]"],
            ["value": "default", "resolvedModel": "claude-fable-5-1", "supportsEffort": true,
             "supportedEffortLevels": ["high"]],
            ["value": "opus", "resolvedModel": "claude-opus-5-5", "supportsEffort": true,
             "supportedEffortLevels": ["high"]],
            ["value": "sonnet", "resolvedModel": "claude-sonnet-5-5"],
            ["value": "claude-opus-5-5"],
            ["value": "claude-sonnet-5-5"]
        ]
        let models = try NativeClaudeModel.parse(rows)
        XCTAssertEqual(models.map(\.isSupported), [false, false, false, false, true, true, true, true])
        XCTAssertEqual(models[4].resolvedModel, "claude-opus-5-5")
        XCTAssertEqual(models[4].reasoningEfforts?.map(\.effort), ["high"])
        for model in ["fable", "fable[1m]", "claude-fable-5-1", "claude-fable-5-1[1m]"] {
            XCTAssertFalse(NativeClaudeModel.supports(model))
            let request = try NativeRuntimeGenerateRequest(prompt: "fixture",
                provider: .init(kind: .claude, providerId: "claude", modelId: model, baseUrl: ""),
                subscriptionConnectionID: UUID().uuidString)
            XCTAssertThrowsError(try NativeClaudeTextProtocol.validate(request))
        }
        let id = UUID().uuidString
        let frame = try NativeClaudeTextProtocol.frame(["type": "control_response", "response": [
            "request_id": id, "subtype": "success", "response": ["commands": [], "models": rows]]])
        var blockedDefault = NativeClaudeTextResponse(requestID: id, model: "default", reasoningEffort: "high")
        XCTAssertThrowsError(try blockedDefault.consume(frame))
        var allowedOpus = NativeClaudeTextResponse(requestID: id, model: "opus", reasoningEffort: "high")
        guard case .initialized = try allowedOpus.consume(frame) else { return XCTFail("Expected Opus admission") }
        var allowedSonnet = NativeClaudeTextResponse(requestID: id, model: "sonnet")
        guard case .initialized = try allowedSonnet.consume(frame) else { return XCTFail("Expected Sonnet admission") }
    }

    func testFreshInitializeMustListExactDynamicSelectionBeforeInput() throws {
        let id = UUID().uuidString, model = "claude-opus-4-7[1m]"
        let request = try NativeRuntimeGenerateRequest(requestID: id, prompt: "fixture",
            provider: .init(kind: .claude, providerId: "claude", modelId: model, baseUrl: ""), timeout: .seconds(2), subscriptionConnectionID: UUID().uuidString)
        XCTAssertNoThrow(try NativeClaudeTextProtocol.validate(request))
        var parser = NativeClaudeTextResponse(requestID: id, model: model)
        let good = try NativeClaudeTextProtocol.frame(["type": "control_response", "response": [
            "request_id": id, "subtype": "success", "response": ["commands": [], "models": [["value": model]]]]])
        guard case .initialized = try parser.consume(good) else { return XCTFail("Expected exact model admission") }
        var missing = NativeClaudeTextResponse(requestID: id, model: model)
        let other = try NativeClaudeTextProtocol.frame(["type": "control_response", "response": [
            "request_id": id, "subtype": "success", "response": ["commands": [], "models": [["value": "default"]]]]])
        XCTAssertThrowsError(try missing.consume(other))
    }

    func testDiscoveryWritesOnlyInitializeAndJoinsProcessBeforeReturning() async throws {
        let process = ModelProcess()
        let (client, root) = try account(process)
        defer { try? FileManager.default.removeItem(at: root) }
        let models = try await client.models()
        XCTAssertEqual(models.map(\.id), ["claude-opus-4-7[1m]"])
        let snapshot = process.snapshot()
        XCTAssertEqual(snapshot.writes.count, 1)
        let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: snapshot.writes[0]) as? [String: Any])
        XCTAssertEqual(frame["type"] as? String, "control_request")
        XCTAssertEqual((frame["request"] as? [String: Any])?["subtype"] as? String, "initialize")
        XCTAssertEqual(snapshot.drains, 1)
        XCTAssertEqual(snapshot.closes, 1)
        let lease = await client.launch.lease
        XCTAssertTrue(lease.isHeld)
        let state = await client.disconnectState()
        XCTAssertEqual(state, .settled)
    }

    func testWrongInitializeIdentityDrainsWithoutPublishingModels() async throws {
        let process = ModelProcess(wrongIdentity: true)
        let (client, root) = try account(process)
        defer { try? FileManager.default.removeItem(at: root) }
        do { _ = try await client.models(); XCTFail("Foreign initialize accepted") }
        catch { XCTAssertEqual(error as? NativeClaudeAccountError, .malformedFrame) }
        XCTAssertEqual(process.snapshot().writes.count, 1)
        XCTAssertEqual(process.snapshot().drains, 1)
        _ = await client.disconnectState()
    }

    func testPinned318DiscoveryAcceptsOmittedElicitationFieldAndStillRefusesPendingInteractions() async throws {
        for pendingElicitations in [false, true] {
            let process = ModelProcess(output: { id in
                let bytes = try self.discoveryResponse(id, version: "2.1.318", candidateShape: true)
                var frame = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                var response = try XCTUnwrap(frame["response"] as? [String: Any])
                if pendingElicitations { response["pending_elicitation_requests"] = [["request_id": "fixture"]] }
                frame["response"] = response
                return [try NativeClaudeTextProtocol.frame(frame)]
            })
            let (client, root) = try account(process, profile: .current("2.1.318"))
            defer { try? FileManager.default.removeItem(at: root) }
            do {
                let models = try await client.models()
                XCTAssertFalse(pendingElicitations)
                XCTAssertEqual(models.map(\.id), ["claude-opus-4-7[1m]"])
            } catch {
                XCTAssertTrue(pendingElicitations, "The real 2.1.318 discovery response omits the elicitation field")
                XCTAssertEqual(error as? NativeClaudeAccountError, .malformedFrame)
            }
            XCTAssertEqual(process.snapshot().writes.count, 1)
            XCTAssertEqual(process.snapshot().drains, 1)
            let cleanup = await client.disconnectState()
            XCTAssertEqual(cleanup, .settled)
        }
    }

    func testQualifiedUIInvalidationPrefaceAcceptsCoalescedAndFragmentedInitialize() async throws {
        for fragmented in [false, true] {
            let process = ModelProcess(output: { id in
                let preface = try self.discoveryPreface(), response = try self.discoveryResponse(id)
                if !fragmented { return [preface + response] }
                return [Data(preface.prefix(11)), Data(preface.dropFirst(11)) + Data(response.prefix(19)),
                        Data(response.dropFirst(19))]
            })
            let (client, root) = try account(process)
            defer { try? FileManager.default.removeItem(at: root) }
            let models = try await client.models()
            XCTAssertEqual(models.map(\.id), ["claude-opus-4-7[1m]"])
            XCTAssertEqual(process.snapshot().writes.count, 1)
            XCTAssertEqual(process.snapshot().drains, 1)
            XCTAssertEqual(process.snapshot().closes, 1)
            let stopped = await client.disconnectState()
            XCTAssertEqual(stopped, .settled)
        }
    }

    func testDiscoveryRejectsMalformedRepeatedAndTrailingFramesBeforePublishing() async throws {
        let cases: [(String, (String) throws -> [Data])] = [
            ("wrong event", { id in [try self.discoveryPreface(event: "ui.other") + self.discoveryResponse(id)] }),
            ("missing UUID", { id in [try self.discoveryPreface(uuid: nil) + self.discoveryResponse(id)] }),
            ("extra field", { id in [try self.discoveryPreface(extra: true) + self.discoveryResponse(id)] }),
            ("duplicate preface", { id in [try self.discoveryPreface() + self.discoveryPreface() + self.discoveryResponse(id)] }),
            ("unknown frame", { id in [try NativeClaudeTextProtocol.frame(["type": "system", "subtype": "unknown"]) + self.discoveryResponse(id)] }),
            ("foreign response", { _ in [try self.discoveryPreface() + self.discoveryResponse("foreign")] }),
            ("commands", { id in [try self.discoveryPreface() + self.discoveryResponse(id, commands: ["unexpected"])] }),
            ("trailing frame", { id in [try self.discoveryPreface() + self.discoveryResponse(id) + self.discoveryPreface()] })
        ]
        for (name, output) in cases {
            let process = ModelProcess(output: output)
            let (client, root) = try account(process)
            defer { try? FileManager.default.removeItem(at: root) }
            do { _ = try await client.models(); XCTFail("Accepted \(name)") }
            catch { XCTAssertEqual(error as? NativeClaudeAccountError, .malformedFrame, name) }
            XCTAssertEqual(process.snapshot().drains, 1, name)
            XCTAssertEqual(process.snapshot().closes, 1, name)
            let stopped = await client.disconnectState()
            XCTAssertEqual(stopped, .settled, name)
        }
    }

    func testDiscoveryOutputLimitCoversBothFramesAndCancellationJoinsAfterPreface() async throws {
        let oversized = ModelProcess(output: { id in
            var preface = try self.discoveryPreface(), response = try self.discoveryResponse(id)
            preface.insert(contentsOf: Data(repeating: 32, count: 140_000), at: preface.count - 1)
            response.insert(contentsOf: Data(repeating: 32, count: 140_000), at: response.count - 1)
            return [preface, response]
        })
        let (limited, limitedRoot) = try account(oversized)
        defer { try? FileManager.default.removeItem(at: limitedRoot) }
        do { _ = try await limited.models(); XCTFail("Accepted cumulative output above 256 KiB") }
        catch { XCTAssertEqual(error as? NativeClaudeAccountError, .outputLimit) }
        XCTAssertEqual(oversized.snapshot().deliveredChunks, 2)
        XCTAssertEqual(oversized.snapshot().drains, 1)
        let limitedStop = await limited.disconnectState()
        XCTAssertEqual(limitedStop, .settled)

        let incomplete = ModelProcess(output: { _ in [try self.discoveryPreface()] })
        let (cancelled, cancelledRoot) = try account(incomplete)
        defer { try? FileManager.default.removeItem(at: cancelledRoot) }
        let task = Task { try await cancelled.models() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while incomplete.snapshot().deliveredChunks == 0 {
            guard ContinuousClock.now < deadline else { task.cancel(); XCTFail("Preface was not read"); return }
            try await Task.sleep(for: .milliseconds(1))
        }
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled discovery published models") }
        catch { }
        XCTAssertEqual(incomplete.snapshot().drains, 1)
        XCTAssertEqual(incomplete.snapshot().closes, 1)
        let cancelledStop = await cancelled.disconnectState()
        XCTAssertEqual(cancelledStop, .settled)
    }

    func testUnsettledDiscoveryDoesNotPublishOrReleaseItsOperation() async throws {
        let process = ModelProcess(cleanup: .pending)
        let (client, root) = try account(process)
        defer { try? FileManager.default.removeItem(at: root) }
        do { _ = try await client.models(); XCTFail("Unsettled discovery accepted") }
        catch { XCTAssertEqual(error as? NativeClaudeAccountError, .cleanupIncomplete) }
        do { _ = try await client.models(); XCTFail("Unsettled operation was replaced") }
        catch { XCTAssertEqual(error as? NativeClaudeAccountError, .busy) }
        XCTAssertEqual(process.snapshot().closes, 0)
        process.setCleanup(.settled)
        let state = await client.disconnectState()
        XCTAssertEqual(state, .settled)
    }

    func testDiscoveryVersionConfirmsLaunchProfileWithoutSelectingIt() async throws {
        for profile in NativeClaudeProtocolProfile.allCases {
            for version: String? in [nil, "2.1.133", "2.1.301", "2.1.302"] {
                let process = ModelProcess(output: { id in
                    let response = try self.discoveryResponse(id, version: version, candidateShape: profile == .candidate2_1_301)
                    return [try self.discoveryPreface() + response]
                })
                let (client, root) = try account(process, profile: profile)
                defer { try? FileManager.default.removeItem(at: root) }
                let expected = version == profile.rawValue || (version == nil && profile == .pinned2_1_133)
                do {
                    let models = try await client.models()
                    XCTAssertTrue(expected)
                    XCTAssertEqual(models.map(\.id), ["claude-opus-4-7[1m]"])
                } catch {
                    XCTAssertFalse(expected)
                    XCTAssertEqual(error as? NativeClaudeAccountError, .malformedFrame)
                }
                XCTAssertEqual(process.snapshot().writes.count, 1)
                XCTAssertEqual(process.snapshot().drains, 1)
                let cleanup = await client.disconnectState()
                XCTAssertEqual(cleanup, .settled)
            }
        }
    }

    func testCandidateDiscoveryRefusesKnownPendingInteractionsAndIgnoresAdditiveMetadata() async throws {
        var variants: [(key: String, value: Any?, canListModels: Bool)] = [
            ("pending_other_requests", ["future_kind"], true)
        ]
        for key in ["pending_permission_requests", "pending_user_dialog_requests", "pending_elicitation_requests"] {
            variants.append((key, nil, true))
            let values: [Any] = [NSNull(), false, "", [String: Any](), [NSNull()], [["request_id": "pending"]]]
            for value in values {
                variants.append((key, value, false))
            }
        }
        for (key, value, canListModels) in variants {
            let process = ModelProcess(output: { id in
                let bytes = try self.discoveryResponse(id, version: "2.1.301")
                var frame = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                var response = try XCTUnwrap(frame["response"] as? [String: Any])
                response[key] = value
                frame["response"] = response
                return [try self.discoveryPreface() + NativeClaudeTextProtocol.frame(frame)]
            })
            let (client, root) = try account(process, profile: .candidate2_1_301)
            defer { try? FileManager.default.removeItem(at: root) }
            if canListModels {
                let models = try await client.models()
                XCTAssertEqual(models.map(\.id), ["claude-opus-4-7[1m]"])
            } else {
                do { _ = try await client.models(); XCTFail("Known pending interaction accepted") }
                catch { XCTAssertEqual(error as? NativeClaudeAccountError, .malformedFrame) }
            }
            XCTAssertEqual(process.snapshot().writes.count, 1)
            XCTAssertEqual(process.snapshot().drains, 1)
            let cleanup = await client.disconnectState()
            XCTAssertEqual(cleanup, .settled)
        }
    }

    private func account(_ process: ModelProcess, profile: NativeClaudeProtocolProfile = .pinned2_1_133) throws -> (NativeClaudeAccountClient, URL) {
        let root = URL(fileURLWithPath: "/private/tmp/FusionModelFixture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let launch = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: root)
        let boundLaunch = NativeClaudeAccountLaunch(directory: launch.directory, environment: launch.environment,
            prefixArguments: launch.prefixArguments, lease: launch.lease, protocolProfile: profile)
        return (NativeClaudeAccountClient(launch: boundLaunch, accountProcessFactory: { _, _ in process }), root)
    }

    private func discoveryPreface(event: String = "ui.render", uuid: String? = UUID().uuidString,
                                  extra: Bool = false) throws -> Data {
        var frame: [String: Any] = ["type": "system", "subtype": "ui_invalidate", "event": event,
                                    "session_id": UUID().uuidString]
        if let uuid { frame["uuid"] = uuid }
        if extra { frame["unexpected"] = true }
        return try NativeClaudeTextProtocol.frame(frame)
    }
    private func discoveryResponse(_ id: String, commands: [String] = [], version: String? = nil,
                                   candidateShape: Bool? = nil) throws -> Data {
        var payload: [String: Any] = ["commands": commands,
            "models": [["value": "claude-opus-4-7[1m]", "displayName": "Opus"]]]
        payload["claude_code_version"] = version
        var response: [String: Any] = ["request_id": id, "subtype": "success", "response": payload]
        if candidateShape ?? (version == "2.1.301") {
            response["pending_permission_requests"] = [Any]()
            response["pending_user_dialog_requests"] = [Any]()
        }
        return try NativeClaudeTextProtocol.frame(["type": "control_response", "response": response])
    }
}

private final class ModelProcess: NativeClaudeAccountProcessOwning, @unchecked Sendable {
    private let lock = NSLock()
    private let wrongIdentity: Bool
    private let output: ((String) throws -> [Data])?
    private var cleanup: NativeRuntimeCleanupState
    private var stopping = false
    private var pending: [Data] = []
    private var deliveredChunks = 0
    private var writes: [Data] = []
    private var drains = 0
    private var closes = 0
    init(wrongIdentity: Bool = false, cleanup: NativeRuntimeCleanupState = .settled,
         output: ((String) throws -> [Data])? = nil) {
        self.wrongIdentity = wrongIdentity; self.cleanup = cleanup; self.output = output
    }
    var isStopping: Bool { lock.withLock { stopping } }
    var exitCode: Int32? { lock.withLock { stopping ? 0 : nil } }
    var physicalCleanupState: NativeRuntimeCleanupState { lock.withLock { stopping ? cleanup : .pending } }
    func write(_ bytes: Data) throws {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let id = try XCTUnwrap(object["request_id"] as? String)
        let response = try NativeClaudeTextProtocol.frame(["type": "control_response", "response": [
            "request_id": wrongIdentity ? "foreign" : id, "subtype": "success", "response": [
                "commands": [], "models": [["value": "claude-opus-4-7[1m]", "displayName": "Opus"]]]]])
        let chunks = try output?(id) ?? [response]
        lock.withLock { writes.append(bytes); pending = chunks }
    }
    func readAvailable() -> Data? { lock.withLock {
        guard !pending.isEmpty else { return nil }
        deliveredChunks += 1
        return pending.removeFirst()
    } }
    func closeInput() {}
    func stop() { lock.withLock { stopping = true } }
    func drainState() async -> NativeRuntimeCleanupState { lock.withLock { drains += 1; return cleanup } }
    func closeOwnedIOAfterJoin() -> NativeRuntimeCleanupState { lock.withLock { closes += 1; return cleanup } }
    func setCleanup(_ state: NativeRuntimeCleanupState) { lock.withLock { cleanup = state } }
    func snapshot() -> (writes: [Data], drains: Int, closes: Int, deliveredChunks: Int) {
        lock.withLock { (writes, drains, closes, deliveredChunks) }
    }
}
