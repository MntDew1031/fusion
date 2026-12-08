import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativePreparedPaneLifecycleTests: XCTestCase {
    func testContextProgressStopRetainsUnknownChargeAndSelectionClearsIt() async throws {
        let fixture = try await makeFixture()
        let policy = try NativeRuntimeContextPolicy(resolution: NativeChatContextBudgetPolicy.resolve(
            NativeModelContextCapacity(limit: 32768, provenance: .fallback), purpose: .conversation))
        let progress = try NativeRuntimeContextProgress(phase: .summarizing, coveredCycles: 2, summaryRequests: 1)
        let probe = PreparedPaneRunProbe(events: [.accepted, .contextProgress(progress)],
            cleanupState: .settled, staysOpen: true, contextPolicy: policy)
        let pane = makePane(runtime: PreparedPaneRuntime(probes: [probe]), library: fixture.library, threadID: fixture.thread.id)
        pane.draft = "Continue coding"
        XCTAssertTrue(pane.send())
        try await eventually { pane.contextProgress == progress }
        pane.cancel()
        try await eventually { pane.state == .idle }
        XCTAssertNil(pane.contextProgress)
        let snapshot = try XCTUnwrap(pane.retainedContextAccounting)
        XCTAssertEqual(snapshot.requestID, probe.requestID)
        XCTAssertEqual(snapshot.finalReceipt, .unknown)
        XCTAssertTrue(snapshot.isFrozen)
        XCTAssertEqual(snapshot.charges.count, 1)
        XCTAssertNil(snapshot.charges.first?.reported)
        try await eventually { await fixture.library.drain(threadID: fixture.thread.id) }
        let other = try await fixture.library.createThread()
        pane.select(threadID: other.id)
        XCTAssertNil(pane.retainedContextAccounting)
        XCTAssertNil(pane.contextProgress)
    }

    func testContextReportedZeroSurvivesFailureWithoutInventingOutputUsage() async throws {
        let fixture = try await makeFixture()
        let policy = try NativeRuntimeContextPolicy(resolution: NativeChatContextBudgetPolicy.resolve(
            NativeModelContextCapacity(limit: 32768, provenance: .fallback), purpose: .conversation))
        let receipt = try NativeRuntimeContextSettlement(charges: [
            NativeRuntimeContextCharge(reservedInputTokens: 32768, reservedOutputTokens: 1024,
                reported: NativeRuntimeTokenUsage(inputTokens: 0))
        ], cleanupConfirmed: true)
        // No terminal answer: the actual pane must persist failure, while the
        // prepared handle still reports usage known before that failure.
        let probe = PreparedPaneRunProbe(events: [.accepted, .contextSettled(receipt)],
            cleanupState: .settled, contextPolicy: policy)
        let pane = makePane(runtime: PreparedPaneRuntime(probes: [probe]), library: fixture.library, threadID: fixture.thread.id)
        pane.draft = "Continue"
        XCTAssertTrue(pane.send())
        try await eventually { pane.state == .failed }
        XCTAssertNil(pane.contextAccounting)
        let snapshot = try XCTUnwrap(pane.retainedContextAccounting)
        XCTAssertEqual(snapshot.finalReceipt, .confirmed)
        XCTAssertEqual(snapshot.charges.first?.reported?.inputTokens, 0)
        XCTAssertNil(snapshot.charges.first?.reported?.outputTokens)
        XCTAssertNil(snapshot.charges.first?.reported?.totalTokens)
        try await eventually { await fixture.library.drain(threadID: fixture.thread.id) }
        // No second probe exists: admission of a new attempt fails while the
        // pane stays .failed. Old usage must not be attributed to this attempt.
        pane.draft = "A new attempt"
        XCTAssertFalse(pane.send())
        XCTAssertEqual(pane.state, .failed)
        XCTAssertNil(pane.retainedContextAccounting)
        XCTAssertEqual(snapshot.charges.first?.reported?.inputTokens, 0)
    }

    func testCompletedPaneReadsReceiptFromHandleWhenTelemetryWasNotDelivered() async throws {
        let fixture = try await makeFixture()
        let policy = try NativeRuntimeContextPolicy(resolution: NativeChatContextBudgetPolicy.resolve(
            NativeModelContextCapacity(limit: 32768, provenance: .fallback), purpose: .conversation))
        let receipt = try NativeRuntimeContextSettlement(charges: [], cleanupConfirmed: true)
        let probe = PreparedPaneRunProbe(events: [.accepted, .contextSettled(receipt),
            .completed(text: "Finished", finishReason: "stop", usage: nil)],
            cleanupState: .settled, contextPolicy: policy, omitContextEvents: true)
        let pane = makePane(runtime: PreparedPaneRuntime(probes: [probe]), library: fixture.library, threadID: fixture.thread.id)
        pane.draft = "Continue"
        XCTAssertTrue(pane.send())
        try await eventually { pane.state == .idle }
        XCTAssertEqual(pane.retainedContextAccounting?.finalReceipt, .confirmed)
        XCTAssertEqual(pane.retainedContextAccounting?.requestID, probe.requestID)
        XCTAssertNil(pane.contextProgress)
        try await eventually { await fixture.library.drain(threadID: fixture.thread.id) }
        pane.draft = "New request cannot prepare"
        XCTAssertFalse(pane.send())
        XCTAssertEqual(pane.state, .failed)
        XCTAssertNil(pane.retainedContextAccounting)
    }

    func testNormalCompletionPersistsBeforePendingCleanupSettles() async throws {
        let fixture = try await makeFixture()
        let probe = PreparedPaneRunProbe(
            events: [.accepted, .completed(text: "prepared answer", finishReason: "stop", usage: nil)],
            cleanupState: .pending
        )
        let runtime = PreparedPaneRuntime(probes: [probe])
        let pane = makePane(runtime: runtime, library: fixture.library, threadID: fixture.thread.id)

        pane.draft = "Question"
        XCTAssertTrue(pane.send())
        await fulfillment(of: [probe.started], timeout: 3)
        try await eventually { pane.state == .idle }

        XCTAssertEqual(fixture.library.thread(id: fixture.thread.id)?.executions.map(\.status), [.complete])
        XCTAssertEqual(fixture.library.thread(id: fixture.thread.id)?.messages.map(\.content), ["Question", "prepared answer"])
        XCTAssertEqual(pane.runtimeCleanupMessage,
                       NativeChatLibraryServiceError.runtimeCleanupPending.localizedDescription)
        pane.draft = "Next"
        XCTAssertFalse(pane.canSend)
        XCTAssertEqual(runtime.legacyEventCount, 0)
        XCTAssertEqual(runtime.legacyCancelCount, 0)
        XCTAssertEqual(probe.acknowledgmentCount, 0)

        probe.setCleanupState(.settled)
        try await eventually { await fixture.library.drain(threadID: fixture.thread.id) }
        XCTAssertNil(pane.runtimeCleanupMessage)
        XCTAssertTrue(pane.canSend)
        XCTAssertEqual(probe.acknowledgmentCount, 1)
    }

    func testStopUsesPreparedCancellationAndBecomesIdleBeforeNativeCleanupSettles() async throws {
        let fixture = try await makeFixture()
        let probe = PreparedPaneRunProbe(events: [.accepted], cleanupState: .pending, staysOpen: true)
        let runtime = PreparedPaneRuntime(probes: [probe])
        let pane = makePane(runtime: runtime, library: fixture.library, threadID: fixture.thread.id)

        pane.draft = "Stop this"
        XCTAssertTrue(pane.send())
        await fulfillment(of: [probe.started], timeout: 3)
        try await eventually { pane.state == .running(requestID: probe.requestID) }

        pane.cancel()
        XCTAssertEqual(pane.state, .cancelling(requestID: probe.requestID))
        XCTAssertEqual(probe.cancellationCount, 1)
        XCTAssertEqual(runtime.legacyCancelCount, 0)
        try await eventually { pane.state == .idle }

        pane.draft = "Blocked by cleanup"
        XCTAssertFalse(pane.isRunning)
        XCTAssertFalse(pane.canSend)
        XCTAssertEqual(pane.runtimeCleanupMessage,
                       NativeChatLibraryServiceError.runtimeCleanupPending.localizedDescription)
        XCTAssertEqual(fixture.library.thread(id: fixture.thread.id)?.executions.map(\.status), [.cancelled])
        XCTAssertEqual(runtime.legacyEventCount, 0)

        probe.setCleanupState(.settled)
        try await eventually { await fixture.library.drain(threadID: fixture.thread.id) }
        XCTAssertTrue(pane.canSend)
    }

    func testStopDuringHeldBeginExecutionSealsPreparedHandleBeforeEventsStart() async throws {
        let storage = PreparedPaneStorage()
        addTeardownBlock { await storage.release() }
        let fixture = try await makeFixture(storage: storage)
        let held = expectation(description: "begin execution storage entered")
        await storage.holdNext(.beginExecution) { held.fulfill() }
        let probe = PreparedPaneRunProbe(events: [.accepted], cleanupState: .settled)
        let runtime = PreparedPaneRuntime(probes: [probe])
        let pane = makePane(runtime: runtime, library: fixture.library, threadID: fixture.thread.id)

        pane.draft = "Cancel before activation"
        XCTAssertTrue(pane.send())
        await fulfillment(of: [runtime.prepared], timeout: 3)
        await fulfillment(of: [held], timeout: 3)
        XCTAssertEqual(probe.startCount, 0)

        pane.cancel()
        XCTAssertEqual(pane.state, .cancelling(requestID: probe.requestID))
        XCTAssertEqual(probe.cancellationCount, 1)
        XCTAssertEqual(runtime.legacyCancelCount, 0)
        XCTAssertEqual(probe.startCount, 0)

        await storage.release()
        try await eventually { pane.state == .idle }
        XCTAssertEqual(probe.startCount, 0)
        XCTAssertEqual(fixture.library.thread(id: fixture.thread.id)?.executions.map(\.status), [.cancelled])
        try await eventually { await fixture.library.drain(threadID: fixture.thread.id) }
    }

    func testStopDuringUncommittedPreparedBeginRetainsInertPromptUntilHeldCleanupSettles() async throws {
        let (fixture, storage, probe, pane) = try await stopUncommittedPreparedBegin(prompt: "Never committed")
        addTeardownBlock { await storage.release() }

        // Raw input remains visible while the exact prepared owner still
        // prevents another Send; watcher passes must not grant replay.
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(pane.draft, "Never committed")
        XCTAssertFalse(pane.canSend)
        XCTAssertEqual(fixture.library.runtimeCleanupState(threadID: fixture.thread.id), .pending)
        XCTAssertFalse(fixture.library.canStartRun(threadID: fixture.thread.id))

        probe.setCleanupState(.settled)
        try await eventually { fixture.library.canStartRun(threadID: fixture.thread.id) }
        XCTAssertEqual(pane.draft, "Never committed", "A definitely uncommitted prompt was lost after cleanup settled")
        XCTAssertTrue(fixture.library.canStartRun(threadID: fixture.thread.id))
        XCTAssertEqual(probe.acknowledgmentCount, 1)
        XCTAssertEqual(probe.startCount, 0)
        let durable = try XCTUnwrap(fixture.library.thread(id: fixture.thread.id))
        XCTAssertTrue(durable.messages.isEmpty)
        XCTAssertTrue(durable.executions.isEmpty)
    }

    func testHeldPreparedCleanupNeverOverwritesDraftTypedAfterStop() async throws {
        let (fixture, storage, probe, pane) = try await stopUncommittedPreparedBegin(prompt: "Original prompt")
        addTeardownBlock { await storage.release() }

        pane.draft = "Typed while cleanup is pending"
        probe.setCleanupState(.settled)
        try await eventually { fixture.library.canStartRun(threadID: fixture.thread.id) }
        await Task.yield()

        XCTAssertEqual(pane.draft, "Typed while cleanup is pending")
        XCTAssertEqual(fixture.library.thread(id: fixture.thread.id)?.messages.isEmpty, true)
    }

    func testHeldPreparedCleanupNeverRestoresPromptIntoChangedSelection() async throws {
        let (fixture, storage, probe, pane) = try await stopUncommittedPreparedBegin(prompt: "First thread only")
        addTeardownBlock { await storage.release() }
        let other = try await fixture.library.createThread()

        pane.select(threadID: other.id)
        probe.setCleanupState(.settled)
        try await eventually { fixture.library.canStartRun(threadID: fixture.thread.id) }
        await Task.yield()
        XCTAssertEqual(pane.selectedThreadID, other.id)
        XCTAssertEqual(pane.draft, "")

        // Returning is a new selection; the released owner's prompt stays gone.
        pane.select(threadID: fixture.thread.id)
        await Task.yield()
        XCTAssertEqual(pane.draft, "")
        XCTAssertEqual(fixture.library.thread(id: fixture.thread.id)?.messages.isEmpty, true)
    }

    func testHeldPreparedCleanupNeverRestoresCommittedPrompt() async throws {
        let storage = PreparedPaneStorage()
        addTeardownBlock { await storage.release() }
        let fixture = try await makeFixture(storage: storage)
        let held = expectation(description: "begin execution storage entered")
        await storage.holdNext(.beginExecution) { held.fulfill() }
        let probe = PreparedPaneRunProbe(events: [.accepted], cleanupState: .pending)
        let runtime = PreparedPaneRuntime(probes: [probe])
        let pane = makePane(runtime: runtime, library: fixture.library, threadID: fixture.thread.id)

        pane.draft = "Committed before cleanup"
        XCTAssertTrue(pane.send())
        await fulfillment(of: [runtime.prepared], timeout: 3)
        await fulfillment(of: [held], timeout: 3)
        pane.cancel()
        await storage.release()
        try await eventually { pane.state == .idle }

        probe.setCleanupState(.settled)
        try await eventually { fixture.library.canStartRun(threadID: fixture.thread.id) }
        await Task.yield()
        XCTAssertEqual(pane.draft, "")
        let durable = try XCTUnwrap(fixture.library.thread(id: fixture.thread.id))
        XCTAssertEqual(durable.messages.map(\.content), ["Committed before cleanup"])
        XCTAssertEqual(durable.executions.map(\.status), [.cancelled])
        XCTAssertEqual(probe.startCount, 0)
    }

    func testRetryStopWhileStartExecutionIsHeldNeverStartsPreparedEvents() async throws {
        let storage = PreparedPaneStorage()
        addTeardownBlock { await storage.release() }
        let fixture = try await makeFixture(storage: storage)
        try await seedCompletedTurn(in: fixture.library, threadID: fixture.thread.id)
        let probe = PreparedPaneRunProbe(events: [.accepted], cleanupState: .pending)
        let runtime = PreparedPaneRuntime(probes: [probe])
        let pane = makePane(runtime: runtime, library: fixture.library, threadID: fixture.thread.id)
        let held = expectation(description: "branch start execution storage entered")
        await storage.holdNext(.startExecution) { held.fulfill() }

        let confirmation = try XCTUnwrap(pane.makeRetryConfirmation())
        XCTAssertTrue(pane.confirmBranch(confirmation))
        await fulfillment(of: [runtime.prepared], timeout: 3)
        await fulfillment(of: [held], timeout: 3)
        XCTAssertEqual(probe.startCount, 0)

        pane.cancel()
        XCTAssertEqual(pane.state, .cancelling(requestID: probe.requestID))
        XCTAssertEqual(probe.cancellationCount, 1)
        XCTAssertEqual(runtime.legacyCancelCount, 0)
        await storage.release()
        try await eventually { pane.state == .idle }

        XCTAssertEqual(probe.startCount, 0)
        let branchID = try XCTUnwrap(pane.selectedThreadID)
        XCTAssertNotEqual(branchID, fixture.thread.id)
        XCTAssertEqual(fixture.library.thread(id: branchID)?.executions.map(\.status), [.cancelled])
        pane.draft = "Wait for native cleanup"
        XCTAssertFalse(pane.canSend)
        XCTAssertEqual(pane.runtimeCleanupMessage,
                       NativeChatLibraryServiceError.runtimeCleanupPending.localizedDescription)

        probe.setCleanupState(.settled)
        try await eventually { await fixture.library.drain(threadID: branchID) }
        XCTAssertTrue(pane.canSend)
    }

    func testPreparedAdmissionFailureNeverFallsBackToLegacyEvents() async throws {
        let fixture = try await makeFixture()
        let probe = PreparedPaneRunProbe(events: [.accepted], cleanupState: .settled)
        let runtime = PreparedPaneRuntime(probes: [probe], prepareError: .launchFailed)
        let pane = makePane(runtime: runtime, library: fixture.library, threadID: fixture.thread.id)

        pane.draft = "Do not fall back"
        XCTAssertFalse(pane.send())

        XCTAssertEqual(pane.state, .failed)
        XCTAssertEqual(pane.draft, "Do not fall back")
        XCTAssertEqual(runtime.prepareCount, 1)
        XCTAssertEqual(runtime.legacyEventCount, 0)
        XCTAssertEqual(runtime.legacyCancelCount, 0)
        XCTAssertEqual(probe.startCount, 0)
        XCTAssertTrue(fixture.library.canStartRun(threadID: fixture.thread.id))
        XCTAssertTrue(fixture.library.thread(id: fixture.thread.id)?.messages.isEmpty == true)
        XCTAssertTrue(fixture.library.thread(id: fixture.thread.id)?.executions.isEmpty == true)
    }

    func testPolicyRequestRefusesLegacyFallbackBeforeDurableMutation() async throws {
        let fixture = try await makeFixture()
        let runtime = PreparedPaneRuntime(probes: [], supportsPreparedRuns: false,
                                          legacyEvents: [.accepted, .completed(
                                            text: "must not run", finishReason: "stop", usage: nil)])
        let pane = makePane(runtime: runtime, library: fixture.library, threadID: fixture.thread.id)

        pane.draft = "Keep this draft"
        XCTAssertFalse(pane.send())

        XCTAssertEqual(pane.state, .failed)
        XCTAssertEqual(pane.draft, "Keep this draft")
        XCTAssertEqual(pane.errorMessage, NativeRuntimeError.unsupportedContextPolicy.localizedDescription)
        XCTAssertEqual(runtime.prepareCount, 0)
        XCTAssertEqual(runtime.legacyEventCount, 0)
        XCTAssertEqual(runtime.legacyCancelCount, 0)
        XCTAssertTrue(fixture.library.canStartRun(threadID: fixture.thread.id))
        XCTAssertTrue(fixture.library.thread(id: fixture.thread.id)?.messages.isEmpty == true)
        XCTAssertTrue(fixture.library.thread(id: fixture.thread.id)?.executions.isEmpty == true)
    }

    func testPolicyRequestRefusesRetryBeforeBranchMutation() async throws {
        let fixture = try await makeFixture()
        try await seedCompletedTurn(in: fixture.library, threadID: fixture.thread.id)
        let runtime = PreparedPaneRuntime(probes: [], supportsPreparedRuns: false)
        let pane = makePane(runtime: runtime, library: fixture.library, threadID: fixture.thread.id)
        let original = try XCTUnwrap(fixture.library.thread(id: fixture.thread.id))

        let confirmation = try XCTUnwrap(pane.makeRetryConfirmation())
        XCTAssertFalse(pane.confirmBranch(confirmation))

        XCTAssertEqual(pane.state, .failed)
        XCTAssertEqual(pane.errorMessage, NativeRuntimeError.unsupportedContextPolicy.localizedDescription)
        XCTAssertEqual(pane.selectedThreadID, fixture.thread.id)
        XCTAssertEqual(fixture.library.recentThreads.map(\.id), [fixture.thread.id])
        XCTAssertEqual(fixture.library.thread(id: fixture.thread.id), original)
        XCTAssertEqual(runtime.prepareCount, 0)
        XCTAssertEqual(runtime.legacyEventCount, 0)
        XCTAssertEqual(runtime.legacyCancelCount, 0)
    }

    func testPolicyRequestRefusesEditedBranchBeforeMutation() async throws {
        let fixture = try await makeFixture()
        try await seedCompletedTurn(in: fixture.library, threadID: fixture.thread.id)
        let runtime = PreparedPaneRuntime(probes: [], supportsPreparedRuns: false)
        let pane = makePane(runtime: runtime, library: fixture.library, threadID: fixture.thread.id)
        let original = try XCTUnwrap(fixture.library.thread(id: fixture.thread.id))
        let userMessageID = try XCTUnwrap(original.messages.first(where: { $0.role == .user })?.id)

        let confirmation = try XCTUnwrap(pane.makeEditConfirmation(messageID: userMessageID))
        XCTAssertFalse(pane.confirmBranch(confirmation, editedPrompt: "Edited question"))

        XCTAssertEqual(pane.state, .failed)
        XCTAssertEqual(pane.errorMessage, NativeRuntimeError.unsupportedContextPolicy.localizedDescription)
        XCTAssertEqual(pane.selectedThreadID, fixture.thread.id)
        XCTAssertEqual(fixture.library.recentThreads.map(\.id), [fixture.thread.id])
        XCTAssertEqual(fixture.library.thread(id: fixture.thread.id), original)
        XCTAssertEqual(runtime.prepareCount, 0)
        XCTAssertEqual(runtime.legacyEventCount, 0)
        XCTAssertEqual(runtime.legacyCancelCount, 0)
    }

    func testTerminalStorageFailureRemainsFailedInsteadOfCleanupStatus() async throws {
        let storage = PreparedPaneStorage()
        let fixture = try await makeFixture(storage: storage)
        addTeardownBlock {
            await storage.clearFailure()
            _ = await fixture.library.drain(threadID: fixture.thread.id)
        }
        await storage.failEvery(.terminalExecution)
        let probe = PreparedPaneRunProbe(events: [.accepted], cleanupState: .settled, staysOpen: true)
        let runtime = PreparedPaneRuntime(probes: [probe])
        let pane = makePane(runtime: runtime, library: fixture.library, threadID: fixture.thread.id)

        pane.draft = "Terminal save must fail visibly"
        XCTAssertTrue(pane.send())
        await fulfillment(of: [probe.started], timeout: 3)
        pane.cancel()
        try await eventually { pane.state == .failed }

        XCTAssertEqual(
            pane.errorMessage,
            NativeChatLibraryServiceError.terminalPersistenceFailed.localizedDescription
        )
        XCTAssertNil(pane.runtimeCleanupMessage)
        XCTAssertEqual(probe.cancellationCount, 1)
        XCTAssertEqual(runtime.legacyCancelCount, 0)
        XCTAssertEqual(fixture.library.thread(id: fixture.thread.id)?.executions.map(\.status), [.running])
    }

    func testSelectionAndRetireDoNotJoinPreparedCleanup() async throws {
        let fixture = try await makeFixture()
        let second = try await fixture.library.createThread()
        let probe = PreparedPaneRunProbe(events: [.accepted], cleanupState: .pending, staysOpen: true)
        let runtime = PreparedPaneRuntime(probes: [probe])
        let pane = makePane(runtime: runtime, library: fixture.library, threadID: fixture.thread.id)

        pane.draft = "Move away"
        XCTAssertTrue(pane.send())
        await fulfillment(of: [probe.started], timeout: 3)
        pane.select(threadID: second.id)

        XCTAssertEqual(pane.selectedThreadID, second.id)
        XCTAssertEqual(pane.state, .idle)
        XCTAssertEqual(probe.cancellationCount, 1)
        XCTAssertEqual(runtime.legacyCancelCount, 0)

        let retired = expectation(description: "prepared pane retired without joining native cleanup")
        let retirement = pane.retire()
        Task { await retirement.value; retired.fulfill() }
        await fulfillment(of: [retired], timeout: 3)
        XCTAssertEqual(pane.state, .closed)
        XCTAssertEqual(fixture.library.runtimeCleanupState(threadID: fixture.thread.id), .pending)

        probe.setCleanupState(.settled)
        try await eventually { await fixture.library.drain(threadID: fixture.thread.id) }
    }

    func testUnknownCleanupHasDedicatedIdleClassificationWithoutWriteRecovery() async throws {
        let fixture = try await makeFixture()
        let probe = PreparedPaneRunProbe(events: [.accepted], cleanupState: .ownershipUnknown, staysOpen: true)
        let runtime = PreparedPaneRuntime(probes: [probe])
        let pane = makePane(runtime: runtime, library: fixture.library, threadID: fixture.thread.id)

        pane.draft = "Unknown cleanup"
        XCTAssertTrue(pane.send())
        await fulfillment(of: [probe.started], timeout: 3)
        pane.cancel()
        try await eventually { pane.state == .idle }
        pane.draft = "Still blocked"

        XCTAssertEqual(pane.runtimeCleanupMessage,
                       NativeChatLibraryServiceError.runtimeCleanupUnknown.localizedDescription)
        XCTAssertFalse(pane.canSend)
        XCTAssertFalse(pane.isRunning)
        XCTAssertFalse(fixture.library.isWriteRecoveryRequired)
        XCTAssertEqual(fixture.library.runtimeCleanupState(threadID: fixture.thread.id), .ownershipUnknown)
        XCTAssertEqual(runtime.legacyCancelCount, 0)
    }

    func testPaneWithoutLibraryUsesPreparedOwnershipForLocalPolicy() async throws {
        let probe = PreparedPaneRunProbe(
            events: [.accepted, .completed(text: "prepared answer", finishReason: "stop", usage: nil)],
            cleanupState: .settled
        )
        let runtime = PreparedPaneRuntime(probes: [probe])
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault
        )

        pane.draft = "Prepared prompt"
        XCTAssertTrue(pane.send())
        try await eventually { pane.state == .idle }

        XCTAssertEqual(runtime.prepareCount, 1)
        XCTAssertEqual(runtime.legacyEventCount, 0)
        XCTAssertEqual(probe.startCount, 1)
        XCTAssertEqual(pane.messages.map(\.content), ["Prepared prompt", "prepared answer"])
    }

    func testStandaloneStopReturnsIdleButBlocksTheNextSendUntilCleanupSettles() async throws {
        let probe = PreparedPaneRunProbe(
            events: [.accepted], cleanupState: .pending, staysOpen: true
        )
        let runtime = PreparedPaneRuntime(probes: [probe])
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault
        )

        pane.draft = "Stop this prepared run"
        XCTAssertTrue(pane.send())
        await fulfillment(of: [probe.started], timeout: 3)
        pane.cancel()
        XCTAssertEqual(pane.state, .idle)
        pane.draft = "Do not overlap cleanup"

        XCTAssertEqual(probe.cancellationCount, 1)
        XCTAssertEqual(runtime.legacyCancelCount, 0)
        XCTAssertEqual(
            pane.runtimeCleanupMessage,
            NativeChatLibraryServiceError.runtimeCleanupPending.localizedDescription
        )
        XCTAssertFalse(pane.canSend)
        XCTAssertEqual(probe.acknowledgmentCount, 0)

        probe.setCleanupState(.settled)
        try await eventually { probe.acknowledgmentCount == 1 && pane.runtimeCleanupMessage == nil }
        XCTAssertTrue(pane.canSend)
    }

    func testStandaloneRetireDoesNotWaitForPendingNativeCleanup() async throws {
        let probe = PreparedPaneRunProbe(
            events: [.accepted], cleanupState: .pending, staysOpen: true
        )
        let runtime = PreparedPaneRuntime(probes: [probe])
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault
        )

        pane.draft = "Close this pane"
        XCTAssertTrue(pane.send())
        await fulfillment(of: [probe.started], timeout: 3)

        let retired = expectation(description: "standalone pane retires without joining native cleanup")
        let retirement = pane.retire()
        Task { await retirement.value; retired.fulfill() }
        await fulfillment(of: [retired], timeout: 3)

        XCTAssertEqual(pane.state, .closed)
        XCTAssertEqual(probe.cancellationCount, 1)
        XCTAssertEqual(probe.acknowledgmentCount, 0)
        XCTAssertEqual(runtime.legacyCancelCount, 0)

        probe.setCleanupState(.settled)
        try await eventually { probe.acknowledgmentCount == 1 }
    }

    func testBindingAnEmptyLibraryRetiresStandalonePresentationAndKeepsCleanupOwned() async throws {
        let probe = PreparedPaneRunProbe(
            events: [.accepted], cleanupState: .pending, staysOpen: true
        )
        let runtime = PreparedPaneRuntime(probes: [probe])
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault
        )
        pane.draft = "Bind while this is running"
        XCTAssertTrue(pane.send())
        await fulfillment(of: [probe.started], timeout: 3)

        let ownerID = LocalProfileID()
        let emptyLibrary = NativeChatLibraryService(
            ownerID: ownerID,
            profile: PreparedPaneProfile(ownerID),
            storage: NativeChatThreadMemoryStorage()
        )
        await emptyLibrary.load()
        pane.bind(library: emptyLibrary)

        XCTAssertEqual(pane.state, .idle)
        XCTAssertNil(pane.selectedThreadID)
        XCTAssertEqual(probe.cancellationCount, 1)
        XCTAssertEqual(probe.acknowledgmentCount, 0)
        XCTAssertEqual(runtime.legacyCancelCount, 0)
        XCTAssertEqual(
            pane.runtimeCleanupMessage,
            NativeChatLibraryServiceError.runtimeCleanupPending.localizedDescription
        )

        probe.setCleanupState(.settled)
        try await eventually { probe.acknowledgmentCount == 1 && pane.runtimeCleanupMessage == nil }
    }

    func testBoundStandalonePendingCleanupBlocksLibraryQuitUntilItSettles() async throws {
        let probe = PreparedPaneRunProbe(
            events: [.accepted], cleanupState: .pending, staysOpen: true
        )
        let runtime = PreparedPaneRuntime(probes: [probe])
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime,
            provider: .developerDefault
        )
        pane.draft = "Own cleanup across binding"
        XCTAssertTrue(pane.send())
        await fulfillment(of: [probe.started], timeout: 3)

        let ownerID = LocalProfileID()
        let library = NativeChatLibraryService(
            ownerID: ownerID,
            profile: PreparedPaneProfile(ownerID),
            storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        pane.bind(library: library)

        let quit = try XCTUnwrap(library.prepareForNativeQuit())
        XCTAssertTrue(quit.freeze())
        let pendingDrain = await quit.drain()
        XCTAssertFalse(pendingDrain)
        XCTAssertEqual(probe.acknowledgmentCount, 0)
        XCTAssertEqual(runtime.legacyCancelCount, 0)

        probe.setCleanupState(.settled)
        try await eventually { probe.acknowledgmentCount == 1 }
        let settledDrain = await quit.drain()
        XCTAssertTrue(settledDrain)
        XCTAssertEqual(probe.acknowledgmentCount, 1)
    }

    func testBoundStandaloneUnknownCleanupMakesLibraryQuitFailClosed() async throws {
        let probe = PreparedPaneRunProbe(
            events: [.accepted], cleanupState: .ownershipUnknown, staysOpen: true
        )
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: PreparedPaneRuntime(probes: [probe]),
            provider: .developerDefault
        )
        pane.draft = "Unknown ownership"
        XCTAssertTrue(pane.send())
        await fulfillment(of: [probe.started], timeout: 3)

        let ownerID = LocalProfileID()
        let library = NativeChatLibraryService(
            ownerID: ownerID,
            profile: PreparedPaneProfile(ownerID),
            storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        pane.bind(library: library)
        try await eventually {
            pane.runtimeCleanupMessage ==
                NativeChatLibraryServiceError.runtimeCleanupUnknown.localizedDescription
        }

        let quit = try XCTUnwrap(library.prepareForNativeQuit())
        XCTAssertTrue(quit.freeze())
        let drained = await quit.drain()
        XCTAssertFalse(drained)
        XCTAssertEqual(probe.acknowledgmentCount, 0)
        XCTAssertFalse(library.isWriteRecoveryRequired)
        XCTAssertEqual(library.state, .shuttingDown)

        probe.setCleanupState(.settled)
        let repeatedDrain = await quit.drain()
        XCTAssertFalse(repeatedDrain)
        XCTAssertEqual(probe.acknowledgmentCount, 0)
        XCTAssertFalse(library.isWriteRecoveryRequired)
    }

    func testFinalAdoptedCleanupThawsCancelledQuitAfterDurableCleanupSettlesFirst() async throws {
        let ownerID = LocalProfileID()
        let library = NativeChatLibraryService(
            ownerID: ownerID,
            profile: PreparedPaneProfile(ownerID),
            storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let thread = try await library.createThread()

        let durableProbe = PreparedPaneRunProbe(
            events: [.accepted], cleanupState: .pending, staysOpen: true
        )
        let durablePane = makePane(
            runtime: PreparedPaneRuntime(probes: [durableProbe]),
            library: library,
            threadID: thread.id
        )
        durablePane.draft = "Durable cleanup first"
        XCTAssertTrue(durablePane.send())
        await fulfillment(of: [durableProbe.started], timeout: 3)

        let standaloneProbe = PreparedPaneRunProbe(
            events: [.accepted], cleanupState: .pending, staysOpen: true
        )
        let standalonePane = NativeChatPaneStore(
            paneID: UUID(), runtime: PreparedPaneRuntime(probes: [standaloneProbe]),
            provider: .developerDefault
        )
        standalonePane.draft = "Adopted cleanup last"
        XCTAssertTrue(standalonePane.send())
        await fulfillment(of: [standaloneProbe.started], timeout: 3)
        standalonePane.bind(library: library)

        let quit = try XCTUnwrap(library.prepareForNativeQuit())
        XCTAssertTrue(quit.freeze())
        quit.cancel()
        let initialThaw = await library.cancelShutdownAndWait()
        XCTAssertFalse(initialThaw)
        XCTAssertEqual(library.state, .shuttingDown)

        durableProbe.setCleanupState(.settled)
        try await eventually { durableProbe.acknowledgmentCount == 1 }
        XCTAssertEqual(library.state, .shuttingDown)
        XCTAssertEqual(standaloneProbe.acknowledgmentCount, 0)

        standaloneProbe.setCleanupState(.settled)
        try await eventually { library.state == .ready }
        XCTAssertEqual(standaloneProbe.acknowledgmentCount, 1)
        XCTAssertFalse(library.isWriteRecoveryRequired)
    }

    /// A prepared durable send whose `beginExecution` is held, then rejected
    /// before any durable write, stopped while its native cleanup is pending.
    /// Returns once the pane is idle and the library still retains the owner.
    private func stopUncommittedPreparedBegin(prompt: String) async throws -> (
        PreparedPaneFixture, PreparedPaneStorage, PreparedPaneRunProbe, NativeChatPaneStore
    ) {
        let storage = PreparedPaneStorage()
        let fixture = try await makeFixture(storage: storage)
        let held = expectation(description: "begin execution storage entered")
        await storage.holdNext(.beginExecution) { held.fulfill() }
        await storage.failEvery(.beginExecution)
        let probe = PreparedPaneRunProbe(events: [.accepted], cleanupState: .pending)
        let runtime = PreparedPaneRuntime(probes: [probe])
        let pane = makePane(runtime: runtime, library: fixture.library, threadID: fixture.thread.id)

        pane.draft = prompt
        XCTAssertTrue(pane.send())
        await fulfillment(of: [runtime.prepared], timeout: 3)
        await fulfillment(of: [held], timeout: 3)
        XCTAssertEqual(Array(pane.draft.utf8), Array(prompt.utf8))
        XCTAssertFalse(pane.canSend)
        XCTAssertEqual(probe.startCount, 0)

        pane.cancel()
        XCTAssertEqual(pane.state, .cancelling(requestID: probe.requestID))
        XCTAssertEqual(probe.cancellationCount, 1)
        XCTAssertEqual(runtime.legacyCancelCount, 0)
        await storage.release()
        try await eventually { pane.state == .idle }
        await storage.clearFailure()
        XCTAssertEqual(Array(pane.draft.utf8), Array(prompt.utf8))
        XCTAssertFalse(pane.canSend)
        XCTAssertEqual(fixture.library.thread(id: fixture.thread.id)?.messages.isEmpty, true)
        XCTAssertFalse(fixture.library.canStartRun(threadID: fixture.thread.id),
                       "Pending prepared cleanup must retain the stopped owner")
        return (fixture, storage, probe, pane)
    }

    private func makeFixture(
        storage: any NativeChatThreadStoring = NativeChatThreadMemoryStorage()
    ) async throws -> PreparedPaneFixture {
        let ownerID = LocalProfileID()
        let library = NativeChatLibraryService(
            ownerID: ownerID,
            profile: PreparedPaneProfile(ownerID),
            storage: storage
        )
        await library.load()
        return PreparedPaneFixture(library: library, thread: try await library.createThread())
    }

    private func makePane(
        runtime: PreparedPaneRuntime,
        library: NativeChatLibraryService,
        threadID: UUID
    ) -> NativeChatPaneStore {
        let pane = NativeChatPaneStore(
            paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library
        )
        pane.select(threadID: threadID)
        return pane
    }

    private func seedCompletedTurn(
        in library: NativeChatLibraryService,
        threadID: UUID
    ) async throws {
        let owner = NativeChatRunOwner(
            paneID: UUID(), threadID: threadID,
            selectionGeneration: 1, requestID: "seed-complete"
        )
        try library.reserveRun(owner)
        _ = try await library.beginExecution(
            prompt: "Question", userMessageID: UUID(), assistantMessageID: UUID(),
            provider: .developerDefault, owner: owner
        )
        _ = try await library.completeExecution(
            text: "Old answer", finishReason: "stop", usage: nil, owner: owner
        )
        library.releaseRun(owner)
    }

    private func eventually(
        timeout: Duration = .seconds(3),
        _ condition: @escaping @MainActor () async -> Bool
    ) async throws {
        let clock = ContinuousClock(), deadline = clock.now.advanced(by: timeout)
        while !(await condition()) {
            guard clock.now < deadline else { throw NativeRuntimeError.timedOut }
            await Task.yield()
        }
    }
}

private struct PreparedPaneFixture {
    let library: NativeChatLibraryService
    let thread: NativeChatThreadRecord
}

private actor PreparedPaneProfile: NativeDeviceProfileProviding {
    let ownerID: LocalProfileID
    private var sequence: UInt64 = 0

    init(_ ownerID: LocalProfileID) { self.ownerID = ownerID }
    func bootstrap() -> LocalProfileID { ownerID }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == self.ownerID else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }
}

private final class PreparedPaneRuntime: NativeChatRuntime, @unchecked Sendable {
    let prepared = XCTestExpectation(description: "prepared pane runtime reserved")
    private let lock = NSLock()
    private var probes: [PreparedPaneRunProbe]
    private let prepareError: NativeRuntimeError?
    private let preparedRunsSupported: Bool
    private let legacyEvents: [NativeRuntimeEvent]
    private var prepares = 0
    private var legacyStarts = 0
    private var legacyCancels = 0

    init(
        probes: [PreparedPaneRunProbe],
        prepareError: NativeRuntimeError? = nil,
        supportsPreparedRuns: Bool = true,
        legacyEvents: [NativeRuntimeEvent] = []
    ) {
        self.probes = probes
        self.prepareError = prepareError
        preparedRunsSupported = supportsPreparedRuns
        self.legacyEvents = legacyEvents
    }

    var prepareCount: Int { lock.withLock { prepares } }
    var legacyEventCount: Int { lock.withLock { legacyStarts } }
    var legacyCancelCount: Int { lock.withLock { legacyCancels } }

    func supportsPreparedRuns(for request: NativeRuntimeGenerateRequest) -> Bool {
        preparedRunsSupported
    }

    func prepareRun(
        for request: NativeRuntimeGenerateRequest,
        toolHandler: NativeWorkspaceToolHandler?,
        subscriptionBinding: NativeSubscriptionRunBinding?,
        workspaceBinding: NativeWorkspaceRunBinding?
    ) throws -> NativePreparedRuntimeRun {
        let probe = try lock.withLock { () throws -> PreparedPaneRunProbe in
            prepares += 1
            if let prepareError { throw prepareError }
            guard !probes.isEmpty else { throw NativeRuntimeError.busy }
            return probes.removeFirst()
        }
        probe.capture(requestID: request.requestID)
        prepared.fulfill()
        return probe.makePrepared(requestID: request.requestID)
    }

    func events(
        for request: NativeRuntimeGenerateRequest
    ) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        let events = lock.withLock { () -> [NativeRuntimeEvent] in
            legacyStarts += 1
            return legacyEvents
        }
        return AsyncThrowingStream { continuation in
            events.forEach { continuation.yield($0) }
            continuation.finish()
        }
    }

    func cancel(requestID: String) async {
        lock.withLock { legacyCancels += 1 }
    }
}

private final class PreparedPaneRunProbe: @unchecked Sendable {
    let started = XCTestExpectation(description: "prepared pane events started")
    private let lock = NSLock()
    private let events: [NativeRuntimeEvent]
    private let staysOpen: Bool
    private let contextPolicy: NativeRuntimeContextPolicy?
    private let omitContextEvents: Bool
    private var contextLedger: NativeRuntimeContextAccounting?
    private var cleanupState: NativeRuntimeCleanupState
    private var capturedRequestID: String?
    private var starts = 0
    private var cancellations = 0
    private var acknowledgments = 0
    private var continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation?

    init(
        events: [NativeRuntimeEvent],
        cleanupState: NativeRuntimeCleanupState,
        staysOpen: Bool = false,
        contextPolicy: NativeRuntimeContextPolicy? = nil,
        omitContextEvents: Bool = false
    ) {
        self.events = events
        self.cleanupState = cleanupState
        self.staysOpen = staysOpen
        self.contextPolicy = contextPolicy
        self.omitContextEvents = omitContextEvents
    }

    var requestID: String { lock.withLock { capturedRequestID ?? "" } }
    var startCount: Int { lock.withLock { starts } }
    var cancellationCount: Int { lock.withLock { cancellations } }
    var acknowledgmentCount: Int { lock.withLock { acknowledgments } }

    func capture(requestID: String) {
        lock.withLock { capturedRequestID = requestID }
    }

    func setCleanupState(_ state: NativeRuntimeCleanupState) {
        lock.withLock { cleanupState = state }
    }

    func makePrepared(requestID: String) -> NativePreparedRuntimeRun {
        let ledger = contextPolicy.map { NativeRuntimeContextAccounting(requestID: requestID, policy: $0) }
        lock.withLock { contextLedger = ledger }
        return NativePreparedRuntimeRun(
            requestID: requestID,
            start: { [self] in startStream() },
            cancel: { [self] in cancel() },
            cleanup: { [self] _ in cleanupSnapshot() },
            acknowledge: { [self] in acknowledge() },
            contextAccounting: { ledger?.snapshot }
        )
    }

    private func startStream() -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        let values = lock.withLock { () -> [NativeRuntimeEvent] in
            starts += 1
            return events
        }
        started.fulfill()
        return AsyncThrowingStream { stream in
            let ledger = lock.withLock { contextLedger }
            for event in values {
                do {
                    switch event {
                    case .contextProgress(let value): try ledger?.record(progress: value)
                    case .contextSettled(let value): try ledger?.record(settlement: value)
                    default: break
                    }
                } catch { stream.finish(throwing: error); return }
                if omitContextEvents {
                    switch event { case .contextProgress, .contextSettled: continue; default: break }
                }
                stream.yield(event)
            }
            if staysOpen {
                lock.withLock { continuation = stream }
            } else {
                ledger?.freeze()
                stream.finish()
            }
        }
    }

    private func cancel() {
        let stream = lock.withLock { () -> AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation? in
            cancellations += 1
            let stream = continuation
            continuation = nil
            return stream
        }
        lock.withLock { contextLedger }?.freeze()
        stream?.finish(throwing: NativeRuntimeError.cancelled)
    }

    private func cleanupSnapshot() -> NativeRuntimeCleanupState {
        lock.withLock { cleanupState }
    }

    private func acknowledge() -> Bool {
        lock.withLock {
            acknowledgments += 1
            return true
        }
    }
}

private actor PreparedPaneStorage: NativeChatThreadStoring {
    private let base = NativeChatThreadMemoryStorage()
    private var heldKind: NativeChatMutationKind?
    private var entered: (@Sendable () -> Void)?
    private var released = false
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var failureKind: NativeChatMutationKind?

    func load(ownerID: LocalProfileID) async throws -> NativeChatLibraryDocument {
        try await base.load(ownerID: ownerID)
    }

    func mutate(
        ownerID: LocalProfileID,
        mutationID: NativeChatMutationID,
        mutation: NativeChatStorageMutation
    ) async throws -> NativeChatStorageMutationResult {
        try await mutate(
            ownerID: ownerID,
            mutationID: mutationID,
            mutation: mutation,
            authorization: nil
        )
    }

    func mutate(
        ownerID: LocalProfileID,
        mutationID: NativeChatMutationID,
        mutation: NativeChatStorageMutation,
        authorization: NativeChatCompletionAuthorization?
    ) async throws -> NativeChatStorageMutationResult {
        if mutation.kind == heldKind {
            let notify = entered
            heldKind = nil
            notify?()
            if !released {
                await withCheckedContinuation { releaseWaiters.append($0) }
            }
        }
        if mutation.kind == failureKind { throw NativeChatLibraryError.unavailable }
        return try await base.mutate(
            ownerID: ownerID,
            mutationID: mutationID,
            mutation: mutation,
            authorization: authorization
        )
    }

    func holdNext(_ kind: NativeChatMutationKind, entered: @escaping @Sendable () -> Void) {
        heldKind = kind
        self.entered = entered
        released = false
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func failEvery(_ kind: NativeChatMutationKind) {
        failureKind = kind
    }

    func clearFailure() {
        failureKind = nil
    }
}
