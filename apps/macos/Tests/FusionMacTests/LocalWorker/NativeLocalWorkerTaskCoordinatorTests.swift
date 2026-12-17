import Foundation
import FusionCore
import Observation
import XCTest
@testable import FusionMac

@MainActor
final class NativeLocalWorkerTaskCoordinatorTests: XCTestCase {
    func testStopAllActivityExcludesRetainedQuarantineAndObservesAdmission() async throws {
        let driver = ControlledDriver()
        let fixture = try CoordinatorFixture(driver: driver)
        defer { fixture.remove() }
        let task = try await fixture.prepareTask()
        XCTAssertFalse(fixture.coordinator.hasActiveAgentRuns)
        let started = expectation(description: "Worker activity observes runtime admission")
        withObservationTracking { _ = fixture.coordinator.hasActiveAgentRuns } onChange: { started.fulfill() }
        await fixture.coordinator.startOrResume(projects: fixture.projects, models: fixture.models,
            paneID: fixture.paneID, taskID: task.id)
        await fulfillment(of: [started], timeout: 1)
        XCTAssertTrue(fixture.coordinator.hasActiveAgentRuns)
        let stopped = expectation(description: "Worker activity observes quarantine")
        withObservationTracking { _ = fixture.coordinator.hasActiveAgentRuns } onChange: { stopped.fulfill() }
        await driver.complete(.quarantined)
        await fulfillment(of: [stopped], timeout: 1)
        XCTAssertFalse(fixture.coordinator.hasActiveAgentRuns)
        XCTAssertEqual(fixture.coordinator.activeTaskID, task.id,
            "Activity presentation must not release retained cleanup ownership")
        let hold = UUID()
        XCTAssertTrue(fixture.coordinator.prepareForQuit(hold))
        let drained = await fixture.coordinator.drainForQuit(hold)
        XCTAssertTrue(drained)
        fixture.coordinator.cancelQuit(hold)
    }

    func testHistoryCheckoutPathUsesTheConfiguredApplicationRoot() throws {
        let root = URL(fileURLWithPath: "/private/tmp/FusionHistoryPath-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = NativeLocalWorkerTaskCoordinator(rootURL: root)
        let taskID = UUID()
        XCTAssertEqual(coordinator.retainedCheckoutURL(for: taskID)?.path,
                       root.appendingPathComponent("local-worker/checkouts/task-\(taskID.uuidString.lowercased())").path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(coordinator.retainedCheckoutURL(for: taskID)).path),
                       "Displaying a retained path must not create a checkout")
    }

    func testProvisioningFailurePresentationUsesFixedActionableCategories() {
        let cases: [(NativeLocalWorkerProvisioningOperation.Failure, String, String, String)] = [
            (.cancelled, "create-branch", "cancelled", "Local Worker task preparation was cancelled. The selected project was not changed."),
            (.timedOut, "snapshot-source", "provisioning-failed-snapshot-source", "Fusion could not finish preparing the isolated task in time while creating its private snapshot. The selected project was not changed."),
            (.sourceUnavailable, "claim-source", "source-read-unavailable", "Fusion lost read access to the selected project while preparing this task. The selected project was not changed."),
            (.privateCheckoutUnavailable, "snapshot-source", "provisioning-failed-snapshot-source", "Fusion could not create the isolated task snapshot. The selected project was not changed."),
            (.unsupportedGit, "discover-git", "provisioning-failed-discover-git", "Fusion could not verify the required local Git tool. The selected project was not changed."),
            (.gitExecutionFailed, "create-branch", "provisioning-failed-create-branch", "Fusion could not create the isolated task's private Git branch. The selected project was not changed."),
            (.malformedGitEvidence, "capture-status", "provisioning-failed-capture-status", "Fusion could not verify the isolated task's Git baseline evidence. The selected project was not changed."),
            (.commitUncertain, "persist-task", "commit-uncertain", "Fusion could not determine whether this task record was saved. The private checkout was retained; review the queue before creating another task. The selected project was not changed."),
            (.cleanupIncomplete, "clean-scratch", "cleanup-incomplete", "Fusion could not prove worker cleanup. The private artifact was retained for review; the selected project was not changed."),
            (.invalidRequest, "validate-request", "invalid-task-request", "Fusion could not validate this Local Worker task configuration. The selected project was not changed.")
        ]

        for (failure, terminalStage, stage, message) in cases {
            let presentation = NativeLocalWorkerTaskCoordinator.provisioningFailurePresentation(
                for: failure, terminalStage: terminalStage)
            XCTAssertEqual(presentation.diagnosticStage, stage)
            XCTAssertEqual(presentation.message, message)
            XCTAssertFalse(presentation.message.contains("/"))
        }
    }

    func testUnsafePriorTaskJournalStartsFreshBoundJournalWithoutReplacingIt() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/FusionLocalWorkerRecoveredJournal-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let localRoot = root.appendingPathComponent("local-worker", isDirectory: true)
        try FileManager.default.createDirectory(at: localRoot, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let unsafePrimary = localRoot.appendingPathComponent("tasks", isDirectory: false)
        XCTAssertTrue(FileManager.default.createFile(atPath: unsafePrimary.path, contents: Data("retained".utf8), attributes: [.posixPermissions: 0o600]))

        let coordinator = NativeLocalWorkerTaskCoordinator(rootURL: root)

        guard case let .recovered(message) = coordinator.availability else {
            return XCTFail("An unsafe prior journal must not leave Local Worker unavailable when a fresh journal can be safely bound")
        }
        XCTAssertTrue(message.contains("prior Local Tasks journal"))
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: unsafePrimary.path, isDirectory: &isDirectory))
        XCTAssertFalse(isDirectory.boolValue, "The unsafe prior journal must remain untouched")
        XCTAssertEqual(try Data(contentsOf: unsafePrimary), Data("retained".utf8),
                       "Recovery must not rewrite the invalid primary journal")
        let fresh = try NativeLocalWorkerTaskStore(
            rootURL: localRoot.appendingPathComponent("tasks-v2", isDirectory: true)
        )
        let recoveredTasks = try await fresh.tasks()
        XCTAssertTrue(recoveredTasks.isEmpty)

        // Recovery must remain selected across launches even if the retained
        // invalid primary path later disappears. Otherwise the primary would
        // silently become a new, empty queue and hide recovered task history.
        try FileManager.default.removeItem(at: unsafePrimary)
        let reopened = NativeLocalWorkerTaskCoordinator(rootURL: root)
        guard case let .recovered(reopenedMessage) = reopened.availability else {
            return XCTFail("A validated recovery journal must remain selected after the invalid primary path disappears")
        }
        XCTAssertTrue(reopenedMessage.contains("New and recovered tasks"))
    }

    func testRecoverablePrimaryJournalIsNotShadowedByAFreshTasksV2Journal() async throws {
        let root = FusionTestHomeVolume.baseDirectory
            .appendingPathComponent("FusionLocalWorkerRecoverableJournal-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let localRoot = root.appendingPathComponent("local-worker", isDirectory: true)
        let primary = localRoot.appendingPathComponent("tasks", isDirectory: true)
        try FileManager.default.createDirectory(at: localRoot, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let primaryStore = try NativeLocalWorkerTaskStore(rootURL: primary)
        let taskID = UUID()
        let preserved = try await primaryStore.create(.init(
            taskID: taskID,
            brief: "Preserve this task across explicit device recovery.",
            compactPlan: "Verify that the primary queue remains authoritative.",
            allowedPaths: ["README.md"],
            validationCommands: [],
            project: .init(profileID: "profile", grantID: "grant", grantRevision: 1,
                           rootIdentity: "project-root", displayName: "Project",
                           persistence: "sessionOnly"),
            worktree: .init(relativePath: ".", repositoryIdentity: "repository",
                            rootIdentity: "worktree", baseHEAD: String(repeating: "a", count: 40),
                            branch: "codex/local-worker-preserved",
                            statusDigest: String(repeating: "b", count: 64)),
            scope: .init(toolNames: ["readFile"], approvalMode: "fullAccess")
        ))
        try driftPersistedStoreDevice(at: primary, by: 2)
        try NativeLocalWorkerTaskStore.authorizeLegacyDeviceRebind(rootURL: primary)
        try replaceStoreFileInPlace(
            primary.appendingPathComponent(".tasks-v1.lock"),
            with: Data("{\"torn\":true".utf8)
        )

        let coordinator = NativeLocalWorkerTaskCoordinator(rootURL: root)
        guard case .unavailable = coordinator.availability else {
            return XCTFail("A recoverable primary journal must wait for explicit verification.")
        }
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: localRoot.appendingPathComponent("tasks-v2", isDirectory: true).path
        ))

        await coordinator.recoverLegacyDeviceIdentity()
        guard case let .recovered(message) = coordinator.availability else {
            return XCTFail("Explicit verification should reopen the preserved primary journal.")
        }
        XCTAssertTrue(message.contains("verified the preserved Local Tasks journal"))
        XCTAssertEqual(coordinator.tasks.map(\.id), [preserved.id])
        XCTAssertEqual(coordinator.tasks.first?.id, taskID)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: localRoot.appendingPathComponent("tasks-v2", isDirectory: true).path
        ))
    }

    func testDormantCancelDoesNotStartDriverOrMintFreshProjectAuthority() async throws {
        let driver = ControlledDriver()
        let fixture = try CoordinatorFixture(driver: driver)
        defer { fixture.remove() }
        let task = try await fixture.prepareTask()

        await fixture.coordinator.cancelDormantTask(taskID: task.id)

        let starts = await driver.startCount()
        XCTAssertEqual(starts, 0)
        XCTAssertNil(fixture.coordinator.activeTaskID)
        let cancelled = try XCTUnwrap(fixture.coordinator.tasks.first)
        XCTAssertEqual(cancelled.phase, .cancelled)
        XCTAssertEqual(cancelled.attempt, 0)
    }

    func testSecondStartDoesNotLaunchWhileFirstFreshStartIsUnresolved() async throws {
        let started = TestSignal(expectation(description: "first runtime admission entered"))
        let drained = TestSignal(expectation(description: "first runtime drain completed"))
        let driver = ControlledDriver(holdStart: true, startSignal: started, drainSignal: drained)
        let fixture = try CoordinatorFixture(driver: driver)
        defer { fixture.remove() }
        let task = try await fixture.prepareTask()

        let first = Task { @MainActor in
            await fixture.coordinator.startOrResume(projects: fixture.projects, models: fixture.models,
                                                    paneID: fixture.paneID, taskID: task.id)
        }
        await fulfillment(of: [started.expectation], timeout: 2)

        await fixture.coordinator.startOrResume(projects: fixture.projects, models: fixture.models,
                                                 paneID: fixture.paneID, taskID: task.id)
        let secondStartCount = await driver.startCount()
        XCTAssertEqual(secondStartCount, 1)
        XCTAssertTrue(fixture.coordinator.isStartingRuntime)
        XCTAssertTrue(fixture.coordinator.hasActiveAgentRuns)

        await driver.releaseStart()
        await first.value
        XCTAssertEqual(fixture.coordinator.activeTaskID, task.id)

        fixture.coordinator.stopRuntime(taskID: task.id)
        await fulfillment(of: [drained.expectation], timeout: 2)
        XCTAssertNil(fixture.coordinator.activeTaskID)
    }

    func testPendingRuntimeAdmissionFencesModelChangesAndQwenProofWithdrawal() async throws {
        let started = TestSignal(expectation(description: "runtime admission entered"))
        let driver = ControlledDriver(holdStart: true, startSignal: started)
        let fixture = try CoordinatorFixture(driver: driver)
        defer { fixture.remove() }
        let task = try await fixture.prepareTask()

        let start = Task { @MainActor in
            await fixture.coordinator.startOrResume(projects: fixture.projects, models: fixture.models,
                                                    paneID: fixture.paneID, taskID: task.id)
        }
        await fulfillment(of: [started.expectation], timeout: 2)

        do {
            _ = try await fixture.models.measureQwenWorkerContext()
            XCTFail("A capacity recheck cannot withdraw a snapshot during runtime admission")
        } catch let error as NativeModelConnectionError {
            XCTAssertEqual(error, .busy)
        }
        do {
            try await fixture.models.save(
                kind: .litellm,
                baseURL: "http://127.0.0.1:31031/v1",
                modelID: NativeLocalWorkerTaskStore.modelName,
                apiKeyUpdate: .replace("new-key-must-not-replace-admitted-snapshot")
            )
            XCTFail("A connection change cannot replace an admitted model snapshot")
        } catch let error as NativeModelConnectionError {
            XCTAssertEqual(error, .busy)
        }

        await driver.releaseStart()
        await start.value
        try await fixture.models.save(
            kind: .litellm,
            baseURL: "http://127.0.0.1:31031/v1",
            modelID: NativeLocalWorkerTaskStore.modelName,
            apiKeyUpdate: .replace("replacement-allowed-after-runtime-start")
        )
    }

    func testContextExceededCompletionRevokesCapturedModelProofAfterRouteSelection() async throws {
        let driver = ControlledDriver()
        let fixture = try CoordinatorFixture(driver: driver, contextProbe: CoordinatorContextProof())
        defer { fixture.remove() }
        let task = try await fixture.prepareTask()
        try await fixture.models.save(kind: .litellm, baseURL: "http://127.0.0.1:31031/v1",
            modelID: NativeLocalWorkerTaskStore.modelName, customContextLimit: 131_072, apiKeyUpdate: .unchanged)
        _ = try await fixture.models.measureQwenWorkerContext()
        XCTAssertEqual(try fixture.models.chatConfiguration(for: .litellm).contextCapacity?.source, .liveProven)
        await fixture.coordinator.startOrResume(projects: fixture.projects, models: fixture.models,
                                                paneID: fixture.paneID, taskID: task.id)
        XCTAssertEqual(fixture.coordinator.activeTaskID, task.id)
        try fixture.models.select(.ollama)
        await driver.rejectContext()
        await driver.complete(.resumable(.afterAcceptance(.providerContextExceeded)))
        for _ in 0..<100 where fixture.coordinator.activeTaskID != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(fixture.coordinator.activeTaskID)
        XCTAssertEqual(fixture.models.selectedKind, .ollama)
        let capacity = try fixture.models.chatConfiguration(for: .litellm).contextCapacity
        XCTAssertNotEqual(capacity?.source, .liveProven)
        XCTAssertEqual(try NativeChatContextBudgetPolicy.resolve(capacity, purpose: .conversation)
            .budget.maximumEstimatedInputTokens, 16_384)
        let drains = await driver.drainCount()
        XCTAssertEqual(drains, 0, "Completion already settled physical ownership; proof retirement must not drain again")
        XCTAssertTrue(fixture.coordinator.errorMessage?.contains("context") == true)
        XCTAssertFalse(fixture.coordinator.errorMessage?.hasPrefix("Qwen rejected") == true,
                       "A local context guard is not proof that Qwen rejected the request")
    }

    func testObservedContextRejectionReportsRetirementFailureWithoutChangingCleanupOwnership() async throws {
        let driver = ControlledDriver()
        let fixture = try CoordinatorFixture(driver: driver, contextProbe: CoordinatorContextProof(),
                                               proofBindings: CoordinatorFailingProofBindings())
        defer { fixture.remove() }
        let task = try await fixture.prepareTask()
        try await fixture.models.save(kind: .litellm, baseURL: "http://127.0.0.1:31031/v1",
            modelID: NativeLocalWorkerTaskStore.modelName, customContextLimit: 131_072, apiKeyUpdate: .unchanged)
        _ = try await fixture.models.measureQwenWorkerContext()
        await fixture.coordinator.startOrResume(projects: fixture.projects, models: fixture.models,
                                                paneID: fixture.paneID, taskID: task.id)
        await driver.rejectContext()
        XCTAssertEqual(fixture.coordinator.activeTaskID, task.id,
                       "Observed failure must not pretend physical cleanup already finished")
        XCTAssertNotEqual(try fixture.models.chatConfiguration(for: .litellm).contextCapacity?.source, .liveProven)
        XCTAssertTrue(fixture.coordinator.errorMessage?.contains("could not save that change") == true)
        let drains = await driver.drainCount()
        XCTAssertEqual(drains, 0)
        await driver.complete(.resumable(.afterAcceptance(.providerContextExceeded)))
        for _ in 0..<100 where fixture.coordinator.activeTaskID != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(fixture.coordinator.activeTaskID)
        XCTAssertTrue(fixture.coordinator.errorMessage?.contains("could not save that change") == true)
    }

    func testOldWorkerContextRejectionDoesNotRetireNewManualScope() async throws {
        let driver = ControlledDriver()
        let fixture = try CoordinatorFixture(driver: driver, contextProbe: CoordinatorContextProof())
        defer { fixture.remove() }
        let task = try await fixture.prepareTask()
        try await fixture.models.save(kind: .litellm, baseURL: "http://127.0.0.1:31031/v1",
            modelID: NativeLocalWorkerTaskStore.modelName, customContextLimit: 131_072, apiKeyUpdate: .unchanged)
        _ = try await fixture.models.measureQwenWorkerContext()
        await fixture.coordinator.startOrResume(projects: fixture.projects, models: fixture.models,
                                                paneID: fixture.paneID, taskID: task.id)
        try await fixture.models.save(kind: .litellm, baseURL: "http://127.0.0.1:31031/v1",
            modelID: NativeLocalWorkerTaskStore.modelName, customContextLimit: 130_900, apiKeyUpdate: .unchanged)
        _ = try await fixture.models.measureQwenWorkerContext()
        await driver.rejectContext()
        XCTAssertEqual(try fixture.models.chatConfiguration(for: .litellm).contextCapacity?.source, .liveProven)
        XCTAssertNil(fixture.coordinator.errorMessage)
        await driver.complete(.resumable(.afterAcceptance(.providerContextExceeded)))
        for _ in 0..<100 where fixture.coordinator.activeTaskID != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(fixture.coordinator.activeTaskID)
    }

    func testReviewedTaskIsRejectedBeforeRuntimeDriverAdmission() async throws {
        let driver = ControlledDriver()
        let fixture = try CoordinatorFixture(driver: driver)
        defer { fixture.remove() }
        let task = try await fixture.prepareTask(approvalMode: "reviewed")

        await fixture.coordinator.startOrResume(projects: fixture.projects, models: fixture.models,
                                                 paneID: fixture.paneID, taskID: task.id)

        let reviewedStartCount = await driver.startCount()
        XCTAssertEqual(reviewedStartCount, 0)
        XCTAssertNil(fixture.coordinator.activeTaskID)
        XCTAssertEqual(fixture.coordinator.errorMessage,
                       "This task was prepared for reviewed changes. Prepare a new Full Access private-checkout task to run it as a Local Worker.")
    }

    func testUncertainPriorReceiptIsRejectedBeforeRuntimeDriverAdmission() async throws {
        let driver = ControlledDriver()
        let fixture = try CoordinatorFixture(driver: driver)
        defer { fixture.remove() }
        let task = try await fixture.prepareTask()
        let store = try XCTUnwrap(fixture.taskStore)
        let running = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 2)
        let digest = String(repeating: "a", count: 64)
        let receipt = try NativeLocalWorkerTaskStore.Receipt(
            taskID: task.id,
            attempt: running.attempt,
            sequence: 1,
            callID: UUID().uuidString.lowercased(),
            toolName: "readFile",
            argumentsDigest: digest,
            finishedAtMilliseconds: 3,
            kind: .read,
            path: "README.md",
            byteCount: 1,
            sha256: digest
        )
        _ = try await store.appendHostReceipt(receipt, now: 3)
        try await store.interrupt(
            taskID: task.id,
            attempt: running.attempt,
            reason: "Provider stopped before continuation delivery.",
            now: 4
        )
        await fixture.coordinator.refresh()

        await fixture.coordinator.startOrResume(projects: fixture.projects, models: fixture.models,
                                                 paneID: fixture.paneID, taskID: task.id)

        let starts = await driver.startCount()
        XCTAssertEqual(starts, 0)
        XCTAssertNil(fixture.coordinator.activeTaskID)
        XCTAssertEqual(
            fixture.coordinator.errorMessage,
            "A prior Local Worker action has uncertain delivery. Review the retained private checkout, then cancel this task instead of resuming it."
        )
    }

    func testWorkspaceActionTelemetryIsTransientAndFollowsNativeCounter() async throws {
        let driver = ControlledDriver()
        let fixture = try CoordinatorFixture(driver: driver)
        defer { fixture.remove() }
        let task = try await fixture.prepareTask()

        await fixture.coordinator.startOrResume(projects: fixture.projects, models: fixture.models,
                                                 paneID: fixture.paneID, taskID: task.id)
        await driver.emit(.workspaceToolActivity(toolName: "readFileRange", path: "README.md",
                                                  usedCalls: 22, remainingCalls: 2))

        XCTAssertEqual(fixture.coordinator.workspaceActionUsage[task.id],
                       .init(usedCalls: 22, remainingCalls: 2))

        fixture.coordinator.stopRuntime(taskID: task.id)
        for _ in 0..<100 where fixture.coordinator.activeTaskID != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(fixture.coordinator.workspaceActionUsage[task.id])
    }

    func testPersistedCallLimitOutcomeSurvivesCoordinatorReload() async throws {
        let driver = ControlledDriver()
        let fixture = try CoordinatorFixture(driver: driver)
        defer { fixture.remove() }
        let task = try await fixture.prepareTask()
        let store = try XCTUnwrap(fixture.taskStore)
        let running = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 2)
        let reason = NativeLocalWorkerRuntimeOwner.ResumableDiagnostic
            .afterAcceptance(.workspaceCallBudgetExhausted).runtimeLogMessage
        try await store.pauseNeedsRevalidation(taskID: task.id, attempt: running.attempt, reason: reason, now: 3)

        let reloaded = NativeLocalWorkerTaskCoordinator(rootURL: fixture.root) { _, _, _ in driver }
        await reloaded.refresh()
        let persisted = try XCTUnwrap(reloaded.tasks.first)
        XCTAssertEqual(persisted.phase, .pausedNeedsRevalidation)
        XCTAssertTrue(reloaded.callBudgetWasExhausted(for: persisted))
    }

    func testFailedDriverStartDrainsExactTaskAndDoesNotLeaveItActive() async throws {
        let driver = ControlledDriver(failStart: true)
        let fixture = try CoordinatorFixture(driver: driver)
        defer { fixture.remove() }
        let task = try await fixture.prepareTask()

        await fixture.coordinator.startOrResume(projects: fixture.projects, models: fixture.models,
                                                 paneID: fixture.paneID, taskID: task.id)

        let failedStartCount = await driver.startCount()
        let failedDrains = await driver.drainedTaskIDs()
        XCTAssertEqual(failedStartCount, 1)
        XCTAssertEqual(failedDrains, [task.id])
        XCTAssertNil(fixture.coordinator.activeTaskID)
        XCTAssertFalse(fixture.coordinator.isStartingRuntime)
        XCTAssertEqual(fixture.coordinator.diagnosticStage, "not-started")
    }

    func testQuitJoinsInflightStartThenDrainsItsDriverOnce() async throws {
        let started = TestSignal(expectation(description: "quit test runtime admission entered"))
        let driver = ControlledDriver(holdStart: true, startSignal: started)
        let fixture = try CoordinatorFixture(driver: driver)
        defer { fixture.remove() }
        let task = try await fixture.prepareTask()

        let start = Task { @MainActor in
            await fixture.coordinator.startOrResume(projects: fixture.projects, models: fixture.models,
                                                    paneID: fixture.paneID, taskID: task.id)
        }
        await fulfillment(of: [started.expectation], timeout: 2)
        let quitID = UUID()
        XCTAssertTrue(fixture.coordinator.prepareForQuit(quitID))
        let quit = Task { @MainActor in await fixture.coordinator.drainForQuit(quitID) }

        let drainsBeforeRelease = await driver.drainCount()
        XCTAssertEqual(drainsBeforeRelease, 0)
        await driver.releaseStart()
        await start.value
        let quitSucceeded = await quit.value
        let quitDrains = await driver.drainedTaskIDs()
        XCTAssertTrue(quitSucceeded)
        XCTAssertEqual(quitDrains, [task.id])
        XCTAssertNil(fixture.coordinator.activeTaskID)
        XCTAssertFalse(fixture.coordinator.isStartingRuntime)
    }

    func testPauseUsesDedicatedDriverPathWithoutTerminalCancel() async throws {
        let paused = TestSignal(expectation(description: "runtime pause completed"))
        let driver = ControlledDriver(pauseSignal: paused)
        let fixture = try CoordinatorFixture(driver: driver)
        defer { fixture.remove() }
        let task = try await fixture.prepareTask()

        await fixture.coordinator.startOrResume(projects: fixture.projects, models: fixture.models,
                                                 paneID: fixture.paneID, taskID: task.id)
        XCTAssertEqual(fixture.coordinator.activeTaskID, task.id)

        fixture.coordinator.pauseRuntime(taskID: task.id)
        await fulfillment(of: [paused.expectation], timeout: 2)
        for _ in 0..<100 where fixture.coordinator.activeTaskID != nil {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertNil(fixture.coordinator.activeTaskID)
        XCTAssertEqual(fixture.coordinator.diagnosticStage, "paused")
        let pausedTaskIDs = await driver.pausedTaskIDs()
        let drainedTaskIDs = await driver.drainedTaskIDs()
        XCTAssertEqual(pausedTaskIDs, [task.id])
        XCTAssertEqual(drainedTaskIDs, [], "Pause must not call the terminal cancellation path.")
        XCTAssertNil(fixture.coordinator.errorMessage)
    }

    func testDeliveredReceiptRefreshesActiveTaskEvidenceBeforeSettlement() async throws {
        let driver = ControlledDriver()
        let fixture = try CoordinatorFixture(driver: driver)
        defer { fixture.remove() }
        let task = try await fixture.prepareTask()
        let store = try XCTUnwrap(fixture.taskStore)

        await fixture.coordinator.startOrResume(projects: fixture.projects, models: fixture.models,
                                                 paneID: fixture.paneID, taskID: task.id)
        XCTAssertEqual(fixture.coordinator.activeTaskID, task.id)
        let running = try await store.beginAfterFreshRevalidation(taskID: task.id)
        let digest = String(repeating: "a", count: 64)
        let receipt = try NativeLocalWorkerTaskStore.Receipt(
            taskID: task.id,
            attempt: running.attempt,
            sequence: 1,
            callID: UUID().uuidString.lowercased(),
            toolName: "readFile",
            argumentsDigest: digest,
            finishedAtMilliseconds: 1,
            kind: .read,
            path: "README.md",
            byteCount: 1,
            sha256: digest
        )
        let reference = try await store.appendHostReceipt(receipt, now: 1)
        try await store.resolveDelivery(
            taskID: reference.taskID,
            attempt: reference.attempt,
            sequence: reference.sequence,
            callID: reference.callID,
            delivery: .delivered,
            now: 2
        )
        XCTAssertTrue(fixture.coordinator.tasks.first?.receipts.isEmpty == true)

        await driver.emit(.toolReceiptDelivered)
        for _ in 0..<100 where fixture.coordinator.tasks.first?.receipts.count != 1 {
            try await Task.sleep(for: .milliseconds(10))
        }

        let refreshed = try XCTUnwrap(fixture.coordinator.tasks.first)
        XCTAssertEqual(refreshed.id, task.id)
        XCTAssertEqual(refreshed.phase, .running)
        XCTAssertEqual(refreshed.receipts.map(\.delivery), [.delivered])
        XCTAssertEqual(fixture.coordinator.activeTaskID, task.id)
    }

    func testLateDeliveredReceiptEventCannotReviveStoppedRuntime() async throws {
        let driver = ControlledDriver()
        let fixture = try CoordinatorFixture(driver: driver)
        defer { fixture.remove() }
        let task = try await fixture.prepareTask()

        await fixture.coordinator.startOrResume(projects: fixture.projects, models: fixture.models,
                                                 paneID: fixture.paneID, taskID: task.id)
        XCTAssertEqual(fixture.coordinator.activeTaskID, task.id)
        fixture.coordinator.stopRuntime(taskID: task.id)
        for _ in 0..<100 where fixture.coordinator.activeTaskID != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(fixture.coordinator.activeTaskID)
        XCTAssertEqual(fixture.coordinator.diagnosticStage, "cancelled")
        let logBeforeLateEvent = fixture.coordinator.runtimeLog[task.id]

        await driver.emit(.toolReceiptDelivered)
        for _ in 0..<5 { await Task.yield() }

        XCTAssertNil(fixture.coordinator.activeTaskID)
        XCTAssertEqual(fixture.coordinator.diagnosticStage, "cancelled")
        XCTAssertEqual(fixture.coordinator.runtimeLog[task.id], logBeforeLateEvent)
    }

    func testCollisionDuringAdmissionClearsStaleSettlingErrorAndRefreshesTasksOnSuccess() async throws {
        let started = TestSignal(expectation(description: "runtime admission in flight"))
        let driver = ControlledDriver(holdStart: true, startSignal: started)
        let fixture = try CoordinatorFixture(driver: driver)
        defer { fixture.remove() }
        let task = try await fixture.prepareTask()

        let first = Task { @MainActor in
            await fixture.coordinator.startOrResume(
                projects: fixture.projects,
                models: fixture.models,
                paneID: fixture.paneID,
                taskID: task.id
            )
        }
        await fulfillment(of: [started.expectation], timeout: 2)

        // A second start attempt (e.g. coordinate click following earlier AX click) collides
        // with the in-flight start and records the settling error on the coordinator.
        await fixture.coordinator.startOrResume(
            projects: fixture.projects,
            models: fixture.models,
            paneID: fixture.paneID,
            taskID: task.id
        )
        XCTAssertEqual(
            fixture.coordinator.errorMessage,
            "Another Local Worker operation is still settling."
        )

        // The runtime driver transitions the persisted task to running before returning.
        _ = try await fixture.taskStore?.beginAfterFreshRevalidation(taskID: task.id)

        // When the in-flight admission finishes, activeTaskID is acquired and diagnosticStage
        // becomes "running". The stale collision error is cleared and tasks cache is refreshed.
        await driver.releaseStart()
        await first.value
        XCTAssertEqual(fixture.coordinator.activeTaskID, task.id)
        XCTAssertFalse(fixture.coordinator.isStartingRuntime)
        XCTAssertEqual(fixture.coordinator.diagnosticStage, "running")
        XCTAssertNil(
            fixture.coordinator.errorMessage,
            "Stale settling error must be cleared when the original start succeeds"
        )
        XCTAssertEqual(
            fixture.coordinator.tasks.first?.phase,
            .running,
            "Coordinator tasks cache must be refreshed on successful start"
        )
    }
}

private func driftPersistedStoreDevice(at root: URL, by delta: Int64) throws {
    let bindingURL = root.appendingPathComponent(".tasks-v1.binding")
    var object = try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(contentsOf: bindingURL)) as? [String: Any]
    )
    let recordedDevice = try XCTUnwrap(
        (object["directory"] as? [String: Any])?["device"] as? NSNumber
    ).int64Value
    let driftedDevice = NSNumber(value: recordedDevice + delta)
    var directory = try XCTUnwrap(object["directory"] as? [String: Any])
    directory["device"] = driftedDevice
    object["directory"] = directory
    var binding = try XCTUnwrap(object["binding"] as? [String: Any])
    binding["device"] = driftedDevice
    object["binding"] = binding
    var members = try XCTUnwrap(object["members"] as? [String: Any])
    for name in members.keys {
        var identity = try XCTUnwrap(members[name] as? [String: Any])
        identity["device"] = driftedDevice
        members[name] = identity
    }
    object["members"] = members
    var bytes = try JSONSerialization.data(withJSONObject: object,
                                            options: [.sortedKeys, .withoutEscapingSlashes])
    bytes.append(10)
    let descriptor = Darwin.open(bindingURL.path, O_WRONLY | O_TRUNC | O_CLOEXEC)
    guard descriptor >= 0 else { throw CocoaError(.fileWriteNoPermission) }
    defer { Darwin.close(descriptor) }
    guard bytes.withUnsafeBytes({ Darwin.write(descriptor, $0.baseAddress, $0.count) }) == bytes.count,
          Darwin.fsync(descriptor) == 0 else {
        throw CocoaError(.fileWriteUnknown)
    }
}

private func replaceStoreFileInPlace(_ url: URL, with bytes: Data) throws {
    let descriptor = Darwin.open(url.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { throw CocoaError(.fileWriteNoPermission) }
    defer { Darwin.close(descriptor) }
    guard Darwin.ftruncate(descriptor, 0) == 0,
          Darwin.lseek(descriptor, 0, SEEK_SET) == 0,
          bytes.withUnsafeBytes({ Darwin.write(descriptor, $0.baseAddress, $0.count) }) == bytes.count,
          Darwin.fsync(descriptor) == 0 else {
        throw CocoaError(.fileWriteUnknown)
    }
}

@MainActor
private final class CoordinatorFixture {
    let root: URL
    let paneID = UUID()
    let projects: ProjectWindowStore
    let models: NativeModelConnectionStore
    let coordinator: NativeLocalWorkerTaskCoordinator
    private(set) var taskStore: NativeLocalWorkerTaskStore?

    init(driver: ControlledDriver, contextProbe: (any NativeModelContextProbing)? = nil,
         proofBindings: (any NativeContextProofBindingVault)? = nil) throws {
        root = URL(fileURLWithPath: "/private/tmp/FusionLocalWorkerCoordinator-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        coordinator = NativeLocalWorkerTaskCoordinator(rootURL: root) { _, _, _ in driver }
        XCTAssertEqual(coordinator.availability, .ready)
        projects = ProjectWindowStore(access: CoordinatorAccess(), reader: CoordinatorReader(), budget: ProjectResourceBudget())
        models = NativeModelConnectionStore(preferences: CoordinatorPreferences(), vault: CoordinatorVault(),
            catalog: CoordinatorCatalog(), contextProbe: contextProbe ?? NativeModelContextProbe(),
            proofBindings: proofBindings)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    func prepareTask(approvalMode: String = "fullAccess") async throws -> NativeLocalWorkerTaskStore.Task {
        projects.syncLocalWorkerPanes([paneID])
        let request = try XCTUnwrap(projects.chooseFolder())
        projects.pickerCompleted(.success([root]), request: request)
        projects.confirmConsent()
        await projects.waitForOpening()
        XCTAssertNotNil(projects.selection)

        await models.load()
        try await models.save(kind: .litellm, baseURL: "http://127.0.0.1:31031/v1",
                              modelID: NativeLocalWorkerTaskStore.modelName,
                              apiKeyUpdate: .replace("local-worker-test-key"))
        let store = try NativeLocalWorkerTaskStore(
            rootURL: root.appendingPathComponent("local-worker/tasks", isDirectory: true)
        )
        taskStore = store
        let task = try await store.create(try draft(approvalMode: approvalMode), now: 1)
        await coordinator.refresh()
        XCTAssertEqual(coordinator.tasks.map(\.id), [task.id])
        return task
    }

    private func draft(approvalMode: String) throws -> NativeLocalWorkerTaskStore.Draft {
        try .init(
            taskID: UUID(),
            brief: "Inspect the checked-out worktree and make the requested change.",
            compactPlan: "Read the target, apply the minimal edit, run the named check, and report receipts.",
            allowedPaths: ["README.md"], validationCommands: [], validationCommandIDs: [],
            project: .init(profileID: "profile", grantID: "grant", grantRevision: 1,
                           rootIdentity: "project-root", displayName: "Project", persistence: "sessionOnly"),
            worktree: .init(relativePath: ".", repositoryIdentity: "repository", rootIdentity: "worktree",
                            baseHEAD: String(repeating: "a", count: 40), branch: "codex/local-worker-test",
                            statusDigest: String(repeating: "b", count: 64)),
            scope: .init(toolNames: ["readFile"], approvalMode: approvalMode)
        )
    }
}

private actor ControlledDriver: NativeLocalWorkerRuntimeDriving {
    enum Failure: Error { case injected }

    private let holdStart: Bool
    private let failStart: Bool
    private let startSignal: TestSignal?
    private let drainSignal: TestSignal?
    private let pauseSignal: TestSignal?
    private var starts = 0
    private var pauses: [UUID] = []
    private var drains: [UUID] = []
    private var startContinuation: CheckedContinuation<Void, Never>?
    private var eventSink: NativeLocalWorkerRuntimeOwner.EventSink?
    private var completionSink: NativeLocalWorkerRuntimeOwner.CompletionSink?
    private var contextRejected: (@Sendable () async -> Void)?

    init(holdStart: Bool = false, failStart: Bool = false,
         startSignal: TestSignal? = nil, drainSignal: TestSignal? = nil,
         pauseSignal: TestSignal? = nil) {
        self.holdStart = holdStart
        self.failStart = failStart
        self.startSignal = startSignal
        self.drainSignal = drainSignal
        self.pauseSignal = pauseSignal
    }

    func prepareAndStart(taskID: UUID, selection: ProjectSelectionContext,
                         model: NativeModelRunConfigurationSnapshot,
                         eventSink: @escaping NativeLocalWorkerRuntimeOwner.EventSink,
                         completionSink: @escaping NativeLocalWorkerRuntimeOwner.CompletionSink,
                         contextRejected: @escaping @Sendable () async -> Void) async throws {
        _ = selection; _ = model
        self.eventSink = eventSink
        self.completionSink = completionSink
        self.contextRejected = contextRejected
        starts += 1
        startSignal?.fulfill()
        if holdStart {
            await withCheckedContinuation { startContinuation = $0 }
        }
        if failStart { throw Failure.injected }
    }

    func pauseAndDrain(taskID: UUID) async -> Bool {
        pauses.append(taskID)
        pauseSignal?.fulfill()
        return true
    }

    func cancelAndDrain(taskID: UUID) async -> Bool {
        drains.append(taskID)
        drainSignal?.fulfill()
        return true
    }

    func emit(_ event: NativeRuntimeEvent) async {
        await eventSink?(event)
    }

    func complete(_ completion: NativeLocalWorkerRuntimeOwner.Completion) async {
        await completionSink?(completion)
    }

    func rejectContext() async { await contextRejected?() }

    func releaseStart() {
        let continuation = startContinuation
        startContinuation = nil
        continuation?.resume()
    }

    func startCount() -> Int { starts }
    func pauseCount() -> Int { pauses.count }
    func pausedTaskIDs() -> [UUID] { pauses }
    func drainCount() -> Int { drains.count }
    func drainedTaskIDs() -> [UUID] { drains }

}

private final class TestSignal: @unchecked Sendable {
    let expectation: XCTestExpectation
    init(_ expectation: XCTestExpectation) { self.expectation = expectation }
    func fulfill() { expectation.fulfill() }
}

private actor CoordinatorAccess: ProjectAccessServing, ProjectRepositoryReadServing {
    private let profile = LocalProfileID()
    private var selected: [UUID: ProjectSelectionContext] = [:]

    func loadProfile() async throws -> LocalProfileID { profile }
    func rememberedGrants() async throws -> [ProjectGrantRecord] { [] }
    func prepareSelection(pickerURL: URL, windowID: UUID, requestID: UUID,
                          persistence: ProjectGrantPersistence) async throws -> ProjectSelectionContext {
        _ = pickerURL
        return ProjectSelectionContext(requestID: requestID, windowID: windowID, profileID: profile,
                                       grantID: ProjectGrantID(), grantRevision: 1,
                                       rootIdentity: try ProjectFileIdentity(bytes: Data([1])),
                                       displayName: "Coordinator fixture", persistence: persistence)
    }
    func publishSelection(_ selection: ProjectSelectionContext) async throws -> ProjectSelectionContext {
        selected[selection.windowID] = selection
        return selection
    }
    func acknowledgeSelection(_ selection: ProjectSelectionContext) async throws {}
    func cancelSelection(requestID: UUID, windowID: UUID) async throws {
        if selected[windowID]?.requestID == requestID { selected[windowID] = nil }
    }
    func childLease(grantID: ProjectGrantID, windowID: UUID) async throws -> any ProjectReaderRootLease {
        _ = grantID; _ = windowID
        throw ProjectAccessError.grantUnavailable
    }
    func closeWindow(_ windowID: UUID) async throws { selected[windowID] = nil }
    func forget(_ prior: ProjectGrantRecord) async throws {}
    func repositoryReadLease(authorization: ProjectRepositoryReadAuthorization) async throws -> any ProjectRepositoryReadLease {
        try authorization.claimMint()
        try await authorization.validateOwner()
        return CoordinatorRepositoryLease(selection: authorization.selection)
    }
}

private actor CoordinatorRepositoryLease: ProjectRepositoryReadLease {
    nonisolated let selection: ProjectSelectionContext
    nonisolated let descriptor: Int32 = -1
    private var claimed = false
    private var closed = false

    init(selection: ProjectSelectionContext) { self.selection = selection }
    func claim() throws {
        guard !claimed, !closed else { throw ProjectAccessError.staleSelection }
        claimed = true
    }
    func validate() throws {
        guard claimed, !closed else { throw ProjectAccessError.staleSelection }
    }
    func closeAfterDrain() { closed = true }
}

private actor CoordinatorReader: ProjectDirectoryReading {
    func start(root: any ProjectReaderRootLease, binding: ProjectCursorBinding) async throws -> DirectoryPage {
        _ = binding; await root.close(); throw ProjectError.permissionLost
    }
    func next(_ cursor: DirectoryCursor, expecting binding: ProjectCursorBinding) async throws -> DirectoryPage {
        _ = cursor; _ = binding; throw ProjectError.invalidCursor
    }
    func close(_ cursor: DirectoryCursor) async { _ = cursor }
    func cancel(windowID: UUID, paneID: UUID) async { _ = windowID; _ = paneID }
    func quiesce(windowID: UUID, paneID: UUID) async { _ = windowID; _ = paneID }
    func shutdown() async {}
}

@MainActor
private final class CoordinatorPreferences: NativeModelPreferences {
    private var value: Data?
    func read() throws -> Data? { value }
    func write(_ value: Data) throws { self.value = value }
}

private actor CoordinatorVault: NativeModelCredentialVault {
    private var values: [String: String] = [:]
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? {
        values[kind.rawValue + endpoint]
    }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {
        values[kind.rawValue + endpoint] = value
    }
}

private struct CoordinatorCatalog: NativeModelCatalog {
    func models(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [String] {
        _ = kind; _ = baseURL; _ = apiKey
        return []
    }
}

private struct CoordinatorContextProof: NativeModelContextProbing {
    func prove(_ snapshot: NativeModelRunConfigurationSnapshot) async throws -> NativeModelContextLiveProof {
        try .init(kind: .litellm, baseURL: snapshot.connection.baseURL,
                  modelID: NativeQwenContextNegotiation.modelID, serverObservedInputTokens: 122_880,
                  requestedOutputTokens: 8_192, preservedBoundaryMarkers: true)
    }
}

private actor CoordinatorFailingProofBindings: NativeContextProofBindingVault {
    private let vault = EphemeralNativeContextProofBindingVault()
    func contains(_ record: NativePersistedContextProof, credentialFingerprint: Data) async throws -> Bool {
        try await vault.contains(record, credentialFingerprint: credentialFingerprint)
    }
    func save(_ record: NativePersistedContextProof, credentialFingerprint: Data) async throws {
        try await vault.save(record, credentialFingerprint: credentialFingerprint)
    }
    func remove(id: UUID) async throws { throw NativeModelConnectionError.keychainUnavailable }
}
