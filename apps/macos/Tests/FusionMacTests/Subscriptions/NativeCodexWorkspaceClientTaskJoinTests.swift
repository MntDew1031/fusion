import Darwin
import Foundation
import OSLog
import XCTest
@testable import FusionMac

final class NativeCodexWorkspaceClientTaskJoinTests: XCTestCase {
    func testUnknownWorkspaceNotificationIsRecordedAndTurnCompletes() async throws {
        let started = Date()
        let result = try await workspaceNotificationRun(.unknownNotification)
        XCTAssertEqual(try result.get().text, "workspace reply")
        try await assertWorkspaceDiagnostic(since: started, fields: ["method=turn/diff/updated"])
    }

    func testWorkspaceNotificationErrorRecordsPinnedCategoryOnly() async throws {
        let started = Date()
        let result = try await workspaceNotificationRun(.categorizedError)
        XCTAssertThrowsError(try result.get()) {
            XCTAssertEqual($0 as? NativeCodexTransportError, .remoteFailure)
        }
        try await assertWorkspaceDiagnostic(since: started, fields: ["method=error", "code=badRequest"])
    }

    func testWorkspaceFailedTurnWithoutCategoryRecordsGenericFailure() async throws {
        let started = Date()
        let result = try await workspaceNotificationRun(.uncategorizedError)
        XCTAssertThrowsError(try result.get()) {
            XCTAssertEqual($0 as? NativeCodexTransportError, .remoteFailure)
        }
        try await assertWorkspaceDiagnostic(since: started, fields: ["method=turn/completed", "code=transport-remote"])
    }

    func testWorkspaceStillRejectsForeignAdvisoryAndUnsupportedCriticalNotifications() async throws {
        let foreign = try await workspaceNotificationRun(.foreignNotification)
        XCTAssertThrowsError(try foreign.get()) {
            XCTAssertEqual($0 as? NativeSubscriptionToolError, .invalidIdentity)
        }
        let started = Date()
        let critical = try await workspaceNotificationRun(.criticalNotification)
        XCTAssertThrowsError(try critical.get()) {
            XCTAssertEqual($0 as? NativeSubscriptionToolError, .unsupported)
        }
        try await assertWorkspaceDiagnostic(since: started, fields: ["method=item/commandExecution/outputDelta",
                                                                    "code=tool-unsupported"])
    }

    private func workspaceNotificationRun(_ mode: WorkspaceClientTaskFixture.Mode) async throws
        -> Result<NativeCodexWorkspaceClient.Outcome, Error> {
        let fixture = try WorkspaceClientTaskFixture(mode: mode)
        let gate = WorkspaceClientTaskRoleGate(target: .perform)
        await gate.release()
        let harness = try WorkspaceClientTaskHarness(fixture: fixture, gate: gate)
        addTeardownBlock {
            _ = await harness.client.cancelAndDrain()
            fixture.launch.lease.releaseAfterOwnedDrain()
            fixture.remove()
        }
        do {
            return .success(try await harness.client.runBorrowed(
                launch: fixture.launch, model: "fixture-model", prompt: "fixture", remaining: .seconds(10)
            ))
        } catch {
            return .failure(error)
        }
    }

    private func assertWorkspaceDiagnostic(since start: Date, fields: [String]) async throws {
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let position = store.position(date: start)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        repeat {
            let entries = try store.getEntries(at: position)
            for case let entry as OSLogEntryLog in entries where entry.date >= start
                && entry.subsystem == "com.obsidian-raven.fusion.mac.app" && entry.category == "CodexWorkspace" {
                let message = entry.composedMessage
                XCTAssertFalse(message.contains("fixture-private"))
                if fields.allSatisfy({ message.split(separator: " ").contains(Substring($0)) }) { return }
            }
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        XCTFail("Missing workspace diagnostic with \(fields.joined(separator: ", "))")
    }

    func testBorrowedWorkspacePreservesCapturedEffortOnTheTurnOnly() async throws {
        for effort in ["vendor-custom", nil, "low", "high"] as [String?] {
            let fixture = try WorkspaceClientTaskFixture(mode: .normal)
            let gate = WorkspaceClientTaskRoleGate(target: .perform)
            await gate.release()
            let harness = try WorkspaceClientTaskHarness(fixture: fixture, gate: gate)
            addTeardownBlock {
                _ = await harness.client.cancelAndDrain()
                fixture.launch.lease.releaseAfterOwnedDrain(); fixture.remove()
            }
            let request = try NativeRuntimeGenerateRequest(prompt: "normal",
                provider: .init(kind: .codex, providerId: "codex", modelId: "selected-fixture", baseUrl: ""),
                subscriptionConnectionID: UUID().uuidString, reasoningEffort: effort)
            let evidence = try XCTUnwrap(NativeSubscriptionDispatchRecord.capture(request))
            let result = try await harness.client.runBorrowed(launch: fixture.launch, model: "fixture-model", reasoningEffort: effort, prompt: "normal", remaining: .seconds(10), dispatchEvidence: evidence)
            XCTAssertEqual(result.text, "workspace reply")
            let turnJSON = try await fixture.waitForMarker("turn-params")
            let threadJSON = try await fixture.waitForMarker("thread-params")
            let turn = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(turnJSON.utf8)) as? [String: Any])
            let thread = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(threadJSON.utf8)) as? [String: Any])
            XCTAssertEqual(turn["effort"] as? String, effort)
            XCTAssertNil(thread["effort"])
            XCTAssertEqual(evidence.snapshot.serializedModel, .init(try XCTUnwrap(thread["model"] as? String)))
            XCTAssertEqual(evidence.snapshot.serializedEffort, .init(turn["effort"] as? String))
            XCTAssertEqual(evidence.snapshot.identity.selectedModel, .init("selected-fixture"))
            XCTAssertEqual(evidence.snapshot.modelWrite, .completedLocally)
            XCTAssertEqual(evidence.snapshot.inputWrite, .completedLocally)
            XCTAssertFalse(evidence.snapshot.metadataInconsistent)
        }
    }
    func testNormalCompletionWaitsForEveryHeldRootAndPreservesFinalOutputAndFence() async throws {
        for role in [NativeCodexWorkspaceTaskRole.perform, .timeout, .cancellation] {
            let fixture = try WorkspaceClientTaskFixture(mode: .normal)
            let gate = WorkspaceClientTaskRoleGate(target: role)
            let harness = try WorkspaceClientTaskHarness(fixture: fixture, gate: gate)
            let returned = WorkspaceClientBoolProbe()
            let runReturnedWhileHeld = XCTestExpectation(description: "run returned before \(role) joined")
            runReturnedWhileHeld.isInverted = true
            let runHold = WorkspaceClientCompletionHold()
            defer { runHold.release() }
            let run = Task {
                defer {
                    returned.record(true)
                    if runHold.isHolding { runReturnedWhileHeld.fulfill() }
                }
                return try await harness.client.runBorrowed(
                    launch: fixture.launch, model: "fixture-model", prompt: "normal", remaining: .seconds(10)
                )
            }
            addTeardownBlock {
                run.cancel()
                await gate.release()
                _ = await harness.client.cancelAndDrain()
                fixture.launch.lease.releaseAfterOwnedDrain()
                fixture.remove()
            }

            await fulfillment(of: [gate.entered], timeout: 4)
            let finalMarker = try await fixture.waitForMarker("final-output")
            let eofMarker = try await fixture.waitForMarker("eof")
            XCTAssertEqual(finalMarker, "workspace reply")
            XCTAssertEqual(eofMarker, "1")
            await fulfillment(of: [runReturnedWhileHeld], timeout: 0.05)
            XCTAssertEqual(harness.accepted.count, 1)
            XCTAssertEqual(harness.deltas.text, "workspace reply")
            XCTAssertTrue(harness.fence.authorize(grantID: harness.grantID))
            let pendingState = await harness.client.cleanupState
            XCTAssertEqual(pendingState, .pending)

            let finishStarted = XCTestExpectation(description: "finishAndDrain caller started for \(role)")
            let finishReturned = XCTestExpectation(description: "finishAndDrain returned for \(role)")
            let returnedWhileHeld = XCTestExpectation(description: "finishAndDrain returned before \(role) joined")
            returnedWhileHeld.isInverted = true
            let finishHold = WorkspaceClientCompletionHold()
            defer { finishHold.release() }
            let finishing = Task {
                finishStarted.fulfill()
                let value = await harness.client.finishAndDrainState()
                if finishHold.isHolding { returnedWhileHeld.fulfill() }
                finishReturned.fulfill()
                return value
            }
            await fulfillment(of: [finishStarted], timeout: 1)
            await fulfillment(of: [returnedWhileHeld], timeout: 0.05)
            let pendingAfterWindow = await harness.client.cleanupState
            XCTAssertEqual(pendingAfterWindow, .pending)

            runHold.release()
            finishHold.release()
            await gate.release()
            guard await XCTWaiter.fulfillment(of: [finishReturned], timeout: 4) == .completed else {
                finishing.cancel()
                XCTFail("finishAndDrainState did not return after \(role) joined")
                throw NativeCodexTransportError.timedOut
            }
            try await waitUntil("Held \(role) root did not join") { returned.didReturn }
            let outcome = try await run.value
            let drained = await finishing.value
            XCTAssertEqual(drained, .settled)
            let settledState = await harness.client.cleanupState
            XCTAssertEqual(settledState, .settled)
            XCTAssertEqual(outcome.text, "workspace reply")
            XCTAssertEqual(outcome.calls, 0)
            XCTAssertTrue(harness.fence.authorize(grantID: harness.grantID))
        }
    }

    func testCancellationWaitsForHeldWorkerAfterNativeReplyWasWritten() async throws {
        let fixture = try WorkspaceClientTaskFixture(mode: .tool)
        let gate = WorkspaceClientTaskRoleGate(target: .worker(1))
        let harness = try WorkspaceClientTaskHarness(fixture: fixture, gate: gate)
        let returned = WorkspaceClientBoolProbe()
        let runReturnedWhileHeld = XCTestExpectation(description: "worker run returned before join")
        runReturnedWhileHeld.isInverted = true
        let runHold = WorkspaceClientCompletionHold()
        defer { runHold.release() }
        let run = Task {
            defer {
                returned.record(true)
                if runHold.isHolding { runReturnedWhileHeld.fulfill() }
            }
            return try await harness.client.runBorrowed(
                launch: fixture.launch, model: "fixture-model", prompt: "read fixture", remaining: .seconds(10)
            )
        }
        addTeardownBlock {
            run.cancel()
            await gate.release()
            _ = await harness.client.cancelAndDrain()
            fixture.launch.lease.releaseAfterOwnedDrain()
            fixture.remove()
        }

        await fulfillment(of: [gate.entered], timeout: 4)
        let replyMarker = try await fixture.waitForMarker("tool-reply")
        XCTAssertEqual(replyMarker, "900")
        XCTAssertEqual(harness.nativeCalls.count, 1)
        let cancelStarted = XCTestExpectation(description: "worker-root cancellation caller started")
        let cancelReturned = XCTestExpectation(description: "worker-root cancellation returned")
        let returnedWhileHeld = XCTestExpectation(description: "worker-root cancellation returned before join")
        returnedWhileHeld.isInverted = true
        let cancellationHold = WorkspaceClientCompletionHold()
        defer { cancellationHold.release() }
        let cancelling = Task {
            cancelStarted.fulfill()
            let value = await harness.client.cancelAndDrainState()
            if cancellationHold.isHolding { returnedWhileHeld.fulfill() }
            cancelReturned.fulfill()
            return value
        }
        await fulfillment(of: [cancelStarted], timeout: 1)
        let termMarker = try await fixture.waitForMarker("term")
        XCTAssertEqual(termMarker, "1")
        XCTAssertFalse(harness.fence.authorize(grantID: harness.grantID))
        let observedCancellation = await harness.client.observeCancellationCleanup()
        XCTAssertEqual(observedCancellation, .pending)
        await fulfillment(of: [runReturnedWhileHeld], timeout: 0.05)
        await fulfillment(of: [returnedWhileHeld], timeout: 0.05)
        let pendingAfterWindow = await harness.client.cleanupState
        XCTAssertEqual(pendingAfterWindow, .pending)

        runHold.release()
        cancellationHold.release()
        await gate.release()
        guard await XCTWaiter.fulfillment(of: [cancelReturned], timeout: 4) == .completed else {
            cancelling.cancel()
            XCTFail("cancelAndDrainState did not return after the worker joined")
            throw NativeCodexTransportError.timedOut
        }
        try await waitUntil("held workspace worker did not join") { returned.didReturn }
        let drained = await cancelling.value
        XCTAssertEqual(drained, .settled)
        let settledState = await harness.client.cleanupState
        XCTAssertEqual(settledState, .settled)
        do {
            _ = try await run.value
            XCTFail("Cancelled worker run completed")
        } catch {
            XCTAssertEqual(error as? NativeCodexTransportError, .cancelled)
        }
    }

    func testCallerCancellationDuringHeldPerformSuppressesCompletedRunUntilJoin() async throws {
        let fixture = try WorkspaceClientTaskFixture(mode: .normal)
        let gate = WorkspaceClientTaskRoleGate(target: .perform)
        let harness = try WorkspaceClientTaskHarness(fixture: fixture, gate: gate)
        let returned = WorkspaceClientBoolProbe()
        let runReturnedWhileHeld = XCTestExpectation(description: "perform run returned before join")
        runReturnedWhileHeld.isInverted = true
        let runHold = WorkspaceClientCompletionHold()
        defer { runHold.release() }
        let run = Task {
            defer {
                returned.record(true)
                if runHold.isHolding { runReturnedWhileHeld.fulfill() }
            }
            return try await harness.client.runBorrowed(
                launch: fixture.launch, model: "fixture-model", prompt: "cancel after body", remaining: .seconds(10)
            )
        }
        addTeardownBlock {
            run.cancel()
            await gate.release()
            _ = await harness.client.cancelAndDrain()
            fixture.launch.lease.releaseAfterOwnedDrain()
            fixture.remove()
        }

        await fulfillment(of: [gate.entered], timeout: 4)
        let eofMarker = try await fixture.waitForMarker("eof")
        XCTAssertEqual(eofMarker, "1")
        XCTAssertTrue(harness.fence.authorize(grantID: harness.grantID))
        run.cancel()
        try await waitUntil("caller cancellation did not revoke the original fence") {
            !harness.fence.authorize(grantID: harness.grantID)
        }
        let cancelStarted = XCTestExpectation(description: "perform-root cancellation caller started")
        let cancelReturned = XCTestExpectation(description: "perform-root cancellation returned")
        let returnedWhileHeld = XCTestExpectation(description: "perform-root cancellation returned before join")
        returnedWhileHeld.isInverted = true
        let cancellationHold = WorkspaceClientCompletionHold()
        defer { cancellationHold.release() }
        let cancelling = Task {
            cancelStarted.fulfill()
            let value = await harness.client.cancelAndDrainState()
            if cancellationHold.isHolding { returnedWhileHeld.fulfill() }
            cancelReturned.fulfill()
            return value
        }
        await fulfillment(of: [cancelStarted], timeout: 1)
        let observedCancellation = await harness.client.observeCancellationCleanup()
        XCTAssertEqual(observedCancellation, .pending)
        await fulfillment(of: [runReturnedWhileHeld], timeout: 0.05)
        await fulfillment(of: [returnedWhileHeld], timeout: 0.05)
        let pendingAfterWindow = await harness.client.cleanupState
        XCTAssertEqual(pendingAfterWindow, .pending)

        runHold.release()
        cancellationHold.release()
        await gate.release()
        guard await XCTWaiter.fulfillment(of: [cancelReturned], timeout: 4) == .completed else {
            cancelling.cancel()
            XCTFail("cancelAndDrainState did not return after perform joined")
            throw NativeCodexTransportError.timedOut
        }
        try await waitUntil("cancelled perform root did not join") { returned.didReturn }
        let drained = await cancelling.value
        XCTAssertEqual(drained, .settled)
        let settledState = await harness.client.cleanupState
        XCTAssertEqual(settledState, .settled)
        do {
            _ = try await run.value
            XCTFail("Cancelled perform published a completed run")
        } catch {
            XCTAssertEqual(error as? NativeCodexTransportError, .cancelled)
        }
    }

    func testArmedCurrentnessHoldDoesNotCaptureAnEarlierUnrelatedTask() async {
        let currentHold = WorkspaceClientArmedCurrentHold()
        // Arming represents onAccepted in the perform task. Force a different
        // task to check currentness first, as a pre-ack tool worker can do.
        currentHold.arm()
        let childReturned = XCTestExpectation(description: "unrelated currentness caller returned")
        let child = Task {
            await currentHold.waitIfArmed()
            childReturned.fulfill()
        }
        addTeardownBlock {
            await currentHold.release()
            await child.value
        }
        let result = await XCTWaiter.fulfillment(of: [childReturned], timeout: 4)
        await currentHold.release()
        await child.value
        XCTAssertEqual(result, .completed,
            "The armed perform hold must not capture an earlier unrelated currentness caller")
    }

    func testInvalidToolIsRefusedBeforeOrAfterTurnAckWithoutNativeExecution() async throws {
        for mode in [WorkspaceClientTaskFixture.Mode.invalidTool, .preackInvalidTool] {
            let fixture = try WorkspaceClientTaskFixture(mode: mode)
            let gate = WorkspaceClientTaskRoleGate(target: .perform)
            await gate.release()
            let harness = try WorkspaceClientTaskHarness(fixture: fixture, gate: gate)
            addTeardownBlock {
                _ = await harness.client.cancelAndDrain()
                fixture.launch.lease.releaseAfterOwnedDrain(); fixture.remove()
            }
            let result = try await harness.client.runBorrowed(launch: fixture.launch, model: "fixture-model",
                prompt: "synthetic invalid tool", remaining: .seconds(10))
            XCTAssertEqual(result.text, "answer after refusal"); XCTAssertEqual(result.calls, 0)
            XCTAssertEqual(harness.nativeCalls.count, 0)
            XCTAssertEqual(harness.accepted.count, 1)
        }
    }

    func testBufferedToolHistoryFailureWinsOverCancelledHeldCurrentness() async throws {
        let fixture = try WorkspaceClientTaskFixture(mode: .preackTool)
        let workerGate = WorkspaceClientTaskRoleGate(target: .worker(1))
        let currentHold = WorkspaceClientArmedCurrentHold()
        let historyHold = WorkspaceClientAsyncHold()
        let harness = try WorkspaceClientTaskHarness(fixture: fixture, gate: workerGate,
            currentHold: currentHold, historyBeginHold: historyHold)
        let run = Task {
            try await harness.client.runBorrowed(
                launch: fixture.launch, model: "fixture-model", prompt: "read fixture", remaining: .seconds(10))
        }
        addTeardownBlock {
            run.cancel()
            await historyHold.release(); await currentHold.release(); await workerGate.release()
            _ = await harness.client.cancelAndDrain()
            fixture.launch.lease.releaseAfterOwnedDrain(); fixture.remove()
        }
        await fulfillment(of: [currentHold.entered, historyHold.entered], timeout: 4)
        await historyHold.release()
        // The worker hook runs after work.failed has stored the history error.
        await fulfillment(of: [workerGate.entered], timeout: 4)
        await currentHold.release(); await workerGate.release()
        do {
            _ = try await run.value
            XCTFail("Buffered history failure completed the run")
        } catch {
            XCTAssertEqual(error as? NativeRuntimeError, NativeChatToolHistoryCapture.storageFailure,
                "Legacy client returned \(String(reflecting: error)) after the held currentness gate")
        }
        XCTAssertEqual(harness.nativeCalls.count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("tool-reply").path))
        let drained = await harness.client.cancelAndDrainState()
        XCTAssertEqual(drained, .settled)
        currentHold.assertCompleteWitness()
    }

    private func waitUntil(_ message: String, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !predicate() {
            guard ContinuousClock.now < deadline else {
                XCTFail(message)
                throw NativeCodexTransportError.timedOut
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private actor WorkspaceClientTaskGate {
    private var open = false
    private var waiters = [CheckedContinuation<Void, Never>]()
    func wait() async {
        if !open { await withCheckedContinuation { waiters.append($0) } }
    }
    func release() {
        open = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}

private final class WorkspaceClientTaskRoleGate: @unchecked Sendable {
    let entered = XCTestExpectation(description: "workspace client task reached post-body gate")
    private let target: NativeCodexWorkspaceTaskRole
    private let gate = WorkspaceClientTaskGate()
    private let lock = NSLock()
    private var held = false
    init(target: NativeCodexWorkspaceTaskRole) { self.target = target }
    func holdIfTarget(_ role: NativeCodexWorkspaceTaskRole) async {
        guard role == target else { return }
        let first = lock.withLock {
            guard !held else { return false }
            held = true
            return true
        }
        guard first else { return }
        entered.fulfill()
        await gate.wait()
    }
    func release() async { await gate.release() }
}

private final class WorkspaceClientAsyncHold: @unchecked Sendable {
    let entered = XCTestExpectation(description: "workspace client held history begin")
    private let gate = WorkspaceClientTaskGate()
    func wait() async { entered.fulfill(); await gate.wait() }
    func release() async { await gate.release() }
}

private final class WorkspaceClientArmedCurrentHold: @unchecked Sendable {
    let entered = XCTestExpectation(description: "workspace client held post-accept currentness")
    private let lock = NSLock()
    private let gate = WorkspaceClientTaskGate()
    private struct Witness {
        var acceptedTask: Int?
        var arms = 0
        var claims = 0
        var matchingChecks = 0
        var otherChecks = 0
        var released = false
        var historyTasks = [Int]()
        var workerTasks = [Int]()
        var performTasks = [Int]()
        var historyFailureWhileHeld = false
        var workerBodyWhileHeld = false
        var isHolding: Bool { claims == 1 && !released }
    }
    private var witness = Witness()

    private static func currentFingerprint() -> Int? {
        // Copy only the scalar inside the API's scope. No task handle escapes.
        let fingerprint = withUnsafeCurrentTask { $0?.hashValue }
        XCTAssertNotNil(fingerprint, "The currentness fixture requires an actual Swift task")
        return fingerprint
    }

    func arm() {
        guard let fingerprint = Self.currentFingerprint() else { return }
        let arms = lock.withLock {
            witness.arms += 1
            if witness.arms == 1 { witness.acceptedTask = fingerprint }
            return witness.arms
        }
        XCTAssertEqual(arms, 1, "onAccepted must identify the perform task exactly once")
    }

    func waitIfArmed() async {
        guard lock.withLock({ witness.acceptedTask != nil }),
              let fingerprint = Self.currentFingerprint() else { return }
        let hold = lock.withLock { () -> Bool in
            guard fingerprint == witness.acceptedTask else {
                witness.otherChecks += 1
                return false
            }
            witness.matchingChecks += 1
            guard witness.claims == 0, !witness.released else { return false }
            witness.claims += 1
            return true
        }
        if hold { entered.fulfill(); await gate.wait() }
    }

    func recordHistoryTask() {
        guard let fingerprint = Self.currentFingerprint() else { return }
        let accepted = lock.withLock {
            witness.historyTasks.append(fingerprint)
            return witness.acceptedTask
        }
        XCTAssertNotNil(accepted)
        XCTAssertNotEqual(fingerprint, accepted, "A history/perform fingerprint collision invalidates the fixture")
    }

    func recordHistoryFailureWhileHeld() {
        let held = lock.withLock {
            witness.historyFailureWhileHeld = witness.isHolding
            return witness.historyFailureWhileHeld
        }
        XCTAssertTrue(held, "History must fail while perform currentness is still held")
    }

    func recordTaskBody(_ role: NativeCodexWorkspaceTaskRole) {
        guard role == .perform || role == .worker(1),
              let fingerprint = Self.currentFingerprint() else { return }
        let observed = lock.withLock { () -> (Int?, Bool) in
            if role == .perform { witness.performTasks.append(fingerprint) }
            else {
                witness.workerTasks.append(fingerprint)
                witness.workerBodyWhileHeld = witness.isHolding
            }
            return (witness.acceptedTask, witness.workerBodyWhileHeld)
        }
        XCTAssertNotNil(observed.0)
        if role == .perform {
            XCTAssertEqual(fingerprint, observed.0, "onAccepted and the perform body must belong to the same task")
        } else {
            XCTAssertNotEqual(fingerprint, observed.0, "A worker/perform fingerprint collision invalidates the fixture")
            XCTAssertTrue(observed.1, "The failed worker must finish its body before currentness is released")
        }
    }

    func assertCompleteWitness() {
        let value = lock.withLock { witness }
        XCTAssertEqual(value.arms, 1)
        XCTAssertEqual(value.claims, 1)
        XCTAssertEqual(value.matchingChecks, 1)
        XCTAssertEqual(value.otherChecks, 2)
        XCTAssertEqual(value.historyTasks.count, 1)
        XCTAssertEqual(value.workerTasks.count, 1)
        XCTAssertEqual(value.performTasks.count, 1)
        XCTAssertTrue(value.historyFailureWhileHeld)
        XCTAssertTrue(value.workerBodyWhileHeld)
        XCTAssertTrue(value.released)
    }

    func release() async {
        lock.withLock { witness.released = true }
        await gate.release()
    }
}

private final class WorkspaceClientBoolProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool?
    var didReturn: Bool { lock.withLock { value != nil } }
    func record(_ value: Bool) { lock.withLock { self.value = value } }
}

private final class WorkspaceClientCompletionHold: @unchecked Sendable {
    private let lock = NSLock()
    private var holding = true
    var isHolding: Bool { lock.withLock { holding } }
    func release() { lock.withLock { holding = false } }
}

private final class WorkspaceClientCountProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func record() { lock.withLock { value += 1 } }
}

private final class WorkspaceClientTextProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var value = ""
    var text: String { lock.withLock { value } }
    func append(_ text: String) { lock.withLock { value += text } }
}

private struct WorkspaceClientTaskHarness: Sendable {
    let client: NativeCodexWorkspaceClient
    let fence: NativeWorkspacePublicationFence
    let grantID: String
    let accepted: WorkspaceClientCountProbe
    let deltas: WorkspaceClientTextProbe
    let nativeCalls: WorkspaceClientCountProbe

    init(fixture: WorkspaceClientTaskFixture, gate: WorkspaceClientTaskRoleGate,
         currentHold: WorkspaceClientArmedCurrentHold? = nil,
         historyBeginHold: WorkspaceClientAsyncHold? = nil) throws {
        let accepted = WorkspaceClientCountProbe()
        let deltas = WorkspaceClientTextProbe()
        let nativeCalls = WorkspaceClientCountProbe()
        self.accepted = accepted
        self.deltas = deltas
        self.nativeCalls = nativeCalls
        let host = try NativeAgentWorkspaceHost(rootURL: fixture.project)
        let configuration = try NativeWorkspaceConfiguration(
            grantID: host.grantID, tools: ["readFile"], projectName: "workspace client task fixture"
        )
        grantID = configuration.grantId
        let baseWorkspace = try NativeWorkspaceRunBinding(configuration: configuration) { call, _ in
            nativeCalls.record()
            return await host.execute(call)
        }
        let workspace: NativeWorkspaceRunBinding
        if let historyBeginHold {
            workspace = baseWorkspace.withChatHistoryBridge(.init(begin: { _ in
                currentHold?.recordHistoryTask()
                await historyBeginHold.wait()
                currentHold?.recordHistoryFailureWhileHeld()
                throw NativeChatToolHistoryCapture.storageFailure
            }, commit: { _, _, _ in XCTFail("History commit after failed begin") },
               resolve: { _, _ in XCTFail("History delivery after failed begin") }))
        } else { workspace = baseWorkspace }
        fence = workspace.publicationFence
        let binding = NativeSubscriptionRunBinding(
            requestID: UUID().uuidString.lowercased(),
            subscriptionConnectionID: UUID().uuidString.lowercased(), workspace: workspace,
            isCurrent: {
                await currentHold?.waitIfArmed()
                return workspace.publicationFence.authorize(grantID: configuration.grantId)
            }
        )
        client = try .accountOwned(
            binding: binding, onAccepted: { accepted.record(); currentHold?.arm() }, onDelta: { deltas.append($0) },
            taskDidReturnBody: {
                currentHold?.recordTaskBody($0)
                await gate.holdIfTarget($0)
            }
        )
    }
}

private final class WorkspaceClientTaskFixture: @unchecked Sendable {
    enum Mode: String {
        case normal, tool, preackTool, invalidTool, preackInvalidTool
        case unknownNotification, foreignNotification, criticalNotification, categorizedError, uncategorizedError
    }
    let directory: URL
    let project: URL
    let launch: NativeCodexAccountLaunch

    init(mode: Mode) throws {
        directory = URL(
            fileURLWithPath: "/private/tmp/fusion-codex-workspace-task-\(UUID())", isDirectory: true
        )
        project = directory.appendingPathComponent("project")
        try FileManager.default.createDirectory(
            at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        try Data("fixture contents\n".utf8).write(to: project.appendingPathComponent("fixture.txt"))
        let script = directory.appendingPathComponent("app_server.py")
        try Self.source.write(to: script, atomically: true, encoding: .utf8)
        let lockURL = directory.appendingPathComponent("state.lock")
        let descriptor = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0, flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            if descriptor >= 0 { Darwin.close(descriptor) }
            throw NativeCodexTransportError.launchFailed
        }
        let profile = "(version 1)\n(allow default)\n(deny network*)"
        launch = NativeCodexAccountLaunch(
            arguments: ["-p", profile, "/usr/bin/python3", script.path, mode.rawValue],
            directory: directory,
            environment: [
                "HOME": directory.path, "TMPDIR": directory.path,
                "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8",
            ],
            lease: NativeCodexStateLease(descriptor)
        )
    }

    func waitForMarker(_ name: String) async throws -> String {
        let file = directory.appendingPathComponent(name)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            if let value = try? String(contentsOf: file, encoding: .utf8), !value.isEmpty { return value }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw NativeCodexTransportError.timedOut
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    private static let source = #"""
import json,os,signal,sys

mode=sys.argv[1]
thread='thread-1';turn='turn-1'
capture=mode in ('normal','tool','preackTool')

def atomic(name,value):
 path=os.path.join(os.getcwd(),name);temporary=path+'.tmp'
 with open(temporary,'x') as receipt:
  receipt.write(str(value));receipt.flush();os.fsync(receipt.fileno())
 os.replace(temporary,path)

def emit(value):
 sys.stdout.write(json.dumps(value,separators=(',',':'))+'\n');sys.stdout.flush()

def batch(values):
 sys.stdout.write('\n'.join(json.dumps(value,separators=(',',':')) for value in values)+'\n');sys.stdout.flush()

def note(method,params):return {'method':method,'params':params}

signal.pthread_sigmask(signal.SIG_UNBLOCK,{signal.SIGTERM})
def terminate(signum,frame):
 if not os.path.exists('term'):atomic('term',1)
 sys.exit(0)
signal.signal(signal.SIGTERM,terminate);signal.alarm(30)

for line in sys.stdin:
 request=json.loads(line);method=request.get('method');identifier=request.get('id')
 if method=='initialized':continue
 if method=='initialize':
  emit({'id':identifier,'result':{'codexHome':'/fixture','platformFamily':'unix','platformOs':'macos','userAgent':'fixture'}})
 elif method=='thread/start':
  if capture:atomic('thread-params',json.dumps(request['params']))
  emit({'id':identifier,'result':{'thread':{'id':thread,'ephemeral':True},'model':'fixture-model','approvalPolicy':'never','runtimeWorkspaceRoots':[],'sandbox':{'type':'readOnly','networkAccess':False}}})
  emit(note('thread/started',{'thread':{'id':thread}}))
 elif method=='turn/start':
  if capture:atomic('turn-params',json.dumps(request['params']))
  if mode in ('preackTool','preackInvalidTool'):
   params={'threadId':thread,'turnId':turn}
   item={'type':'dynamicToolCall','id':'call-1','tool':('fusion_notOffered' if mode in ('invalidTool','preackInvalidTool') else 'fusion_readFile'),'namespace':'fusion','arguments':{'path':'fixture.txt'},'status':'inProgress','contentItems':None,'success':None}
   batch([note('turn/started',dict(params,turn={'id':turn,'status':'inProgress'})),note('item/started',dict(params,item=item)),{'id':900,'method':'item/tool/call','params':dict(params,callId='call-1',tool=('fusion_notOffered' if mode in ('invalidTool','preackInvalidTool') else 'fusion_readFile'),namespace='fusion',arguments={'path':'fixture.txt'})}])
  emit({'id':identifier,'result':{'turn':{'id':turn,'status':'inProgress'}}})
  params={'threadId':thread,'turnId':turn}
  if mode in ('tool','invalidTool'):
   item={'type':'dynamicToolCall','id':'call-1','tool':('fusion_notOffered' if mode in ('invalidTool','preackInvalidTool') else 'fusion_readFile'),'namespace':'fusion','arguments':{'path':'fixture.txt'},'status':'inProgress','contentItems':None,'success':None}
   batch([note('turn/started',dict(params,turn={'id':turn,'status':'inProgress'})),note('item/started',dict(params,item=item)),{'id':900,'method':'item/tool/call','params':dict(params,callId='call-1',tool=('fusion_notOffered' if mode in ('invalidTool','preackInvalidTool') else 'fusion_readFile'),namespace='fusion',arguments={'path':'fixture.txt'})}])
  elif mode not in ('preackTool','preackInvalidTool'):
   start=note('turn/started',dict(params,turn={'id':turn,'status':'inProgress'}))
   failure={'message':'fixture-private-message','additionalDetails':'fixture-private-details'}
   if mode=='categorizedError':
    batch([start,note('error',dict(params,error=dict(failure,codexErrorInfo='badRequest'),willRetry=False))])
    continue
   if mode=='uncategorizedError':
    batch([start,note('turn/completed',dict(params,turn={'id':turn,'status':'failed','itemsView':'summary','items':[],'error':failure}))])
    continue
   item={'type':'agentMessage','id':'message-1','text':'workspace reply'}
   notifications=[start,note('item/started',dict(params,item={'type':'agentMessage','id':item['id'],'text':''}))]
   if mode=='unknownNotification':
    notifications.append(note('turn/diff/updated',dict(params,diff='fixture-private-diff')))
   if mode=='foreignNotification':
    notifications.append(note('turn/diff/updated',dict(params,turnId='foreign-turn',diff='fixture-private-diff')))
   if mode=='criticalNotification':
    notifications.append(note('item/commandExecution/outputDelta',dict(params,itemId='unknown-command',delta='fixture-private-delta')))
   batch(notifications+[note('item/agentMessage/delta',dict(params,itemId=item['id'],delta=item['text'])),note('item/completed',dict(params,item=item)),note('turn/completed',dict(params,turn={'id':turn,'status':'completed','itemsView':'summary','items':[item]}))])
   if capture:atomic('final-output',item['text'])
 elif method=='thread/unsubscribe':
  emit({'id':identifier,'result':{'status':'unsubscribed'}})
 elif identifier==900:
  atomic('tool-reply',identifier)
  if mode in ('invalidTool','preackInvalidTool'):
   assert request['result']['success'] is False
   assert request['result']['contentItems']==[{'type':'inputText','text':'Fusion has not admitted this tool call.'}]
   params={'threadId':thread,'turnId':turn}
   tool={'type':'dynamicToolCall','id':'call-1','tool':'fusion_notOffered','namespace':'fusion','arguments':{'path':'fixture.txt'},'status':'failed','success':False,'contentItems':request['result']['contentItems']}
   agent={'type':'agentMessage','id':'answer','text':'different final display metadata'}
   batch([note('item/completed',dict(params,item=tool)),note('item/started',dict(params,item={'type':'agentMessage','id':'answer','text':''})),note('item/agentMessage/delta',dict(params,itemId='answer',delta='answer after refusal')),note('item/completed',dict(params,item=agent)),note('turn/completed',dict(params,turn={'id':turn,'status':'completed','itemsView':'future','items':[agent]})),note('future/afterTerminal',dict(params,metadata='ignored'))])

atomic('eof',1)
os._exit(0)
"""#
}
