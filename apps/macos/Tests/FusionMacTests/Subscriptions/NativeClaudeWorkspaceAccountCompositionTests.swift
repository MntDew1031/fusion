import Foundation
import XCTest
@testable import FusionMac

/// Actual account owner + process + duplex run + native read host. The Python
/// peer is synthetic; no vendor executable/account/network is involved.
@MainActor final class NativeClaudeWorkspaceAccountCompositionTests: XCTestCase {
    func testWorkspaceDispatchEvidenceMatchesActualChildArgumentsAndInputForLowHighAndDefault() async throws {
        for effort: String? in [nil, "low", "high"] {
            try await withHarness(reportEfforts: true) { harness in
                let request = try harness.nextRequest(reasoningEffort: effort)
                let binding = try harness.binding(request: request)
                let evidence = try XCTUnwrap(NativeSubscriptionDispatchRecord.capture(request))
                let account: any NativeClaudeAccountConnecting = harness.client
                let reservation = try await account.reserveWorkspace(request, binding: binding, dispatchEvidence: evidence)
                let events = WorkspaceAccountEventProbe()
                try await reservation.run { events.append($0) }
                let cleanup = await reservation.cleanup(.finish)
                XCTAssertEqual(cleanup, .settled)
                let acknowledged = await reservation.acknowledge()
                XCTAssertTrue(acknowledged)
                XCTAssertEqual(events.values.last, .completed(text: "Fresh native read completed.", finishReason: "stop", usage: nil))
                let args = try JSONDecoder().decode([String].self, from: Data(contentsOf: harness.root.appendingPathComponent("argv.json")))
                let model = args[try XCTUnwrap(args.firstIndex(of: "--model")) + 1]
                XCTAssertEqual(evidence.snapshot.serializedModel, .init(model))
                if let effort { XCTAssertEqual(args[try XCTUnwrap(args.firstIndex(of: "--effort")) + 1], effort) }
                else { XCTAssertFalse(args.contains("--effort")) }
                XCTAssertEqual(evidence.snapshot.serializedEffort, .init(effort))
                XCTAssertFalse(evidence.snapshot.metadataInconsistent)
                XCTAssertEqual(evidence.snapshot.inputWrite, .completedLocally)
                let frames = try String(contentsOf: harness.root.appendingPathComponent("stdin.jsonl"), encoding: .utf8)
                    .split(separator: "\n").map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
                XCTAssertEqual(frames.filter { $0?["type"] as? String == "user" }.count, 1)
            }
        }
    }
    func testSuccessfulNativeReadReleasesAccountForNextTurnAndLateCancelCannotTouchIt() async throws {
        try await withHarness { harness in
            let first = try harness.binding()
            let events = WorkspaceAccountEventProbe()
            try await harness.client.generateWorkspace(harness.request, binding: first) { events.append($0) }
            XCTAssertEqual(events.values.last, .completed(text: "Fresh native read completed.", finishReason: "stop", usage: nil))
            let active = await harness.client.active
            XCTAssertNil(active)
            XCTAssertTrue(first.workspace.publicationFence.authorize(grantID: harness.configuration.grantId))
            let gate = WorkspaceAccountGate()
            let nextRequest = try harness.nextRequest()
            let next = try harness.binding(request: nextRequest, gate: gate)
            let task = Task { try await harness.client.generateWorkspace(nextRequest, binding: next) { _ in } }
            try await gate.waitForEntry()
            await harness.client.cancelWorkspace(requestID: harness.request.requestID)
            XCTAssertTrue(next.workspace.publicationFence.authorize(grantID: harness.configuration.grantId))
            await gate.release()
            try await task.value
            XCTAssertEqual(try String(contentsOf: harness.project.appendingPathComponent("sample.txt"), encoding: .utf8), "account native read\n")
        }
    }

    func testAccountStaysBusyThroughCancelledNativeHandlerJoinThenCanReadAgain() async throws {
        try await withHarness { harness in
            let gate = WorkspaceAccountGate()
            let original = try harness.binding(gate: gate)
            let events = WorkspaceAccountEventProbe()
            let task = Task { try await harness.client.generateWorkspace(harness.request, binding: original) { events.append($0) } }
            try await gate.waitForEntry()
            let cancel = Task { await harness.client.cancelWorkspace(requestID: harness.request.requestID) }
            try await waitUntil { !original.workspace.publicationFence.authorize(grantID: harness.configuration.grantId) }
            do { try await harness.client.generateText(harness.request) { _ in }; XCTFail("Native join lost account reservation") }
            catch { XCTAssertEqual(error as? NativeRuntimeError, .busy) }
            let retained = await harness.client.active
            XCTAssertNotNil(retained, "Even an exited vendor must stay owned until native join")
            await gate.release()
            guard case .failure = await task.result else { return XCTFail("Cancelled read completed") }
            await cancel.value
            XCTAssertFalse(events.values.contains { if case .completed = $0 { return true }; return false })
            let next = try harness.binding()
            try await harness.client.generateWorkspace(harness.request, binding: next) { _ in }
            XCTAssertTrue(next.workspace.publicationFence.authorize(grantID: harness.configuration.grantId))
        }
    }

    func test75FSecondProjectWaitsThenRunsWithItsOwnGrant() async throws {
        try await assertQueuedProject(cancelSecond: false)
    }

    func test75FStoppingQueuedClaudeChatLeavesOriginalGrantRunning() async throws {
        try await assertQueuedProject(cancelSecond: true)
    }

    func test75FUnknownClaudeCleanupFailsQueuedTurnWithoutLendingItsSlot() async throws {
        let registry = ClaudeTextCancellationRegistry()
        let first = ClaudeTextCancellation()
        let second = ClaudeTextCancellation()
        XCTAssertTrue(registry.admit("first", first, prepared: true))
        XCTAssertTrue(registry.admit("second", second, prepared: true))
        let availability = try XCTUnwrap(registry.queuedAvailability("second", second))

        registry.refuseWaiting(after: "first", first)
        var waiter = availability.makeAsyncIterator()
        _ = await waiter.next()
        XCTAssertThrowsError(try registry.requireSlot("second", second)) {
            XCTAssertEqual($0 as? NativeClaudeAccountError, .cleanupIncomplete)
        }
        XCTAssertFalse(registry.admit("third", ClaudeTextCancellation(), prepared: true))
        XCTAssertTrue(registry.release("second", second))
        XCTAssertTrue(registry.isBusy, "The uncertain predecessor remains the exclusive account owner")
    }

    private func assertQueuedProject(cancelSecond: Bool) async throws {
        try await withHarness { harness in
            let firstGate = WorkspaceAccountGate()
            let firstProbe = WorkspaceReadProbe()
            let secondProbe = WorkspaceReadProbe()
            let secondProject = harness.root.appendingPathComponent("second-project")
            try FileManager.default.createDirectory(at: secondProject, withIntermediateDirectories: false)
            try Data("second project only".utf8).write(to: secondProject.appendingPathComponent("sample.txt"))
            let secondHost = try NativeAgentWorkspaceHost(rootURL: secondProject)
            let registry = ClaudeTextCancellationRegistry()
            func prepare(_ request: NativeRuntimeGenerateRequest, _ binding: NativeSubscriptionRunBinding) throws -> NativePreparedRuntimeRun {
                let runtime = NativeClaudeTextRuntime(cancellations: registry) { _ in
                    .init(client: harness.client, isCurrent: { true }, admitWorkspace: { _ in })
                }
                return try runtime.prepareRun(for: request, toolHandler: nil, subscriptionBinding: binding, workspaceBinding: nil)
            }
            let firstBinding = try harness.binding(gate: firstGate, readProbe: firstProbe)
            let first = try prepare(harness.request, firstBinding)
            let firstTask = collect(first)
            try await firstGate.waitForEntry()

            let secondRequest = try harness.nextRequest()
            let secondBinding = try harness.binding(request: secondRequest, using: secondHost, readProbe: secondProbe)
            let second = try prepare(secondRequest, secondBinding)
            let secondEvents = WorkspaceAccountEventProbe()
            let secondTask = collect(second, recording: secondEvents)
            try await waitUntil { secondEvents.values == [.waitingForConnection(.claude)] }
            XCTAssertTrue(secondProbe.outputs.isEmpty, "A held the exclusive vendor-state operation")

            if cancelSecond {
                second.requestCancellation()
                do { _ = try await secondTask.value; XCTFail("Cancelled chat unexpectedly completed") }
                catch { XCTAssertEqual(error as? NativeRuntimeError, .cancelled) }
                try await acknowledge(second)
                XCTAssertTrue(firstBinding.workspace.publicationFence.authorize(grantID: firstBinding.workspace.configuration.grantId))
            }

            await firstGate.release()
            try await settle(first, consuming: firstTask)
            XCTAssertEqual(firstProbe.outputs.count, 1)
            XCTAssertTrue(firstProbe.outputs.first?.contains("account native read") == true)
            if cancelSecond {
                XCTAssertTrue(secondProbe.outputs.isEmpty)
            } else {
                try await settle(second, consuming: secondTask)
                XCTAssertEqual(secondProbe.outputs.count, 1)
                XCTAssertTrue(secondProbe.outputs.first?.contains("second project only") == true)
            }
            XCTAssertNotEqual(firstBinding.workspace.configuration.grantId, secondBinding.workspace.configuration.grantId)
            await secondHost.revoke()
        }
    }

    private func collect(_ run: NativePreparedRuntimeRun,
                         recording probe: WorkspaceAccountEventProbe? = nil) -> Task<[NativeRuntimeEvent], Error> {
        Task {
            var output: [NativeRuntimeEvent] = []
            for try await item in run.events() {
                probe?.append(item)
                output.append(item)
            }
            return output
        }
    }

    private func settle(_ run: NativePreparedRuntimeRun, consuming task: Task<[NativeRuntimeEvent], Error>) async throws {
        let events = try await task.value
        XCTAssertEqual(events.last, .completed(text: "Fresh native read completed.", finishReason: "stop", usage: nil))
        try await acknowledge(run)
    }

    private func acknowledge(_ run: NativePreparedRuntimeRun) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await run.cleanup(.finish) == .pending {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(run.acknowledgeCleanup())
    }

    func testFinalDeliveryFailureReleasesSettledChildAndDoesNotPoisonNextTurn() async throws {
        try await withHarness { harness in
            let original = try harness.binding()
            do {
                try await harness.client.generateWorkspace(harness.request, binding: original) { event in
                    if case .completed = event { throw NativeRuntimeError.outputTooLarge }
                }
                XCTFail("Rejected final delivery succeeded")
            } catch { XCTAssertEqual(error as? NativeRuntimeError, .outputTooLarge) }
            XCTAssertFalse(original.workspace.publicationFence.authorize(grantID: harness.configuration.grantId))
            let next = try harness.binding()
            try await harness.client.generateWorkspace(harness.request, binding: next) { _ in }
            XCTAssertTrue(next.workspace.publicationFence.authorize(grantID: harness.configuration.grantId))
        }
    }

    private func withHarness(reportEfforts: Bool = false, _ body: (WorkspaceAccountHarness) async throws -> Void) async throws {
        let harness = try WorkspaceAccountHarness(reportEfforts: reportEfforts)
        do {
            try await body(harness)
            let drained = await harness.client.disconnect()
            XCTAssertTrue(drained)
            await harness.host.revoke()
            try FileManager.default.removeItem(at: harness.root)
        } catch {
            await harness.releaseGates()
            _ = await harness.client.disconnect()
            await harness.host.revoke()
            try? FileManager.default.removeItem(at: harness.root)
            throw error
        }
    }
    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}

@MainActor private final class WorkspaceAccountHarness {
    let root: URL
    let project: URL
    let client: NativeClaudeAccountClient
    let host: NativeAgentWorkspaceHost
    let configuration: NativeWorkspaceConfiguration
    let request: NativeRuntimeGenerateRequest
    private var gates: [WorkspaceAccountGate] = []
    init(reportEfforts: Bool = false) throws {
        root = URL(fileURLWithPath: "/private/tmp/FusionClaudeAccountComposition-" + UUID().uuidString)
        let base = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: root)
        project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        try Data("account native read\n".utf8).write(to: project.appendingPathComponent("sample.txt"))
        let originalScript = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/claude_workspace_run_fixture.py")
        let script = root.appendingPathComponent("peer.py")
        try FileManager.default.copyItem(at: originalScript, to: script)
        if reportEfforts {
            let source = try String(contentsOf: script, encoding: .utf8)
            let original = #"{"value": "default", "displayName": "Default"}"#
            guard source.contains(original), source.contains("ROOT = Path(sys.argv[2])") else { throw NativeRuntimeError.malformedResponse }
            let adapted = source.replacingOccurrences(of: original,
                with: #"{"value": "default", "displayName": "Default", "supportsEffort": True, "supportedEffortLevels": ["low", "high"]}"#)
                .replacingOccurrences(of: "ROOT = Path(sys.argv[2])", with: "ROOT = Path(sys.argv[2])\n(ROOT / 'argv.json').write_text(json.dumps(sys.argv))")
            try adapted.write(to: script, atomically: true, encoding: .utf8)
        }
        // Only this test substitutes the peer. Production continues to launch
        // the pinned vendor using the unchanged private-state sandbox profile.
        let profile = "(version 1)(allow default)(deny network*)(deny file-write*)(allow file-write* (subpath \"" + root.path + "\") (literal \"/dev/null\"))"
        let launch = NativeClaudeAccountLaunch(directory: base.directory, environment: base.environment,
            prefixArguments: ["-p", profile, "/usr/bin/python3", script.path, "read-success", root.path], lease: base.lease)
        client = NativeClaudeAccountClient(launch: launch)
        host = try NativeAgentWorkspaceHost(rootURL: project)
        configuration = try NativeWorkspaceConfiguration(grantID: host.grantID, tools: NativeSubscriptionToolCatalog.readNames)
        request = try .init(requestID: "fixture-run", prompt: "Read sample.txt", provider: .init(kind: .claude,
            providerId: "claude", modelId: "default", baseUrl: ""), timeout: .seconds(10),
            maximumOutputTokens: 256, subscriptionConnectionID: UUID().uuidString)
    }
    func binding(request selectedRequest: NativeRuntimeGenerateRequest? = nil, gate: WorkspaceAccountGate? = nil,
                 using selectedHost: NativeAgentWorkspaceHost? = nil,
                 readProbe: WorkspaceReadProbe? = nil) throws -> NativeSubscriptionRunBinding {
        let request = selectedRequest ?? request
        if let gate { gates.append(gate) }
        let host = selectedHost ?? host
        let configuration = try selectedHost.map {
            try NativeWorkspaceConfiguration(grantID: $0.grantID, tools: NativeSubscriptionToolCatalog.readNames)
        } ?? configuration
        let workspace = try NativeWorkspaceRunBinding(configuration: configuration) { call, _ in
            if let gate { await gate.enterAndWait() }
            let result = await host.execute(call)
            if result.success { readProbe?.append(result.output) }
            return result
        }
        return .init(requestID: request.requestID, subscriptionConnectionID: request.subscriptionConnectionID!,
            workspace: workspace, isCurrent: { workspace.publicationFence.authorize(grantID: configuration.grantId) })
    }
    func nextRequest(reasoningEffort: String? = nil) throws -> NativeRuntimeGenerateRequest {
        try .init(prompt: request.prompt, provider: request.provider, timeout: request.timeout,
                  maximumOutputTokens: request.maximumOutputTokens, subscriptionConnectionID: request.subscriptionConnectionID,
                  reasoningEffort: reasoningEffort)
    }
    func releaseGates() async { for gate in gates { await gate.release() } }
}

private actor WorkspaceAccountGate {
    private var entered = false
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    func enterAndWait() async {
        entered = true
        if released { return }
        await withCheckedContinuation { waiter = $0 }
    }
    func release() { released = true; waiter?.resume(); waiter = nil }
    func waitForEntry() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !entered {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}

private final class WorkspaceAccountEventProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [NativeRuntimeEvent] = []
    var values: [NativeRuntimeEvent] { lock.withLock { storage } }
    func append(_ event: NativeRuntimeEvent) { lock.withLock { storage.append(event) } }
}

private final class WorkspaceReadProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    var outputs: [String] { lock.withLock { storage } }
    func append(_ output: String) { lock.withLock { storage.append(output) } }
}
