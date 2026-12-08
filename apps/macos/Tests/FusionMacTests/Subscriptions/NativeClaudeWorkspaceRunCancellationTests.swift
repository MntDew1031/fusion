import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class NativeClaudeWorkspaceRunCancellationTests: XCTestCase {
    func test75LTrailingInformationAfterSuccessDrainsWithoutChangingNativeCompletion() async throws {
        try await withHarness(mode: "candidate-318-75l-trailing-info") { harness in
            let settled = await bounded(harness.start(), seconds: 5)
            let result = try XCTUnwrap(settled)
            guard case .success(let outcome) = result else { return XCTFail("Trailing information failed: \(result)") }
            XCTAssertEqual(outcome.candidate.text, "Synthetic list and read complete.")
            XCTAssertEqual(harness.handler.entered, 2)
            XCTAssertEqual(harness.handler.joined, 2)
            XCTAssertTrue(harness.fence.authorize(grantID: harness.configuration.grantId))
        }
    }

    func test75LTrailingControlCannotExecuteAfterSuccess() async throws {
        try await withHarness(mode: "candidate-318-75l-trailing-control") { harness in
            let settled = await bounded(harness.start(), seconds: 5)
            let result = try XCTUnwrap(settled)
            guard case .failure = result else { return XCTFail("Trailing control was accepted") }
            XCTAssertEqual(harness.handler.entered, 2)
            XCTAssertEqual(harness.handler.joined, 2)
            XCTAssertFalse(harness.fence.authorize(grantID: harness.configuration.grantId))
        }
    }

    func test75FCandidate318ProjectListAndReadTraverseNativeWorkspace() async throws {
        for mode in ["candidate-318-list", "candidate-318-read", "candidate-318-list-then-read", "candidate-318-exact"] {
            try await withHarness(mode: mode) { harness in
                let settled = await bounded(harness.start(), seconds: 5)
                let result = try XCTUnwrap(settled, "Candidate 2.1.318 \(mode) did not settle")
                guard case .success(let outcome) = result else {
                    return XCTFail("Candidate 2.1.318 \(mode) rejected a native project read: \(result)")
                }
                XCTAssertEqual(outcome.candidate.text,
                    mode == "candidate-318-exact" ? "Synthetic list and read complete." : "Synthetic delayed tool finished.")
                let expectedCalls = ["candidate-318-list-then-read", "candidate-318-exact"].contains(mode) ? 2 : 1
                XCTAssertEqual(harness.handler.entered, expectedCalls)
                XCTAssertEqual(harness.handler.joined, expectedCalls)
                XCTAssertTrue(try capturedToolReply(harness.root))
                if expectedCalls == 2 {
                    XCTAssertTrue(try capturedToolReply(harness.root, rpc: 3))
                }
                XCTAssertTrue(harness.fence.authorize(grantID: harness.configuration.grantId))
            }
        }
    }

    func test75HStreamedThinkingAfterProjectToolsUsesExactReceiptsAndKeepsThinkingPrivate() async throws {
        try await withHarness(mode: "candidate-318-thinking-after-tools") { harness in
            let settled = await bounded(harness.start(), seconds: 5)
            let result = try XCTUnwrap(settled)
            XCTAssertEqual(harness.handler.entered, 2)
            XCTAssertEqual(harness.handler.joined, 2)
            XCTAssertTrue(try capturedToolReply(harness.root, rpc: 2))
            XCTAssertTrue(try capturedToolReply(harness.root, rpc: 3))
            guard case .success(let outcome) = result else {
                return XCTFail("Thinking frame rejected after both native tool replies: \(result)")
            }
            XCTAssertEqual(outcome.candidate.text, "Synthetic list and read complete.")
            XCTAssertTrue(harness.fence.authorize(grantID: harness.configuration.grantId))
        }
    }

    func test75JPinned318ThinkingAfterToolResultsWithExactSixKeyEnvelope() async throws {
        let profile = try XCTUnwrap(NativeClaudeProtocolProfile(rawValue: "2.1.318"))
        XCTAssertEqual(profile, .candidate2_1_318)
        for label in ["updates", "summarized"] {
            try await assert75JThinkingReplay(profile: profile, fixture: "candidate_318", label: label)
        }
    }

    func test75JOtherAdmittedProfilesAcceptTheSameSixKeyEnvelope() async throws {
        try await assert75JThinkingReplay(profile: .candidate2_1_301, fixture: "candidate_301", label: "summarized")
        let profile = try NativeClaudeProtocolProfile.verified(version: "2.1.318")
        XCTAssertEqual(profile, .current("2.1.318"))
        try await assert75JThinkingReplay(profile: profile, fixture: "current_318", label: "summarized")
    }

    func test75JPinned318StillRequiresMessageIdentityOnTextDelta() async throws {
        try await withHarness(mode: "candidate-318-75j-candidate_318-missing_text_id", profile: .candidate2_1_318) { harness in
            let settled = await bounded(harness.start(), seconds: 5)
            XCTAssertEqual(harness.handler.joined, 2)
            guard case .failure = try XCTUnwrap(settled) else {
                return XCTFail("A text delta without the required message identity continued the turn")
            }
            let diagnostic = try XCTUnwrap(NativeClaudeWorkspaceRejectionStore.shared.records.last)
            XCTAssertEqual(diagnostic.deltaType, "text_delta")
            XCTAssertEqual(diagnostic.check, "stream-envelope")
        }
    }

    private func assert75JThinkingReplay(profile: NativeClaudeProtocolProfile, fixture: String, label: String) async throws {
        try await withHarness(mode: "candidate-318-75j-\(fixture)-\(label)", profile: profile) { harness in
            let settled = await bounded(harness.start(), seconds: 5)
            let result = try XCTUnwrap(settled)
            XCTAssertEqual(harness.handler.joined, 2, "\(profile) \(label)")
            XCTAssertTrue(try capturedToolReply(harness.root, rpc: 2))
            XCTAssertTrue(try capturedToolReply(harness.root, rpc: 3))
            guard case .success(let outcome) = result else {
                let diagnostic = try XCTUnwrap(NativeClaudeWorkspaceRejectionStore.shared.records.last)
                return XCTFail("\(profile) rejected \(label) after both native tool results at \(diagnostic.check) for \(diagnostic.deltaType)")
            }
            XCTAssertEqual(outcome.candidate.text, "Synthetic list and read complete.")
            XCTAssertTrue(harness.fence.authorize(grantID: harness.configuration.grantId))
        }
    }

    func test75IOrphanThinkingAndSignatureDeltasAfterToolResultsDoNotStopTheTurn() async throws {
        for label in ["updates", "summarized", "omitted", "future_style"] {
            try await withHarness(mode: "candidate-318-orphan-\(label)") { harness in
                let settled = await bounded(harness.start(), seconds: 5)
                let result = try XCTUnwrap(settled)
                XCTAssertEqual(harness.handler.entered, 2, label)
                XCTAssertEqual(harness.handler.joined, 2, label)
                XCTAssertTrue(try capturedToolReply(harness.root, rpc: 2))
                XCTAssertTrue(try capturedToolReply(harness.root, rpc: 3))
                guard case .success(let outcome) = result else {
                    return XCTFail("Orphan thinking stopped the turn for \(label): \(result)")
                }
                XCTAssertEqual(outcome.candidate.text, "Synthetic list and read complete.", label)
                XCTAssertTrue(harness.fence.authorize(grantID: harness.configuration.grantId))
            }
        }
    }

    func test75IOrphanThinkingStillRejectsForeignSessionAndReplayWithExactCheck() async throws {
        for (mode, check, reason) in [
            ("wrong_session", "stream-envelope", "tool-identity"),
            ("replay", "stream-event-id", "tool-replay")
        ] {
            try await withHarness(mode: "candidate-318-orphan-\(mode)") { harness in
                let settled = await bounded(harness.start(), seconds: 5)
                guard case .failure = try XCTUnwrap(settled) else {
                    return XCTFail("Invalid envelope admitted for \(mode)")
                }
                let diagnostic = try XCTUnwrap(NativeClaudeWorkspaceRejectionStore.shared.records.last)
                XCTAssertTrue(diagnostic.copyText.contains("check=\(check)"), diagnostic.copyText)
                XCTAssertTrue(diagnostic.copyText.contains("reason=\(reason)"), diagnostic.copyText)
                XCTAssertTrue(diagnostic.copyText.contains("active-block=none"), diagnostic.copyText)
            }
        }
    }

    func test75GParallelToolBlocksWithSecondCallbackBeforeFirstEcho() async throws {
        try await withHarness(mode: "candidate-318-parallel-singletons") { harness in
            let settled = await bounded(harness.start(), seconds: 5)
            let result = try XCTUnwrap(settled, "Parallel 2.1.318 workspace turn did not settle")
            guard case .success(let outcome) = result else {
                return XCTFail("Parallel 2.1.318 workspace turn rejected: \(result)")
            }
            XCTAssertEqual(outcome.candidate.text, "Synthetic list and read complete.")
            XCTAssertEqual(harness.handler.entered, 2)
            XCTAssertEqual(harness.handler.joined, 2)
            XCTAssertTrue(try capturedToolReply(harness.root, rpc: 2))
            XCTAssertTrue(try capturedToolReply(harness.root, rpc: 3))
            XCTAssertTrue(harness.fence.authorize(grantID: harness.configuration.grantId))
        }
    }

    func testCancellationWhileSetupWriteIsPendingRevokesAndNeverEntersNativeHandler() async throws {
        try await withHarness(mode: "setup-block", largeRequest: true) { harness in
            let task = harness.start()
            try await waitForFile(harness.root.appendingPathComponent("setup-read-started"))
            XCTAssertFalse(harness.events.values.contains(.accepted))

            harness.run.cancelAdmission()
            XCTAssertFalse(harness.fence.authorize(grantID: harness.configuration.grantId))
            let settled = await bounded(task, seconds: 5)
            let result = try XCTUnwrap(settled, "Cancelled setup did not settle")
            guard case .failure = result else { return XCTFail("Cancelled setup produced an outcome") }
            XCTAssertEqual(harness.handler.entered, 0)
            XCTAssertFalse(try capturedToolReply(harness.root))
            XCTAssertTrue(harness.process.hasExited)
        }
    }

    func testCancellationDuringActualNativeHandlerJoinsBeforeCleanupAndPublishesNothingLate() async throws {
        let gate = HandlerGate()
        try await withHarness(mode: "pending-read", gate: gate) { harness in
            let task = harness.start()
            try await waitUntil { harness.handler.entered == 1 }
            XCTAssertEqual(harness.handler.joined, 0)

            harness.run.cancelAdmission()
            XCTAssertFalse(harness.fence.authorize(grantID: harness.configuration.grantId))
            await gate.release()
            let settled = await bounded(task, seconds: 5)
            let result = try XCTUnwrap(settled, "Cancelled native handler did not join")
            guard case .failure = result else { return XCTFail("Cancelled native handler produced an outcome") }
            XCTAssertEqual(harness.handler.entered, 1)
            XCTAssertEqual(harness.handler.joined, 1)
            XCTAssertFalse(try capturedToolReply(harness.root))
            XCTAssertTrue(harness.process.hasExited)
        }
    }

    func testOutputAfterTerminalCandidateRejectsRunInsteadOfDeliveringSuccess() async throws {
        try await withHarness(mode: "post-terminal") { harness in
            let task = harness.start()
            let settled = await bounded(task, seconds: 5)
            let result = try XCTUnwrap(settled, "Post-terminal run hung")
            guard case .failure = result else { return XCTFail("Extra output was accepted") }
            XCTAssertFalse(harness.fence.authorize(grantID: harness.configuration.grantId))
            XCTAssertTrue(harness.process.hasExited)
            XCTAssertEqual(harness.handler.entered, 0)
        }
    }

    func testEOFDoesNotCompleteRunBeforeLeaderExit() async throws {
        try await withHarness(mode: "eof-hold") { harness in
            let completion = CompletionProbe()
            let task = harness.start(completion: completion)
            try await waitForFile(harness.root.appendingPathComponent("stdout-closed"))
            XCTAssertFalse(completion.finished, "Pipe EOF was mistaken for leader exit")
            XCTAssertFalse(harness.process.hasExited)

            try Data().write(to: harness.root.appendingPathComponent("release-exit"))
            let settled = await bounded(task, seconds: 5)
            let result = try XCTUnwrap(settled, "Run did not observe leader exit")
            guard case .success(let outcome) = result else { return XCTFail("Valid delayed exit failed") }
            XCTAssertEqual(outcome.candidate.text, "Wait for the real leader exit.")
            XCTAssertTrue(completion.finished)
            XCTAssertEqual(harness.process.exitCode, 0)
        }
    }

    func testFreshBindingSucceedsAfterCancelledRunWithoutLateOldPublication() async throws {
        let oldGate = HandlerGate()
        try await withHarness(mode: "pending-read", gate: oldGate) { old in
            let oldTask = old.start()
            try await waitUntil { old.handler.entered == 1 }
            old.run.cancelAdmission()
            await oldGate.release()
            let oldSettled = await bounded(oldTask, seconds: 5)
            let oldResult = try XCTUnwrap(oldSettled, "Old run did not settle")
            guard case .failure = oldResult else { return XCTFail("Old run unexpectedly succeeded") }
            XCTAssertFalse(try capturedToolReply(old.root))
            XCTAssertEqual(old.handler.joined, 1)

            try await withHarness(mode: "read-success") { fresh in
                XCTAssertFalse(old.fence === fresh.fence)
                let freshTask = fresh.start()
                let freshSettled = await bounded(freshTask, seconds: 5)
                let result = try XCTUnwrap(freshSettled, "Replacement run hung")
                guard case .success(let outcome) = result else { return XCTFail("Replacement run failed") }
                XCTAssertEqual(outcome.candidate.text, "Fresh native read completed.")
                XCTAssertEqual(fresh.handler.entered, 1)
                XCTAssertEqual(fresh.handler.joined, 1)
                XCTAssertTrue(try capturedToolReply(fresh.root))
                XCTAssertTrue(fresh.fence.authorize(grantID: fresh.configuration.grantId))
                XCTAssertFalse(old.fence.authorize(grantID: old.configuration.grantId))
            }
        }
    }

    private func withHarness(
        mode: String,
        profile: NativeClaudeProtocolProfile? = nil,
        largeRequest: Bool = false,
        gate: HandlerGate? = nil,
        body: (Harness) async throws -> Void
    ) async throws {
        let harness = try Harness(mode: mode, profile: profile, largeRequest: largeRequest, gate: gate)
        do {
            try await body(harness)
            let drained = await harness.run.cancelAndDrain()
            XCTAssertTrue(drained)
            await harness.host.revoke()
            try FileManager.default.removeItem(at: harness.root)
        } catch {
            harness.run.cancelAdmission()
            await gate?.release()
            _ = await harness.run.cancelAndDrain()
            await harness.host.revoke()
            try? FileManager.default.removeItem(at: harness.root)
            throw error
        }
    }

    private func waitForFile(_ url: URL, seconds: Double = 5) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while !FileManager.default.fileExists(atPath: url.path) {
            guard ContinuousClock.now < deadline else { throw TestFailure.timedOut(url.lastPathComponent) }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private func waitUntil(seconds: Double = 5, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while !condition() {
            guard ContinuousClock.now < deadline else { throw TestFailure.timedOut("condition") }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private func bounded<T: Sendable>(_ task: Task<T, Never>, seconds: Double) async -> T? {
        await withCheckedContinuation { continuation in
            let race = OneShot<T>(continuation)
            Task { race.resolve(await task.value) }
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                race.resolve(nil)
            }
        }
    }

    private func capturedToolReply(_ root: URL, rpc: Int = 2) throws -> Bool {
        let url = root.appendingPathComponent("stdin.jsonl")
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        return try String(contentsOf: url, encoding: .utf8).split(separator: "\n").contains { line in
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let response = object["response"] as? [String: Any],
                  let nested = response["response"] as? [String: Any],
                  let mcp = nested["mcp_response"] as? [String: Any] else { return false }
            return mcp["id"] as? Int == rpc && mcp["result"] != nil
        }
    }
}

private enum CapturedRunResult: @unchecked Sendable {
    case success(NativeClaudeWorkspaceRun.Outcome)
    case failure(Error)
}

private enum TestFailure: Error {
    case timedOut(String)
}

private final class Harness: @unchecked Sendable {
    let root: URL
    let process: NativeClaudeAccountProcess
    let host: NativeAgentWorkspaceHost
    let configuration: NativeWorkspaceConfiguration
    let fence: NativeWorkspacePublicationFence
    let events = EventProbe()
    let handler = HandlerProbe()
    let run: NativeClaudeWorkspaceRun

    @MainActor
    init(mode: String, profile: NativeClaudeProtocolProfile?, largeRequest: Bool, gate: HandlerGate?) throws {
        root = URL(fileURLWithPath: "/private/tmp/FusionClaudeRunCancellation-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let workspace = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        try Data("replacement file\n".utf8).write(to: workspace.appendingPathComponent("sample.txt"))
        try Data("Synthetic file content.".utf8).write(to: workspace.appendingPathComponent("synthetic.txt"))
        host = try NativeAgentWorkspaceHost(rootURL: workspace)
        let nativeConfiguration = try NativeWorkspaceConfiguration(grantID: host.grantID,
            tools: NativeSubscriptionToolCatalog.readNames)
        configuration = nativeConfiguration
        let handlerProbe = handler
        let nativeHost = host
        let workspaceBinding = try NativeWorkspaceRunBinding(configuration: nativeConfiguration) { call, _ in
            handlerProbe.enter()
            if let gate { await gate.wait() }
            let result = await nativeHost.execute(call)
            handlerProbe.join()
            return result
        }
        fence = workspaceBinding.publicationFence
        let connection = UUID().uuidString.lowercased()
        let binding = NativeSubscriptionRunBinding(requestID: "fixture-run",
            subscriptionConnectionID: connection, workspace: workspaceBinding,
            isCurrent: { workspaceBinding.publicationFence.authorize(grantID: nativeConfiguration.grantId) })
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let script = tests.appendingPathComponent("Fixtures/claude_workspace_run_fixture.py")
        process = try NativeClaudeAccountProcess(executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: [script.path, mode, root.path], directory: root,
            environment: ["HOME": root.path, "TMPDIR": root.path, "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"])
        let large = String(repeating: "x", count: 32_768)
        let candidate = mode.hasPrefix("candidate-318-")
        let request = try NativeRuntimeGenerateRequest(requestID: "fixture-run",
            prompt: largeRequest ? large : "Use native tools if scripted, then finish.",
            history: largeRequest ? [.init(role: .user, content: large)] : [],
            provider: .init(kind: .claude, providerId: "claude", modelId: candidate ? "haiku" : "default", baseUrl: ""),
            timeout: .seconds(10), maximumOutputTokens: 256, subscriptionConnectionID: connection)
        let eventProbe = events
        run = try NativeClaudeWorkspaceRun(process: process, request: request, binding: binding,
            protocolProfile: profile ?? (candidate ? .current("2.1.318") : .pinned2_1_133),
            onEvent: { eventProbe.append($0) })
    }

    func start(completion: CompletionProbe? = nil) -> Task<CapturedRunResult, Never> {
        Task {
            let result: CapturedRunResult
            do { result = .success(try await run.run()) }
            catch { result = .failure(error) }
            completion?.finish()
            return result
        }
    }
}

private actor HandlerGate {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if released { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

private final class HandlerProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var entries = 0
    private var joins = 0
    var entered: Int { lock.withLock { entries } }
    var joined: Int { lock.withLock { joins } }
    func enter() { lock.withLock { entries += 1 } }
    func join() { lock.withLock { joins += 1 } }
}

private final class EventProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [NativeRuntimeEvent] = []
    var values: [NativeRuntimeEvent] { lock.withLock { storage } }
    func append(_ event: NativeRuntimeEvent) { lock.withLock { storage.append(event) } }
}

private final class CompletionProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var finished: Bool { lock.withLock { value } }
    func finish() { lock.withLock { value = true } }
}

private final class OneShot<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T?, Never>?
    init(_ continuation: CheckedContinuation<T?, Never>) { self.continuation = continuation }
    func resolve(_ value: T?) {
        let pending = lock.withLock { () -> CheckedContinuation<T?, Never>? in
            let pending = continuation
            continuation = nil
            return pending
        }
        pending?.resume(returning: value)
    }
}
