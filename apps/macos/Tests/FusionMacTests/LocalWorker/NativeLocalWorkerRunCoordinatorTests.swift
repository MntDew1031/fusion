import CryptoKit
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor private final class LocalWorkerModelPreferences: NativeModelPreferences {
    var data: Data?
    func read() throws -> Data? { data }
    func write(_ value: Data) throws { data = value }
}

private actor LocalWorkerModelCredentialVault: NativeModelCredentialVault {
    private var values: [NativeLocalProviderKind: String?] = [:]
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { values[kind] ?? nil }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {
        values[kind] = value
    }
}

private struct LocalWorkerModelProofProbe: NativeModelContextProbing {
    func prove(_ snapshot: NativeModelRunConfigurationSnapshot) async throws -> NativeModelContextLiveProof {
        try NativeModelContextLiveProof(kind: .litellm, baseURL: snapshot.connection.baseURL,
            modelID: snapshot.connection.modelID, serverObservedInputTokens: 122_880,
            requestedOutputTokens: 8_192, preservedBoundaryMarkers: true)
    }
}

private struct LocalWorkerModelCatalog: NativeModelCatalog {
    let discovered: [NativeDiscoveredModel]

    init(discovered: [NativeDiscoveredModel] = []) {
        self.discovered = discovered
    }
    func models(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [String] { [] }
    func discoveredModels(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [NativeDiscoveredModel] {
        discovered
    }
}

final class NativeLocalWorkerRunCoordinatorTests: XCTestCase {
    func testStartsOnlyWhenFreshLeaseMatchesTaskAndRestrictsBindingBeforeHost() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task)
        let service = LeaseService(lease: lease)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: service)

        let run = try await coordinator.start(taskID: task.id, revalidatedSelection: fixture.selection())
        XCTAssertEqual(run.taskID, task.id)
        XCTAssertEqual(run.attempt, 1)
        XCTAssertEqual(lease.claimCount, 1)
        XCTAssertEqual(lease.validateCount, 3)
        XCTAssertEqual(lease.bindingCount, 1)

        let escaped = NativeWorkspaceToolCall(
            callID: UUID().uuidString.lowercased(), grantID: fixture.runtimeGrantID,
            toolName: "replaceFile",
            arguments: .init(path: "Secrets.txt", text: "blocked", expectedHash: fixture.digest("old"))
        )
        let rejected = await run.binding.handler(escaped, .unmanaged)
        XCTAssertFalse(rejected.success)
        XCTAssertEqual(rejected.output, NativeLocalWorkerExecution.scopeDeniedOutput)
        XCTAssertEqual(lease.handlerCount, 0)

        let currentTasks = try await store.tasks()
        let current = try XCTUnwrap(currentTasks.first)
        XCTAssertEqual(current.phase, .running)
        XCTAssertEqual(current.attempt, 1)
    }

    func testRunCarriesOnlyImmutablePromptContextFromTheAdmittedTask() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let firstAttempt = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 2)
        let sourceDigest = try await store.resumeCheckpointDigest(
            taskID: task.id, attempt: firstAttempt.attempt, deliveredReceiptSequence: 0
        )
        let checkpoint = NativeLocalWorkerTaskStore.ResumeCheckpoint(
            taskID: task.id, attempt: firstAttempt.attempt, stage: "Read project instructions",
            deliveredReceiptSequence: 0, sourceDigest: sourceDigest,
            untrustedSummary: "The previous attempt stopped before any tool receipt.", createdAtMilliseconds: 3
        )
        try await store.saveResumeCheckpoint(checkpoint, now: 3)
        try await store.interrupt(taskID: task.id, attempt: firstAttempt.attempt,
                                  reason: "Provider stopped.", now: 4)

        let resumedTasks = try await store.tasks()
        let resumed = try XCTUnwrap(resumedTasks.first(where: { $0.id == task.id }))
        let lease = try fixture.lease(task: resumed)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let run = try await coordinator.start(taskID: task.id, revalidatedSelection: fixture.selection())

        XCTAssertEqual(run.attempt, 2)
        XCTAssertEqual(run.promptContext.taskID, task.id)
        XCTAssertEqual(run.promptContext.model, NativeLocalWorkerTaskStore.modelName)
        XCTAssertEqual(run.promptContext.brief, task.brief)
        XCTAssertEqual(run.promptContext.compactPlan, task.compactPlan)
        XCTAssertEqual(run.promptContext.allowedPaths, task.allowedPaths)
        XCTAssertEqual(run.promptContext.orderedToolNames, task.scopeSnapshot.toolNames)
        XCTAssertEqual(run.promptContext.declaredCommandIDs, [fixture.validationCommandID])
        XCTAssertNil(run.promptContext.priorResumeCheckpoint,
                     "An empty interrupted attempt cannot carry a stale manual checkpoint into a new run.")
    }

    func testMismatchedWorktreeDoesNotStartTaskAndDrainsLease() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        var mismatch = task.worktree
        mismatch = try .init(relativePath: mismatch.relativePath, repositoryIdentity: mismatch.repositoryIdentity,
                             rootIdentity: "other-worktree", baseHEAD: mismatch.baseHEAD,
                             branch: mismatch.branch, statusDigest: mismatch.statusDigest)
        let lease = try fixture.lease(task: task, worktree: mismatch)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))

        do {
            _ = try await coordinator.start(taskID: task.id, revalidatedSelection: fixture.selection())
            XCTFail("Expected stale worktree lease to be rejected")
        } catch let error as NativeLocalWorkerRunCoordinator.Failure {
            XCTAssertEqual(error, .staleWorktree)
        }
        XCTAssertEqual(lease.claimCount, 1)
        XCTAssertEqual(lease.validateCount, 1)
        XCTAssertEqual(lease.cancelCount, 1)
        XCTAssertEqual(lease.drainCount, 1)
        let retainedTasks = try await store.tasks()
        XCTAssertEqual(try XCTUnwrap(retainedTasks.first).phase, .ready)
    }

    func testCancellationRevokesBindingAndSettlesDurableTaskOnlyAfterLeaseDrain() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let run = try await coordinator.start(taskID: task.id, revalidatedSelection: fixture.selection())

        let cancelled = await coordinator.cancel(run: run, reason: "Test cancellation.")
        XCTAssertTrue(cancelled)
        XCTAssertEqual(lease.cancelCount, 1)
        XCTAssertEqual(lease.drainCount, 1)
        XCTAssertFalse(run.binding.publicationFence.authorize(grantID: fixture.runtimeGrantID))
        let storedTasks = try await store.tasks()
        let stored = try XCTUnwrap(storedTasks.first)
        XCTAssertEqual(stored.phase, .cancelled)
        XCTAssertEqual(stored.terminalReason, "Test cancellation.")
    }

    func testCancellationRequestKeepsTaskAndCheckoutOwnedUntilRuntimeSettles() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let run = try await coordinator.start(taskID: task.id, revalidatedSelection: fixture.selection())

        let requested = await coordinator.requestCancellation(run: run)
        XCTAssertTrue(requested)
        XCTAssertEqual(lease.cancelCount, 1)
        XCTAssertEqual(lease.drainCount, 0)
        let cancellingTasks = try await store.tasks()
        let cancelling = try XCTUnwrap(cancellingTasks.first)
        XCTAssertEqual(cancelling.phase, .cancelling)
        XCTAssertFalse(run.binding.publicationFence.authorize(grantID: fixture.runtimeGrantID))

        let settledCancellation = await coordinator.settleCancellation(
            run: run, reason: "Prepared runtime settled."
        )
        XCTAssertTrue(settledCancellation)
        XCTAssertEqual(lease.drainCount, 1)
        let settledTasks = try await store.tasks()
        let settled = try XCTUnwrap(settledTasks.first)
        XCTAssertEqual(settled.phase, .cancelled)
        XCTAssertEqual(settled.terminalReason, "Prepared runtime settled.")
    }

    func testCancellationDrainFailureQuarantinesRunUntilTheSameOwnerCanRetry() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task, drainResults: [false, true])
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let run = try await coordinator.start(taskID: task.id, revalidatedSelection: fixture.selection())

        let requested = await coordinator.requestCancellation(run: run)
        XCTAssertTrue(requested)
        let firstSettlement = await coordinator.settleCancellation(run: run, reason: "First drain did not settle.")
        XCTAssertFalse(firstSettlement)
        let quarantinedTasks = try await store.tasks()
        let quarantined = try XCTUnwrap(quarantinedTasks.first)
        XCTAssertEqual(quarantined.phase, .interrupted)
        XCTAssertTrue(quarantined.requiresNativeSettlement)
        XCTAssertFalse(run.binding.publicationFence.authorize(grantID: fixture.runtimeGrantID))

        do {
            _ = try await coordinator.start(taskID: task.id, revalidatedSelection: fixture.selection())
            XCTFail("A successor cannot start while an exact checkout remains quarantined.")
        } catch let error as NativeLocalWorkerRunCoordinator.Failure {
            XCTAssertEqual(error, .activeRun)
        }

        let retrySettlement = await coordinator.settleCancellation(run: run, reason: "Retry observed native settlement.")
        XCTAssertTrue(retrySettlement)
        XCTAssertEqual(lease.drainCount, 2)
        let settledTasks = try await store.tasks()
        let settled = try XCTUnwrap(settledTasks.first)
        XCTAssertEqual(settled.phase, .cancelled)
        XCTAssertFalse(settled.requiresNativeSettlement)
        XCTAssertEqual(settled.terminalReason, "Retry observed native settlement.")
    }

    func testSettlementRejectsOutOfOrderAndDuplicateCallsWhileCheckoutDrainIsLive() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let gate = DrainGate()
        let lease = try fixture.lease(task: task, drainGate: gate)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let run = try await coordinator.start(taskID: task.id, revalidatedSelection: fixture.selection())

        let outOfOrder = await coordinator.settleCancellation(run: run)
        XCTAssertFalse(outOfOrder, "A checkout cannot settle before cancellation owns the task.")
        let requested = await coordinator.requestCancellation(run: run)
        XCTAssertTrue(requested)

        let firstSettlement = Task {
            await coordinator.settleCancellation(run: run, reason: "First settlement.")
        }
        await gate.waitUntilDrainEntered()
        let duplicate = await coordinator.settleCancellation(run: run, reason: "Duplicate settlement.")
        XCTAssertFalse(duplicate, "A second caller must not drain or release this run.")
        do {
            _ = try await coordinator.start(taskID: task.id, revalidatedSelection: fixture.selection())
            XCTFail("A successor cannot start while the original checkout is draining")
        } catch let error as NativeLocalWorkerRunCoordinator.Failure {
            XCTAssertEqual(error, .activeRun)
        }

        await gate.releaseDrain()
        let settled = await firstSettlement.value
        XCTAssertTrue(settled)
        XCTAssertEqual(lease.drainCount, 1)
        let storedTasks = try await store.tasks()
        XCTAssertEqual(try XCTUnwrap(storedTasks.first).phase, .cancelled)
    }

    func testProviderFailureSettlementRejectsLateStopWhileCheckoutDrainIsLive() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let gate = DrainGate()
        let lease = try fixture.lease(task: task, drainGate: gate)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let run = try await coordinator.start(taskID: task.id, revalidatedSelection: fixture.selection())

        let interruption = Task {
            await coordinator.settleProviderFailure(
                run: run,
                reason: "Provider stream ended during the task."
            )
        }
        await gate.waitUntilDrainEntered()

        let lateStop = await coordinator.requestCancellation(run: run)
        XCTAssertFalse(lateStop, "The provider-failure settlement owns this private checkout.")
        let duringDrainTasks = try await store.tasks()
        let duringDrain = try XCTUnwrap(duringDrainTasks.first)
        XCTAssertEqual(duringDrain.phase, .interrupted)
        XCTAssertTrue(duringDrain.requiresNativeSettlement)
        XCTAssertEqual(duringDrain.cancelRequestedAtMilliseconds, 0)

        await gate.releaseDrain()
        let interruptionSettled = await interruption.value
        XCTAssertEqual(interruptionSettled, .resumable)
        let pausedTasks = try await store.tasks()
        let paused = try XCTUnwrap(pausedTasks.first)
        XCTAssertEqual(paused.phase, .pausedNeedsRevalidation)
        XCTAssertFalse(paused.requiresNativeSettlement)
        XCTAssertEqual(lease.cancelCount, 1)
        XCTAssertEqual(lease.drainCount, 1)
    }

    func testUserPauseSettlesToFreshRevalidationWithoutTerminalCancel() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let run = try await coordinator.start(taskID: task.id, revalidatedSelection: fixture.selection())

        let disposition = await coordinator.settlePause(run: run)

        XCTAssertEqual(disposition, .paused)
        XCTAssertEqual(lease.cancelCount, 1)
        XCTAssertEqual(lease.drainCount, 1)
        XCTAssertFalse(run.binding.publicationFence.authorize(grantID: fixture.runtimeGrantID))
        let pausedTasks = try await store.tasks()
        let paused = try XCTUnwrap(pausedTasks.first)
        XCTAssertEqual(paused.phase, .pausedNeedsRevalidation)
        XCTAssertEqual(paused.terminalReason, "Paused by the user. Revalidate before resuming.")
        XCTAssertEqual(paused.cancelRequestedAtMilliseconds, 0,
                       "Pause must not masquerade as a terminal user cancellation.")
        XCTAssertFalse(paused.requiresNativeSettlement)
    }

    func testUserPauseRejectsLateStopWhileExactCheckoutIsDraining() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let gate = DrainGate()
        let lease = try fixture.lease(task: task, drainGate: gate)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let run = try await coordinator.start(taskID: task.id, revalidatedSelection: fixture.selection())

        let pause = Task { await coordinator.settlePause(run: run) }
        await gate.waitUntilDrainEntered()
        let lateStop = await coordinator.requestCancellation(run: run)
        XCTAssertFalse(lateStop,
                       "A late Stop must not replace a user Pause already draining this exact checkout.")
        let duringDrainTasks = try await store.tasks()
        let duringDrain = try XCTUnwrap(duringDrainTasks.first)
        XCTAssertEqual(duringDrain.phase, .interrupted)
        XCTAssertEqual(duringDrain.cancelRequestedAtMilliseconds, 0)
        XCTAssertTrue(duringDrain.requiresNativeSettlement)

        await gate.releaseDrain()
        let pauseDisposition = await pause.value
        XCTAssertEqual(pauseDisposition, .paused)
        let pausedTasks = try await store.tasks()
        XCTAssertEqual(try XCTUnwrap(pausedTasks.first).phase, .pausedNeedsRevalidation)
    }

    func testUserPauseWithUnsettledCheckoutRemainsQuarantined() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task, drainResults: [false])
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let run = try await coordinator.start(taskID: task.id, revalidatedSelection: fixture.selection())

        let pauseDisposition = await coordinator.settlePause(run: run)
        XCTAssertEqual(pauseDisposition, .unavailable)
        let interruptedTasks = try await store.tasks()
        let interrupted = try XCTUnwrap(interruptedTasks.first)
        XCTAssertEqual(interrupted.phase, .interrupted)
        XCTAssertTrue(interrupted.requiresNativeSettlement)
        XCTAssertFalse(run.binding.publicationFence.authorize(grantID: fixture.runtimeGrantID))
        do {
            _ = try await coordinator.start(taskID: task.id, revalidatedSelection: fixture.selection())
            XCTFail("A successor cannot resume while user Pause cleanup remains unresolved.")
        } catch let error as NativeLocalWorkerRunCoordinator.Failure {
            XCTAssertEqual(error, .activeRun)
        }
    }

    func testProviderFailureWithUnsettledCheckoutRemainsQuarantined() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task, drainResults: [false])
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let run = try await coordinator.start(taskID: task.id, revalidatedSelection: fixture.selection())

        let disposition = await coordinator.settleProviderFailure(
            run: run,
            reason: "Provider stream ended but checkout cleanup is unresolved."
        )
        XCTAssertEqual(disposition, .unavailable)
        let storedTasks = try await store.tasks()
        let interrupted = try XCTUnwrap(storedTasks.first)
        XCTAssertEqual(interrupted.phase, .interrupted)
        XCTAssertTrue(interrupted.requiresNativeSettlement)
        XCTAssertFalse(run.binding.publicationFence.authorize(grantID: fixture.runtimeGrantID))
        do {
            _ = try await coordinator.start(taskID: task.id, revalidatedSelection: fixture.selection())
            XCTFail("A successor cannot start while provider-failure cleanup is unresolved.")
        } catch let error as NativeLocalWorkerRunCoordinator.Failure {
            XCTAssertEqual(error, .activeRun)
        }
    }

    func testReservesStartBeforeAWorktreeLeaseCanSuspend() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task)
        let gate = AdmissionGate()
        let service = GatedLeaseService(lease: lease, gate: gate)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: service)

        let first = Task { try await coordinator.start(taskID: task.id, revalidatedSelection: fixture.selection()) }
        await gate.waitUntilEntered()

        do {
            _ = try await coordinator.start(taskID: task.id, revalidatedSelection: fixture.selection())
            XCTFail("A second Start must fail before minting another checkout lease.")
        } catch let error as NativeLocalWorkerRunCoordinator.Failure {
            XCTAssertEqual(error, .activeRun)
        }
        let requestsWhileBlocked = await service.requests()
        XCTAssertEqual(requestsWhileBlocked, 1)

        await gate.release()
        let run = try await first.value
        XCTAssertEqual(run.taskID, task.id)
        let finalRequests = await service.requests()
        XCTAssertEqual(finalRequests, 1)
    }

    func testWorkerRequestUsesOnlyAdmittedQwenContextAndPrivateBinding() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let model = try await modelSnapshot(kind: .litellm, apiKey: "worker-api-key-no-prompt")
        let supervisor = NativeRuntimeProcessSupervisor(locator: StaticNativeRuntimeExecutableLocator(
            location: .init(executableURL: URL(fileURLWithPath: "/unused"))
        ))
        let owner = NativeLocalWorkerRuntimeOwner(coordinator: coordinator, supervisor: supervisor)

        let preparation = try await owner.prepare(
            taskID: task.id,
            revalidatedSelection: fixture.selection(),
            model: model,
            liveProof: nil
        )
        let run = preparation.run
        let request = preparation.request

        XCTAssertEqual(request.provider, model.configuration.provider)
        XCTAssertEqual(request.apiKey, model.configuration.apiKey)
        XCTAssertEqual(request.maximumOutputTokens, 8_192)
        XCTAssertEqual(request.maximumTurnOutputTokens, NativeRuntimeGenerateRequest.defaultMaximumTurnOutputTokens)
        XCTAssertEqual(request.inferenceProfile, .localWorker)
        XCTAssertEqual(request.contextPolicy?.capacityTokens, 16_384)
        XCTAssertEqual(request.contextPolicy?.outputReserveTokens, 8_192)
        XCTAssertEqual(preparation.budget.evidence, .conservativeFallback)
        XCTAssertEqual(preparation.budget.resolution.capacity.source, .fallback)
        XCTAssertEqual(request.workspace, run.binding.configuration)
        XCTAssertNil(request.fileAssistance)
        XCTAssertNil(request.subscriptionConnectionID)
        XCTAssertNil(request.browserBinding)
        XCTAssertTrue(request.prompt.contains(task.brief))
        XCTAssertTrue(request.prompt.contains(fixture.validationCommandID))
        XCTAssertFalse(request.prompt.contains(task.validationCommands[0].command))
        XCTAssertFalse(request.prompt.contains(task.worktree.branch))
        XCTAssertFalse(request.prompt.contains(task.project.grantID))
        XCTAssertFalse(request.prompt.contains(fixture.runtimeGrantID))
        XCTAssertFalse(request.prompt.contains(try XCTUnwrap(model.configuration.apiKey)))
        XCTAssertEqual(preparation.modelConfigurationRevision, model.revision)
        XCTAssertEqual(preparation.preparedRun.requestID, request.requestID)
    }

    func testLiveConfirmedQwenCapacityUsesExactMeasuredLimitInWorkerRequest() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let model = try await modelSnapshot(
            kind: .litellm,
            apiKey: "worker-api-key-no-prompt",
            advertisedContextLimit: 32_768
        )
        let proof = try NativeModelContextLiveProof(
            kind: .litellm,
            baseURL: model.connection.baseURL,
            modelID: NativeLocalWorkerTaskStore.modelName,
            serverObservedInputTokens: 24_500,
            requestedOutputTokens: 8_192,
            preservedBoundaryMarkers: true
        )
        let supervisor = NativeRuntimeProcessSupervisor(locator: StaticNativeRuntimeExecutableLocator(
            location: .init(executableURL: URL(fileURLWithPath: "/unused"))
        ))
        let owner = NativeLocalWorkerRuntimeOwner(coordinator: coordinator, supervisor: supervisor)

        let preparation = try await owner.prepare(
            taskID: task.id,
            revalidatedSelection: fixture.selection(),
            model: model,
            liveProof: proof
        )

        XCTAssertEqual(preparation.budget.evidence, .liveConfirmed)
        XCTAssertEqual(preparation.budget.advertisedContextLimit, 32_768)
        XCTAssertEqual(preparation.budget.confirmedContextLimit, 32_692)
        XCTAssertEqual(preparation.request.contextPolicy?.capacityTokens, 32_692)
        XCTAssertEqual(preparation.request.contextPolicy?.outputReserveTokens, 8_192)
        XCTAssertEqual(preparation.request.maximumOutputTokens, 8_192)
        XCTAssertEqual(preparation.budget.effectiveInputTokens, 16_384)
        XCTAssertEqual(preparation.request.workspace, preparation.run.binding.configuration)
        XCTAssertNil(preparation.request.browserBinding)
        XCTAssertNil(preparation.request.subscriptionConnectionID)
    }

    func testManualQwenCapacityWithoutLiveProofKeepsFallbackWorkerRequest() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let model = try await modelSnapshot(
            kind: .litellm,
            apiKey: "worker-api-key-no-prompt",
            customContextLimit: 32_768
        )
        let supervisor = NativeRuntimeProcessSupervisor(locator: StaticNativeRuntimeExecutableLocator(
            location: .init(executableURL: URL(fileURLWithPath: "/unused"))
        ))
        let owner = NativeLocalWorkerRuntimeOwner(coordinator: coordinator, supervisor: supervisor)

        let preparation = try await owner.prepare(
            taskID: task.id,
            revalidatedSelection: fixture.selection(),
            model: model,
            liveProof: nil
        )

        XCTAssertEqual(preparation.budget.evidence, .conservativeFallback)
        XCTAssertNil(preparation.budget.confirmedContextLimit)
        XCTAssertEqual(preparation.request.contextPolicy?.capacityTokens, 16_384)
        XCTAssertEqual(preparation.budget.effectiveInputTokens, 6_144)
        XCTAssertEqual(preparation.request.workspace, preparation.run.binding.configuration)
        XCTAssertNil(preparation.request.browserBinding)
        XCTAssertNil(preparation.request.subscriptionConnectionID)
    }

    func testLiveConfirmedManualQwenCapacityAdmitsWorkerRequest() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let model = try await modelSnapshot(
            kind: .litellm,
            apiKey: "worker-api-key-no-prompt",
            customContextLimit: 32_768
        )
        let proof = try NativeModelContextLiveProof(
            kind: .litellm,
            baseURL: model.connection.baseURL,
            modelID: NativeLocalWorkerTaskStore.modelName,
            serverObservedInputTokens: 24_500,
            requestedOutputTokens: 8_192,
            preservedBoundaryMarkers: true
        )
        let supervisor = NativeRuntimeProcessSupervisor(locator: StaticNativeRuntimeExecutableLocator(
            location: .init(executableURL: URL(fileURLWithPath: "/unused"))
        ))
        let owner = NativeLocalWorkerRuntimeOwner(coordinator: coordinator, supervisor: supervisor)

        let preparation = try await owner.prepare(
            taskID: task.id,
            revalidatedSelection: fixture.selection(),
            model: model,
            liveProof: proof
        )

        XCTAssertEqual(preparation.budget.evidence, .liveConfirmed)
        XCTAssertNil(preparation.budget.advertisedContextLimit)
        XCTAssertEqual(preparation.budget.confirmedContextLimit, 32_692)
        XCTAssertEqual(preparation.request.contextPolicy?.capacityTokens, 32_692)
        XCTAssertEqual(preparation.request.contextPolicy?.outputReserveTokens, 8_192)
        XCTAssertEqual(preparation.request.maximumOutputTokens, 8_192)
        XCTAssertEqual(preparation.budget.effectiveInputTokens, 16_384)
        XCTAssertEqual(preparation.request.workspace, preparation.run.binding.configuration)
        XCTAssertNil(preparation.request.browserBinding)
        XCTAssertNil(preparation.request.subscriptionConnectionID)
    }

    func testWorkerPreparationFailureCancelsAndSettlesTheRetainedCheckout() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let model = try await modelSnapshot(kind: .ollama, apiKey: "worker-api-key-no-prompt")
        let supervisor = NativeRuntimeProcessSupervisor(locator: StaticNativeRuntimeExecutableLocator(
            location: .init(executableURL: URL(fileURLWithPath: "/unused"))
        ))
        let owner = NativeLocalWorkerRuntimeOwner(coordinator: coordinator, supervisor: supervisor)

        do {
            _ = try await owner.prepare(
                taskID: task.id,
                revalidatedSelection: fixture.selection(),
                model: model,
                liveProof: nil,
            )
            XCTFail("Only the exact Qwen LiteLLM model may prepare a Local Worker.")
        } catch {}
        XCTAssertEqual(lease.cancelCount, 1)
        XCTAssertEqual(lease.drainCount, 1)
        let storedTasks = try await store.tasks()
        let stored = try XCTUnwrap(storedTasks.first)
        XCTAssertEqual(stored.phase, .cancelled)
        XCTAssertEqual(stored.terminalReason, "Local Worker model admission failed before execution.")
    }

    func testContextWithdrawalDuringPreparationRefusesStartAndSettlesExactCheckout() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let tasks = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await tasks.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task)
        let gate = AdmissionGate()
        let coordinator = NativeLocalWorkerRunCoordinator(store: tasks,
            worktrees: GatedLeaseService(lease: lease, gate: gate))
        let models = try await modelStore(kind: .litellm, apiKey: "fixture-admission-key", customContextLimit: 131_072)
        _ = try await models.measureQwenWorkerContext()
        let configuration = try await models.chatConfiguration(for: .litellm)
        let reservation = try await models.reserveLocalWorkerRunConfiguration()
        XCTAssertNotNil(reservation.snapshot.liveContextProof)
        let runtime = CapturingRuntimePreparer()
        let owner = NativeLocalWorkerRuntimeOwner(coordinator: coordinator, supervisor: runtime)
        let pending = Task {
            try await owner.prepare(taskID: task.id, revalidatedSelection: fixture.selection(),
                model: reservation.snapshot, liveProof: reservation.snapshot.liveContextProof)
        }
        await gate.waitUntilEntered()
        let withdrawn = try await models.invalidateContextProof(for: configuration)
        XCTAssertTrue(withdrawn)
        await gate.release()
        let preparation = try await pending.value
        XCTAssertEqual(preparation.budget.evidence, .liveConfirmed)
        do {
            try await owner.start(preparation)
            XCTFail("A context withdrawal during preparation must prevent provider admission")
        } catch {}
        XCTAssertEqual(runtime.startCount, 0)
        let settled = await owner.cancelAndDrain(taskID: task.id)
        XCTAssertTrue(settled)
        XCTAssertEqual(runtime.cancelCount, 1)
        XCTAssertEqual(runtime.acknowledgeCount, 1)
        XCTAssertEqual(lease.cancelCount, 1)
        XCTAssertEqual(lease.drainCount, 1)
        await models.releaseLocalWorkerRunConfiguration(reservation)
        let stored = try await tasks.tasks()
        XCTAssertEqual(stored.first?.phase, .cancelled)
    }

    func testWithdrawalAfterAdmissionPreservesCapturedRequestAndStopCleanup() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let tasks = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await tasks.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task)
        let coordinator = NativeLocalWorkerRunCoordinator(store: tasks, worktrees: LeaseService(lease: lease))
        let models = try await modelStore(kind: .litellm, apiKey: "fixture-admitted-key", customContextLimit: 131_072)
        _ = try await models.measureQwenWorkerContext()
        let configuration = try await models.chatConfiguration(for: .litellm)
        let reservation = try await models.reserveLocalWorkerRunConfiguration()
        XCTAssertNotNil(reservation.snapshot.liveContextProof)
        let runtime = CapturingRuntimePreparer(events: [.accepted], holdOpen: true)
        let owner = NativeLocalWorkerRuntimeOwner(coordinator: coordinator, supervisor: runtime)
        let preparation = try await owner.prepare(taskID: task.id, revalidatedSelection: fixture.selection(),
            model: reservation.snapshot, liveProof: reservation.snapshot.liveContextProof)
        XCTAssertEqual(preparation.budget.evidence, .liveConfirmed)
        let capturedPolicy = preparation.request.contextPolicy
        try await owner.start(preparation)
        await fulfillment(of: [runtime.started], timeout: 5)
        let withdrawn = try await models.invalidateContextProof(for: configuration)
        XCTAssertTrue(withdrawn)
        await models.releaseLocalWorkerRunConfiguration(reservation)
        XCTAssertEqual(preparation.request.contextPolicy, capturedPolicy)
        XCTAssertEqual(runtime.startCount, 1)
        XCTAssertEqual(runtime.cancelCount, 0)
        let settled = await owner.cancelAndDrain(taskID: task.id)
        XCTAssertTrue(settled)
        XCTAssertEqual(runtime.cancelCount, 1)
        XCTAssertEqual(runtime.acknowledgeCount, 1)
        XCTAssertEqual(lease.cancelCount, 1)
        XCTAssertEqual(lease.drainCount, 1)
    }

    func testObservedContextRejectionWithdrawsProofBeforeUnknownCleanupOrFailedAcknowledgment() async throws {
        for acknowledged in [true, false] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let tasks = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
            let task = try await tasks.create(fixture.draft(), now: 1)
            let lease = try fixture.lease(task: task)
            let coordinator = NativeLocalWorkerRunCoordinator(store: tasks, worktrees: LeaseService(lease: lease))
            let models = try await modelStore(kind: .litellm, apiKey: "fixture-worker-rejection", customContextLimit: 131_072)
            _ = try await models.measureQwenWorkerContext()
            let configuration = try await models.chatConfiguration(for: .litellm)
            let reservation = try await models.reserveLocalWorkerRunConfiguration()
            let gate = PreparedCleanupGate()
            let runtime = ProviderFailureRuntimePreparer(cleanupGate: gate,
                error: .runtimeFailure(code: "provider-context-exceeded", message: "synthetic"), events: [.accepted],
                cleanupResult: acknowledged ? .ownershipUnknown : .settled, acknowledged: acknowledged)
            let owner = NativeLocalWorkerRuntimeOwner(coordinator: coordinator, supervisor: runtime)
            let preparation = try await owner.prepare(taskID: task.id, revalidatedSelection: fixture.selection(),
                model: reservation.snapshot, liveProof: reservation.snapshot.liveContextProof)
            let completed = expectation(description: "quarantined worker completion")
            try await owner.start(preparation, completionSink: { completion in
                if case .quarantined = completion { completed.fulfill() }
            }, contextRejected: {
                _ = try? await models.invalidateContextProof(for: configuration)
            })
            await gate.waitUntilEntered()
            let source = try await models.chatConfiguration(for: .litellm).contextCapacity?.source
            XCTAssertNotEqual(source, .liveProven)
            XCTAssertEqual(lease.drainCount, 0, "Route withdrawal must not claim physical checkout settlement")
            await gate.release()
            await fulfillment(of: [completed], timeout: 5)
            let finalSource = try await models.chatConfiguration(for: .litellm).contextCapacity?.source
            XCTAssertNotEqual(finalSource, .liveProven)
            await models.releaseLocalWorkerRunConfiguration(reservation)
        }
    }

    func testCancellingAnUnstartedPreparationSettlesItsExactReservation() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let model = try await modelSnapshot(kind: .litellm, apiKey: "worker-api-key-no-prompt")
        let supervisor = NativeRuntimeProcessSupervisor(locator: StaticNativeRuntimeExecutableLocator(
            location: .init(executableURL: URL(fileURLWithPath: "/unused"))
        ))
        let owner = NativeLocalWorkerRuntimeOwner(coordinator: coordinator, supervisor: supervisor)

        let preparation = try await owner.prepare(
            taskID: task.id,
            revalidatedSelection: fixture.selection(),
            model: model,
            liveProof: nil
        )
        XCTAssertEqual(lease.cancelCount, 0)
        XCTAssertEqual(lease.drainCount, 0)

        let cancelled = await owner.cancel(taskID: task.id)
        XCTAssertTrue(cancelled)
        XCTAssertEqual(lease.cancelCount, 1)
        XCTAssertEqual(lease.drainCount, 1)
        let tasks = try await store.tasks()
        let stored = try XCTUnwrap(tasks.first)
        XCTAssertEqual(stored.phase, .cancelled)

        do {
            try await owner.start(preparation)
            XCTFail("A settled reservation must not be replayed after cancellation.")
        } catch {}
    }

    func testStartedProviderFailurePausesForFreshRevalidationAfterSettlingTheRetainedCheckout() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let model = try await modelSnapshot(kind: .litellm, apiKey: "worker-api-key-no-prompt")
        let supervisor = NativeRuntimeProcessSupervisor(locator: StaticNativeRuntimeExecutableLocator(
            location: .init(executableURL: URL(fileURLWithPath: "/unused"))
        ))
        let owner = NativeLocalWorkerRuntimeOwner(coordinator: coordinator, supervisor: supervisor)
        let preparation = try await owner.prepare(
            taskID: task.id,
            revalidatedSelection: fixture.selection(),
            model: model,
            liveProof: nil
        )

        try await owner.start(preparation)
        var paused: NativeLocalWorkerTaskStore.Task?
        for _ in 0..<200 {
            let tasks = try await store.tasks()
            if let candidate = tasks.first, candidate.phase == .pausedNeedsRevalidation {
                paused = candidate
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(paused?.phase, .pausedNeedsRevalidation)
        XCTAssertEqual(paused?.cancelRequestedAtMilliseconds, 0,
                       "A provider failure must not masquerade as a user Stop.")
        XCTAssertFalse(paused?.requiresNativeSettlement ?? true)
        XCTAssertNil(paused?.terminalEvidence)
        XCTAssertEqual(lease.cancelCount, 1)
        XCTAssertEqual(lease.drainCount, 1)
    }

    func testProviderFailureAfterAcceptanceReportsResumableLifecycleWithoutProviderDetails() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let cleanupGate = PreparedCleanupGate()
        let completion = CompletionRecorder()
        let owner = NativeLocalWorkerRuntimeOwner(
            coordinator: coordinator,
            supervisor: ProviderFailureRuntimePreparer(cleanupGate: cleanupGate, events: [.accepted])
        )
        let model = try await modelSnapshot(kind: .litellm, apiKey: "worker-api-key-no-prompt")
        let preparation = try await owner.prepare(
            taskID: task.id,
            revalidatedSelection: fixture.selection(),
            model: model,
            liveProof: nil
        )

        try await owner.start(preparation, completionSink: { value in
            await completion.record(value)
        })
        await cleanupGate.waitUntilEntered()
        await cleanupGate.release()

        var observed: NativeLocalWorkerRuntimeOwner.Completion?
        for _ in 0..<200 {
            observed = await completion.value()
            if observed != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .resumable(let diagnostic)? = observed else {
            return XCTFail("A settled provider failure must be resumable.")
        }
        XCTAssertEqual(diagnostic, .afterAcceptance(.runtimeStopped))
        XCTAssertEqual(diagnostic.runtimeLogMessage,
                       "Local runtime stopped after accepting the prepared task.")
        let tasks = try await store.tasks()
        let stored = try XCTUnwrap(tasks.first)
        XCTAssertEqual(stored.phase, .pausedNeedsRevalidation)
        XCTAssertFalse(stored.requiresNativeSettlement)
    }

    /// An accepted run whose event stream ends normally without a terminal
    /// `completed` is an incomplete provider output, not a generic runtime
    /// stop. The retained checkout must still drain into fresh revalidation.
    func testAcceptedStreamEndingWithoutCompletionReportsIncompleteProviderOutput() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let cleanupGate = PreparedCleanupGate()
        let completion = CompletionRecorder()
        let owner = NativeLocalWorkerRuntimeOwner(
            coordinator: coordinator,
            supervisor: EndOfStreamRuntimePreparer(cleanupGate: cleanupGate, events: [.accepted])
        )
        let model = try await modelSnapshot(kind: .litellm, apiKey: "worker-api-key-no-prompt")
        let preparation = try await owner.prepare(
            taskID: task.id,
            revalidatedSelection: fixture.selection(),
            model: model,
            liveProof: nil
        )

        try await owner.start(preparation, completionSink: { value in
            await completion.record(value)
        })
        await cleanupGate.waitUntilEntered()
        await cleanupGate.release()

        var observed: NativeLocalWorkerRuntimeOwner.Completion?
        for _ in 0..<200 {
            observed = await completion.value()
            if observed != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .resumable(let diagnostic)? = observed else {
            return XCTFail("An accepted incomplete provider output must remain resumable.")
        }
        XCTAssertEqual(diagnostic, .afterAcceptance(.providerOutputIncomplete))
        XCTAssertNotEqual(diagnostic, .afterAcceptance(.runtimeStopped))
        XCTAssertEqual(diagnostic.runtimeLogMessage,
                       "Qwen stopped before completing the task response.")
        XCTAssertEqual(diagnostic.recoveryLogMessage,
                       "Qwen connection ended. Revalidate the task before resuming.")
        XCTAssertFalse(diagnostic.runtimeLogMessage.contains("worker-api-key-no-prompt"))
        XCTAssertFalse(diagnostic.recoveryLogMessage.contains("worker-api-key-no-prompt"))
        let tasks = try await store.tasks()
        let stored = try XCTUnwrap(tasks.first)
        XCTAssertEqual(stored.phase, .pausedNeedsRevalidation)
        XCTAssertFalse(stored.requiresNativeSettlement)
    }

    /// The pre-acceptance classification is deliberately unchanged: a stream
    /// that ends before the bundled runtime accepted the task never produced
    /// provider output to call incomplete.
    func testUnacceptedStreamEndingWithoutCompletionKeepsRuntimeStoppedDiagnostic() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let cleanupGate = PreparedCleanupGate()
        let completion = CompletionRecorder()
        let owner = NativeLocalWorkerRuntimeOwner(
            coordinator: coordinator,
            supervisor: EndOfStreamRuntimePreparer(cleanupGate: cleanupGate, events: [])
        )
        let model = try await modelSnapshot(kind: .litellm, apiKey: "worker-api-key-no-prompt")
        let preparation = try await owner.prepare(
            taskID: task.id,
            revalidatedSelection: fixture.selection(),
            model: model,
            liveProof: nil
        )

        try await owner.start(preparation, completionSink: { value in
            await completion.record(value)
        })
        await cleanupGate.waitUntilEntered()
        await cleanupGate.release()

        var observed: NativeLocalWorkerRuntimeOwner.Completion?
        for _ in 0..<200 {
            observed = await completion.value()
            if observed != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .resumable(let diagnostic)? = observed else {
            return XCTFail("A pre-acceptance stream end must remain resumable.")
        }
        XCTAssertEqual(diagnostic, .beforeAcceptance(.runtimeStopped))
        XCTAssertEqual(diagnostic.runtimeLogMessage,
                       "Local Worker runtime stopped before Qwen began.")
        XCTAssertEqual(diagnostic.recoveryLogMessage,
                       "Revalidate the Local Worker task and try again.")
        XCTAssertFalse(diagnostic.runtimeLogMessage.contains("worker-api-key-no-prompt"))
        XCTAssertFalse(diagnostic.recoveryLogMessage.contains("worker-api-key-no-prompt"))
        let tasks = try await store.tasks()
        let stored = try XCTUnwrap(tasks.first)
        XCTAssertEqual(stored.phase, .pausedNeedsRevalidation)
        XCTAssertFalse(stored.requiresNativeSettlement)
    }

    func testAcceptedProviderFailuresKeepOnlyFixedDiagnostics() async throws {
        let cases: [(code: String, expected: NativeLocalWorkerRuntimeOwner.ResumableDiagnostic,
                     runtimeLog: String)] = [
            ("provider-context-exceeded", .afterAcceptance(.providerContextExceeded),
             "Qwen stopped because this Local Worker task exceeded the model context limit."),
            ("provider-request-rejected", .afterAcceptance(.providerRequestRejected),
             "Qwen rejected this Local Worker request. Check OpenAI-compatible tool calling for the selected model."),
            ("provider-tool-schema-rejected", .afterAcceptance(.providerToolSchemaRejected),
             "Qwen rejected the workspace tool schemas for this Local Worker task."),
            ("provider-tool-choice-rejected", .afterAcceptance(.providerToolChoiceRejected),
             "Qwen rejected the Local Worker tool-choice settings."),
            ("provider-prompt-rejected", .afterAcceptance(.providerPromptRejected),
             "Qwen rejected the Local Worker task instructions before a workspace action."),
            ("provider-tool-use-unavailable", .afterAcceptance(.providerToolUseUnavailable),
             "Qwen finished this Local Worker task without using a granted workspace tool."),
            ("provider-output-incomplete", .afterAcceptance(.providerOutputIncomplete),
             "Qwen stopped before completing the task response."),
            ("provider-output-budget-exhausted", .afterAcceptance(.providerOutputBudgetExhausted),
             "Local Worker stopped further model calls because this generation's output allowance was exhausted."),
            ("provider-output-budget-overrun", .afterAcceptance(.providerOutputBudgetOverrun),
             "The provider reported output beyond its reserved request allowance, so Local Worker stopped further model calls."),
            ("provider-response-invalid", .afterAcceptance(.providerResponseInvalid),
             "Qwen returned an unsupported or invalid response after accepting the task."),
            ("tool-call-invalid", .afterAcceptance(.toolCallInvalid),
             "Qwen returned an invalid or incomplete workspace tool call."),
            ("workspace-call-budget-exhausted", .afterAcceptance(.workspaceCallBudgetExhausted),
             "Qwen used all \(NativeWorkspaceToolLimits.maximumCalls) allowed workspace actions for this task."),
            ("tool-call-identity-invalid", .afterAcceptance(.toolCallIdentityInvalid),
             "Qwen returned a workspace tool call without a valid granted tool identity."),
            ("tool-call-arguments-invalid", .afterAcceptance(.toolCallArgumentsInvalid),
             "Qwen returned invalid arguments for a granted workspace tool."),
            ("provider-unavailable", .afterAcceptance(.providerUnavailable),
             "The local model server returned an error after accepting this Local Worker task."),
            ("provider-unreachable", .afterAcceptance(.providerUnreachable),
             "Local Worker lost its model-server connection after accepting the task."),
            ("provider-failure", .afterAcceptance(.providerFailure),
             "The local model provider could not complete this Local Worker task after accepting it."),
            ("Provider-Output-Incomplete?api_key=must-not-escape", .afterAcceptance(.runtimeStopped),
             "Local runtime stopped after accepting the prepared task.")
        ]

        for fixtureCase in cases {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
            let task = try await store.create(fixture.draft(), now: 1)
            let lease = try fixture.lease(task: task)
            let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
            let cleanupGate = PreparedCleanupGate()
            let completion = CompletionRecorder()
            let owner = NativeLocalWorkerRuntimeOwner(
                coordinator: coordinator,
                supervisor: ProviderFailureRuntimePreparer(
                    cleanupGate: cleanupGate,
                    error: .runtimeFailure(
                        code: fixtureCase.code,
                        message: "https://private.example/token must not be persisted"
                    ),
                    events: [.accepted]
                )
            )
            let model = try await modelSnapshot(kind: .litellm, apiKey: "worker-api-key-no-prompt")
            let preparation = try await owner.prepare(
                taskID: task.id,
                revalidatedSelection: fixture.selection(),
                model: model,
                liveProof: nil
            )

            try await owner.start(preparation, completionSink: { value in
                await completion.record(value)
            })
            await cleanupGate.waitUntilEntered()
            await cleanupGate.release()

            var observed: NativeLocalWorkerRuntimeOwner.Completion?
            for _ in 0..<200 {
                observed = await completion.value()
                if observed != nil { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            guard case .resumable(let diagnostic)? = observed else {
                return XCTFail("An accepted provider failure must remain resumable.")
            }
            XCTAssertEqual(diagnostic, fixtureCase.expected)
            XCTAssertEqual(diagnostic.runtimeLogMessage, fixtureCase.runtimeLog)
            let expectedRecovery: String
            switch fixtureCase.expected {
            case .afterAcceptance(.workspaceCallBudgetExhausted):
                expectedRecovery = "Review recorded activity, then resume with fresh project authorization."
            case .afterAcceptance(.providerOutputBudgetExhausted), .afterAcceptance(.providerOutputBudgetOverrun):
                expectedRecovery = "Review recorded actions, then revalidate the task before resuming."
            default:
                expectedRecovery = "Qwen connection ended. Revalidate the task before resuming."
            }
            XCTAssertEqual(diagnostic.recoveryLogMessage, expectedRecovery)
            XCTAssertFalse(diagnostic.runtimeLogMessage.contains("private.example"))
            XCTAssertFalse(diagnostic.runtimeLogMessage.contains("must-not-escape"))
            XCTAssertFalse(diagnostic.recoveryLogMessage.contains("private.example"))
            XCTAssertFalse(diagnostic.recoveryLogMessage.contains("must-not-escape"))
            let tasks = try await store.tasks()
            let stored = try XCTUnwrap(tasks.first)
            XCTAssertEqual(stored.phase, .pausedNeedsRevalidation)
            XCTAssertFalse(stored.requiresNativeSettlement)
            XCTAssertEqual(stored.terminalReason, fixtureCase.runtimeLog)
        }
    }

    func testProviderFailureBeforeAcceptanceReportsSafeLocalSetupRecovery() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let cleanupGate = PreparedCleanupGate()
        let completion = CompletionRecorder()
        let owner = NativeLocalWorkerRuntimeOwner(
            coordinator: coordinator,
            supervisor: ProviderFailureRuntimePreparer(
                cleanupGate: cleanupGate,
                error: .runtimeFailure(code: "invalid-request", message: "must not escape")
            )
        )
        let model = try await modelSnapshot(kind: .litellm, apiKey: "worker-api-key-no-prompt")
        let preparation = try await owner.prepare(
            taskID: task.id,
            revalidatedSelection: fixture.selection(),
            model: model,
            liveProof: nil
        )

        try await owner.start(preparation, completionSink: { value in
            await completion.record(value)
        })
        await cleanupGate.waitUntilEntered()
        await cleanupGate.release()

        var observed: NativeLocalWorkerRuntimeOwner.Completion?
        for _ in 0..<200 {
            observed = await completion.value()
            if observed != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .resumable(let diagnostic)? = observed else {
            return XCTFail("A safe pre-acceptance failure must remain resumable.")
        }
        XCTAssertEqual(diagnostic, .beforeAcceptance(.requestRejected))
        XCTAssertEqual(diagnostic.runtimeLogMessage,
                       "Local Worker request was rejected before Qwen began.")
        XCTAssertEqual(diagnostic.recoveryLogMessage,
                       "Revalidate the Local Worker task and try again.")
        XCTAssertFalse(diagnostic.runtimeLogMessage.contains("must not escape"))
        let tasks = try await store.tasks()
        let stored = try XCTUnwrap(tasks.first)
        XCTAssertEqual(stored.phase, .pausedNeedsRevalidation)
        XCTAssertFalse(stored.requiresNativeSettlement)
    }

    func testMalformedRuntimeFailureQuarantinesInsteadOfCreatingAResumableTask() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let cleanupGate = PreparedCleanupGate()
        let owner = NativeLocalWorkerRuntimeOwner(
            coordinator: coordinator,
            supervisor: ProviderFailureRuntimePreparer(
                cleanupGate: cleanupGate,
                error: .malformedResponse
            )
        )
        let model = try await modelSnapshot(kind: .litellm, apiKey: "worker-api-key-no-prompt")
        let preparation = try await owner.prepare(
            taskID: task.id,
            revalidatedSelection: fixture.selection(),
            model: model,
            liveProof: nil
        )

        try await owner.start(preparation)
        await cleanupGate.waitUntilEntered()
        await cleanupGate.release()

        var interrupted: NativeLocalWorkerTaskStore.Task?
        for _ in 0..<200 {
            let tasks = try await store.tasks()
            if let candidate = tasks.first, candidate.phase == .interrupted {
                interrupted = candidate
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(interrupted?.phase, .interrupted)
        XCTAssertTrue(interrupted?.requiresNativeSettlement ?? false)
        XCTAssertEqual(lease.cancelCount, 1)
        XCTAssertEqual(lease.drainCount, 0)
        do {
            _ = try await coordinator.start(taskID: task.id, revalidatedSelection: fixture.selection())
            XCTFail("A malformed runtime response must retain the exact checkout for review.")
        } catch let error as NativeLocalWorkerRunCoordinator.Failure {
            XCTAssertEqual(error, .activeRun)
        }
    }

    func testStopWinsWhenProviderFailureCleanupIsStillDraining() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let cleanupGate = PreparedCleanupGate()
        let owner = NativeLocalWorkerRuntimeOwner(
            coordinator: coordinator,
            supervisor: ProviderFailureRuntimePreparer(cleanupGate: cleanupGate)
        )
        let model = try await modelSnapshot(kind: .litellm, apiKey: "worker-api-key-no-prompt")
        let preparation = try await owner.prepare(
            taskID: task.id,
            revalidatedSelection: fixture.selection(),
            model: model,
            liveProof: nil
        )

        try await owner.start(preparation)
        await cleanupGate.waitUntilEntered()
        let stopped = await owner.cancel(taskID: task.id)
        XCTAssertTrue(stopped)
        await cleanupGate.release()

        var cancelled: NativeLocalWorkerTaskStore.Task?
        for _ in 0..<200 {
            let tasks = try await store.tasks()
            if let candidate = tasks.first, candidate.phase == .cancelled {
                cancelled = candidate
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(cancelled?.phase, .cancelled)
        XCTAssertFalse(cancelled?.requiresNativeSettlement ?? true)
        XCTAssertEqual(lease.cancelCount, 1)
        XCTAssertEqual(lease.drainCount, 1)
    }

    func testProviderFailureJoinsAnInFlightStopAdmissionBeforeSettling() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let cancelGate = CancelGate()
        let lease = try fixture.lease(task: task, cancelGate: cancelGate)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let cleanupGate = PreparedCleanupGate()
        let owner = NativeLocalWorkerRuntimeOwner(
            coordinator: coordinator,
            supervisor: ProviderFailureRuntimePreparer(cleanupGate: cleanupGate)
        )
        let model = try await modelSnapshot(kind: .litellm, apiKey: "worker-api-key-no-prompt")
        let preparation = try await owner.prepare(
            taskID: task.id,
            revalidatedSelection: fixture.selection(),
            model: model,
            liveProof: nil
        )

        try await owner.start(preparation)
        await cleanupGate.waitUntilEntered()
        let stop = Task { await owner.cancel(taskID: task.id) }
        await cancelGate.waitUntilCancelEntered()
        await cleanupGate.release()
        await cancelGate.releaseCancel()
        let stopAccepted = await stop.value
        XCTAssertTrue(stopAccepted)

        var cancelled: NativeLocalWorkerTaskStore.Task?
        for _ in 0..<200 {
            let tasks = try await store.tasks()
            if let candidate = tasks.first, candidate.phase == .cancelled {
                cancelled = candidate
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(cancelled?.phase, .cancelled)
        XCTAssertFalse(cancelled?.requiresNativeSettlement ?? true)
        XCTAssertEqual(lease.cancelCount, 1)
        XCTAssertEqual(lease.drainCount, 1)
    }

    func testCompletedRuntimeJoinsAnInFlightStopAdmissionBeforeSettling() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let cancelGate = CancelGate()
        let lease = try fixture.lease(task: task, cancelGate: cancelGate)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let cleanupGate = PreparedCleanupGate()
        let owner = NativeLocalWorkerRuntimeOwner(
            coordinator: coordinator,
            supervisor: CompletedRuntimePreparer(cleanupGate: cleanupGate)
        )
        let model = try await modelSnapshot(kind: .litellm, apiKey: "worker-api-key-no-prompt")
        let preparation = try await owner.prepare(
            taskID: task.id,
            revalidatedSelection: fixture.selection(),
            model: model,
            liveProof: nil
        )

        try await owner.start(preparation)
        await cleanupGate.waitUntilEntered()
        let stop = Task { await owner.cancel(taskID: task.id) }
        await cancelGate.waitUntilCancelEntered()
        await cleanupGate.release()
        await cancelGate.releaseCancel()
        let stopAccepted = await stop.value
        XCTAssertTrue(stopAccepted)

        var cancelled: NativeLocalWorkerTaskStore.Task?
        for _ in 0..<200 {
            let tasks = try await store.tasks()
            if let candidate = tasks.first, candidate.phase == .cancelled {
                cancelled = candidate
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(cancelled?.phase, .cancelled)
        XCTAssertFalse(cancelled?.requiresNativeSettlement ?? true)
        XCTAssertEqual(lease.cancelCount, 1)
        XCTAssertEqual(lease.drainCount, 1)
    }

    func testProviderFailurePreservesDeliveredCheckpointForFreshRevalidation() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let run = try await coordinator.start(taskID: task.id, revalidatedSelection: fixture.selection())
        let bridge = try XCTUnwrap(run.binding.publicationBridge)
        let mutation = NativeWorkspaceToolCall(
            callID: UUID().uuidString.lowercased(), grantID: fixture.runtimeGrantID,
            toolName: "replaceFile",
            arguments: .init(path: "Sources/App.swift", text: "after\n", expectedHash: fixture.digest("before\n"))
        )
        let result = NativeWorkspaceToolResult(
            success: true,
            output: String(decoding: try JSONSerialization.data(withJSONObject: [
                "path": "Sources/App.swift",
                "byteCount": 6,
                "sha256": fixture.digest("after\n"),
                "recoveryPath": ".fusion-agent-recovery-aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
                "status": "written-and-verified",
            ], options: [.sortedKeys]), as: UTF8.self),
            publicationFence: run.binding.publicationFence
        )
        let receipt = try await bridge.commit(mutation, result, false)
        try await bridge.resolve(receipt, .delivered)

        let disposition = await coordinator.settleProviderFailure(
            run: run,
            reason: "LiteLLM stream ended after a delivered mutation."
        )
        XCTAssertEqual(disposition, .resumable)

        let storedTasks = try await store.tasks()
        let paused = try XCTUnwrap(storedTasks.first)
        XCTAssertEqual(paused.phase, .pausedNeedsRevalidation)
        XCTAssertFalse(paused.requiresNativeSettlement)
        XCTAssertEqual(paused.receipts.count, 1)
        XCTAssertEqual(paused.receipts.first?.delivery, .delivered)
        let pausedCheckpoint = try XCTUnwrap(paused.resumeCheckpoint)
        XCTAssertEqual(pausedCheckpoint.evidenceVersion, .taskHistoryV2)
        XCTAssertEqual(pausedCheckpoint.receiptCount, 1)
        XCTAssertEqual(pausedCheckpoint.deliveredReceiptSequence, 1)
        XCTAssertEqual(lease.cancelCount, 1)
        XCTAssertEqual(lease.drainCount, 1)

        let resumed = try await coordinator.start(taskID: task.id, revalidatedSelection: fixture.selection())
        XCTAssertEqual(resumed.attempt, 2)
        let admittedCheckpoint = try XCTUnwrap(resumed.promptContext.priorResumeCheckpoint)
        XCTAssertEqual(admittedCheckpoint.evidenceVersion, .taskHistoryV2)
        XCTAssertEqual(admittedCheckpoint.attempt, resumed.attempt)
        XCTAssertEqual(admittedCheckpoint.receiptCount, 1)
        XCTAssertEqual(admittedCheckpoint.deliveredReceiptSequence, 0,
                       "Admission rebinds prior task history to the new attempt before building PromptContext.")
        XCTAssertNotEqual(admittedCheckpoint, pausedCheckpoint,
                          "PromptContext must use the checkpoint from the admitted task, not the pre-lease snapshot.")
        XCTAssertTrue(admittedCheckpoint.untrustedSummary.contains("Sources/App.swift"))
        XCTAssertTrue(resumed.promptContext.hasDeliveredMutation)
        XCTAssertEqual(resumed.promptContext.pendingValidationCommandIDs, [fixture.validationCommandID])
        XCTAssertEqual(resumed.promptContext.mode, .execute,
                       "A mutation without a passing declared validation must retain project tools.")
    }

    func testCompletionOnlyHistoryResumeOmitsWorkspaceAndFinalizesWithoutNewReceipts() async throws {
        let setup = try await makeCompletionOnlyResumeSetup()
        defer { setup.fixture.remove() }
        let pausedCheckpoint = try XCTUnwrap(setup.paused.resumeCheckpoint)
        XCTAssertEqual(pausedCheckpoint.evidenceVersion, .taskHistoryV2)
        XCTAssertEqual(pausedCheckpoint.deliveredReceiptSequence, 2)
        XCTAssertEqual(pausedCheckpoint.receiptCount, 2)

        let runtime = CapturingRuntimePreparer()
        let owner = NativeLocalWorkerRuntimeOwner(coordinator: setup.coordinator, supervisor: runtime)
        let model = try await modelSnapshot(kind: .litellm, apiKey: "worker-api-key-no-prompt")
        let preparation = try await owner.prepare(
            taskID: setup.task.id,
            revalidatedSelection: setup.fixture.selection(),
            model: model,
            liveProof: nil
        )

        XCTAssertEqual(preparation.run.attempt, 2)
        let admittedCheckpoint = try XCTUnwrap(preparation.run.promptContext.priorResumeCheckpoint)
        XCTAssertEqual(admittedCheckpoint.evidenceVersion, .taskHistoryV2)
        XCTAssertEqual(admittedCheckpoint.deliveredReceiptSequence, 0)
        XCTAssertEqual(admittedCheckpoint.receiptCount, 2)
        XCTAssertTrue(preparation.run.promptContext.hasDeliveredMutation)
        XCTAssertEqual(preparation.run.promptContext.pendingValidationCommandIDs, [])
        XCTAssertNil(preparation.request.workspace)
        XCTAssertNil(preparation.request.inferenceProfile)
        XCTAssertFalse(preparation.run.binding.publicationFence.authorize(
            grantID: setup.fixture.runtimeGrantID
        ))
        XCTAssertTrue(
            preparation.request.prompt.contains("No project tools are available in this completion-only turn.")
        )
        XCTAssertEqual(runtime.prepareCount, 1)
        XCTAssertTrue(runtime.workspaceBindingWasNil)

        let finalization = try await setup.coordinator.beginFinalization(run: preparation.run)
        XCTAssertEqual(finalization.evidenceVersion, .taskHistoryV2)
        XCTAssertEqual(finalization.deliveredReceiptSequence, 0)
        XCTAssertEqual(finalization.receiptCount, 2)
        let terminal = await setup.coordinator.settleFinalization(
            run: preparation.run,
            finalization: finalization,
            git: try setup.fixture.gitEvidence(for: setup.task),
            untrustedNarrative: "Completion-only history was finalized without another workspace action."
        )
        let completed = try XCTUnwrap(terminal)
        XCTAssertEqual(completed.phase, .completed)
        XCTAssertEqual(completed.receipts, setup.priorReceipts)
        XCTAssertEqual(completed.receipts.map(\.attempt), [1, 1])
        XCTAssertFalse(completed.receipts.contains(where: { $0.attempt == 2 }))
    }

    func testCompletionOnlyHistoryResumeRejectsLengthCompletionWithoutNewReceipts() async throws {
        try await assertCompletionOnlyCompletionRejected(
            text: "Partial final summary.",
            finishReason: "length",
            expectedDiagnostic: .afterAcceptance(.providerOutputIncomplete)
        )
    }

    func testCompletionOnlyHistoryResumeRejectsEmptyStopCompletionWithoutNewReceipts() async throws {
        try await assertCompletionOnlyCompletionRejected(
            text: " \n\t ",
            finishReason: "stop",
            expectedDiagnostic: .afterAcceptance(.providerResponseInvalid)
        )
    }

    func testCallBudgetFailureCheckpointsTwentyFourDeliveredReceiptsForManualFreshResume() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let run = try await coordinator.start(taskID: task.id, revalidatedSelection: fixture.selection())
        let bridge = try XCTUnwrap(run.binding.publicationBridge)
        let text = "x"
        let digest = fixture.digest(text)

        for _ in 1...NativeWorkspaceToolLimits.maximumCalls {
            let path = "README.md"
            let call = NativeWorkspaceToolCall(
                callID: UUID().uuidString.lowercased(), grantID: fixture.runtimeGrantID,
                toolName: "readFile", arguments: .init(path: path)
            )
            let result = NativeWorkspaceToolResult(
                success: true,
                output: String(decoding: try JSONSerialization.data(withJSONObject: [
                    "path": path, "text": text, "byteCount": 1, "sha256": digest,
                ], options: [.sortedKeys]), as: UTF8.self),
                publicationFence: run.binding.publicationFence
            )
            let receipt = try await bridge.commit(call, result, false)
            try await bridge.resolve(receipt, .delivered)
        }

        let reason = NativeLocalWorkerRuntimeOwner.ResumableDiagnostic
            .afterAcceptance(.workspaceCallBudgetExhausted).runtimeLogMessage
        let disposition = await coordinator.settleProviderFailure(run: run, reason: reason)
        XCTAssertEqual(disposition, .resumable)

        let storedTasks = try await store.tasks()
        let paused = try XCTUnwrap(storedTasks.first)
        XCTAssertEqual(paused.phase, .pausedNeedsRevalidation)
        XCTAssertEqual(paused.terminalReason, reason)
        XCTAssertEqual(paused.receipts.count, NativeWorkspaceToolLimits.maximumCalls)
        XCTAssertTrue(paused.receipts.allSatisfy { $0.delivery == .delivered })
        let checkpoint = try XCTUnwrap(paused.resumeCheckpoint)
        XCTAssertEqual(checkpoint.evidenceVersion, .taskHistoryV2)
        XCTAssertEqual(checkpoint.receiptCount, NativeWorkspaceToolLimits.maximumCalls)
        XCTAssertEqual(checkpoint.deliveredReceiptSequence, NativeWorkspaceToolLimits.maximumCalls)
        XCTAssertEqual(paused.attempt, 1, "The fixed call-limit outcome must not create a replay attempt.")

        let resumed = try await coordinator.start(taskID: task.id, revalidatedSelection: fixture.selection())
        XCTAssertEqual(resumed.attempt, 2, "Only explicit fresh revalidation may start the next attempt.")
        let rebound = try XCTUnwrap(resumed.promptContext.priorResumeCheckpoint)
        XCTAssertEqual(rebound.evidenceVersion, .taskHistoryV2)
        XCTAssertEqual(rebound.receiptCount, NativeWorkspaceToolLimits.maximumCalls)
        XCTAssertEqual(rebound.deliveredReceiptSequence, 0,
                       "Prior receipts are descriptive task history, never a new-attempt replay grant.")
    }

    func testTerminalSettlementDrainsTheExactLeaseBeforeReceiptDerivedCommit() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let run = try await coordinator.start(taskID: task.id, revalidatedSelection: fixture.selection())
        let finalization = try await coordinator.beginFinalization(run: run)
        let git = try fixture.gitEvidence(for: task)

        let terminal = await coordinator.settleFinalization(
            run: run,
            finalization: finalization,
            git: git,
            untrustedNarrative: "The model summary is presentation only."
        )

        let committed = try XCTUnwrap(terminal)
        XCTAssertEqual(lease.drainCount, 1)
        XCTAssertEqual(committed.phase, .failed,
                       "The store, not the model, fails this task because its declared check has no passing host receipt.")
        XCTAssertEqual(committed.terminalEvidence?.finalization, finalization)
        XCTAssertEqual(committed.handoff.untrustedNarrative, "The model summary is presentation only.")
    }

    func testFailedFinalEvidenceSettlesIntoFreshRevalidationOnlyAfterExactDrain() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let run = try await coordinator.start(taskID: task.id, revalidatedSelection: fixture.selection())
        _ = try await coordinator.beginFinalization(run: run)

        let settled = await coordinator.settleFinalizationFailure(
            run: run,
            reason: "Local Worker final Git evidence could not be captured (checkoutUnavailable). Revalidate before retrying."
        )

        XCTAssertTrue(settled)
        XCTAssertEqual(lease.cancelCount, 1)
        XCTAssertEqual(lease.drainCount, 1)
        let pausedTasks = try await store.tasks()
        let paused = try XCTUnwrap(pausedTasks.first)
        XCTAssertEqual(paused.phase, .pausedNeedsRevalidation)
        XCTAssertFalse(paused.requiresNativeSettlement)
        XCTAssertTrue(paused.terminalReason.contains("final Git evidence"))
        // This fixture has no delivered tool receipts to checkpoint. A real
        // interrupted run with receipts may retain a resume checkpoint; either
        // form remains gated by fresh project revalidation.
        XCTAssertNil(paused.resumeCheckpoint)
    }

    func testFailedFinalEvidenceRetainsQuarantineWhenExactDrainCannotBeProven() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task, drainResults: [false])
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let run = try await coordinator.start(taskID: task.id, revalidatedSelection: fixture.selection())
        _ = try await coordinator.beginFinalization(run: run)

        let settled = await coordinator.settleFinalizationFailure(
            run: run,
            reason: "Local Worker final Git evidence could not be captured (cleanupIncomplete). Revalidate before retrying."
        )

        XCTAssertFalse(settled)
        XCTAssertEqual(lease.cancelCount, 1)
        XCTAssertEqual(lease.drainCount, 1)
        let retainedTasks = try await store.tasks()
        let retained = try XCTUnwrap(retainedTasks.first)
        XCTAssertEqual(retained.phase, .interrupted)
        XCTAssertTrue(retained.requiresNativeSettlement)
        XCTAssertTrue(retained.terminalReason.contains("final Git evidence"))
    }

    func testV2DeliveredReadMutationCommandReadReceiptsDriveCompletedFinalization() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let run = try await coordinator.start(taskID: task.id, revalidatedSelection: fixture.selection())
        let bridge = try XCTUnwrap(run.binding.publicationBridge)

        func result(_ object: [String: Any]) throws -> NativeWorkspaceToolResult {
            .init(success: true,
                  output: String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self),
                  publicationFence: run.binding.publicationFence)
        }

        let firstRead = NativeWorkspaceToolCall(
            callID: UUID().uuidString.lowercased(), grantID: fixture.runtimeGrantID,
            toolName: "readFile", arguments: .init(path: "README.md")
        )
        let mutation = NativeWorkspaceToolCall(
            callID: UUID().uuidString.lowercased(), grantID: fixture.runtimeGrantID,
            toolName: "replaceFile",
            arguments: .init(path: "Sources/App.swift", text: "after\n", expectedHash: fixture.digest("before\n"))
        )
        let command = NativeWorkspaceToolCall(
            callID: UUID().uuidString.lowercased(), grantID: fixture.runtimeGrantID,
            toolName: "runCommand", arguments: .init(path: ".", commandID: fixture.validationCommandID)
        )
        let finalRead = NativeWorkspaceToolCall(
            callID: UUID().uuidString.lowercased(), grantID: fixture.runtimeGrantID,
            toolName: "readFile", arguments: .init(path: "Sources/App.swift")
        )
        let steps: [(call: NativeWorkspaceToolCall, result: NativeWorkspaceToolResult, executed: Bool)] = [
            (firstRead, try result(["path": "README.md", "text": "before\n", "byteCount": 7, "sha256": fixture.digest("before\n")]), false),
            (mutation, try result(["path": "Sources/App.swift", "byteCount": 6, "sha256": fixture.digest("after\n"), "recoveryPath": ".fusion-agent-recovery-aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", "status": "written-and-verified"]), false),
            (command, try result(["status": "completed", "output": "Declared check passed.\n", "exitCode": 0, "truncated": false, "timedOut": false, "cancelled": false, "launched": true, "cleanupIncomplete": false, "workspaceChanged": false, "message": "Declared check passed."]), true),
            (finalRead, try result(["path": "Sources/App.swift", "text": "after\n", "byteCount": 6, "sha256": fixture.digest("after\n")]), false),
        ]

        var references: [NativeLocalWorkerTaskStore.ReceiptReference] = []
        for step in steps {
            references.append(try await bridge.commit(step.call, step.result, step.executed))
        }
        XCTAssertEqual(references.map(\.sequence), [1, 2, 3, 4])

        do {
            _ = try await coordinator.beginFinalization(run: run)
            XCTFail("Pending Local Worker receipts must block receipt-derived finalization.")
        } catch {}

        for reference in references {
            try await bridge.resolve(reference, .delivered)
        }
        let finalization = try await coordinator.beginFinalization(run: run)
        XCTAssertEqual(finalization.deliveredReceiptSequence, 4)

        let terminal = await coordinator.settleFinalization(
            run: run,
            finalization: finalization,
            git: try fixture.gitEvidence(for: task),
            untrustedNarrative: "Model prose does not determine Local Worker completion."
        )
        let committed = try XCTUnwrap(terminal)
        XCTAssertEqual(lease.drainCount, 1)
        XCTAssertEqual(committed.phase, .completed)
        XCTAssertFalse(committed.requiresNativeSettlement)
        XCTAssertEqual(committed.terminalEvidence?.finalization, finalization)
        XCTAssertEqual(committed.handoff.unresolved, [])
        XCTAssertEqual(committed.handoff.changedFiles.map(\.path), ["Sources/App.swift"])
        XCTAssertEqual(committed.handoff.commandResults.map(\.sequence), [3])
        XCTAssertTrue(committed.handoff.commandResults.first?.passed == true)
    }

    func testLateCancellationCannotRevokeAFinalizationReservedCheckout() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 1)
        let lease = try fixture.lease(task: task)
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: LeaseService(lease: lease))
        let run = try await coordinator.start(taskID: task.id, revalidatedSelection: fixture.selection())
        let finalization = try await coordinator.beginFinalization(run: run)

        let finalizing = await coordinator.isFinalizing(run: run)
        let lateCancellationAccepted = await coordinator.requestCancellation(run: run)
        XCTAssertTrue(finalizing)
        XCTAssertFalse(lateCancellationAccepted,
                       "Finalization owns the retained checkout once its receipt prefix is reserved.")
        XCTAssertEqual(lease.cancelCount, 0)
        XCTAssertEqual(lease.drainCount, 0)

        let terminal = await coordinator.settleFinalization(
            run: run,
            finalization: finalization,
            git: try fixture.gitEvidence(for: task),
            untrustedNarrative: "Finalization completed after a rejected late cancellation."
        )

        XCTAssertNotNil(terminal)
        XCTAssertEqual(lease.cancelCount, 0)
        XCTAssertEqual(lease.drainCount, 1)
    }

    private struct CompletionOnlyResumeSetup {
        let fixture: Fixture
        let store: NativeLocalWorkerTaskStore
        let task: NativeLocalWorkerTaskStore.Task
        let coordinator: NativeLocalWorkerRunCoordinator
        let paused: NativeLocalWorkerTaskStore.Task
        let priorReceipts: [NativeLocalWorkerTaskStore.Receipt]
        let resumedLease: Fixture.Lease
    }

    private func makeCompletionOnlyResumeSetup() async throws -> CompletionOnlyResumeSetup {
        let fixture = try Fixture()
        do {
            let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
            let task = try await store.create(fixture.draft(), now: 1)
            let firstLease = try fixture.lease(task: task)
            let resumedLease = try fixture.lease(task: task)
            let coordinator = NativeLocalWorkerRunCoordinator(
                store: store,
                worktrees: SequenceLeaseService(leases: [firstLease, resumedLease])
            )
            let firstRun = try await coordinator.start(
                taskID: task.id,
                revalidatedSelection: fixture.selection()
            )
            let bridge = try XCTUnwrap(firstRun.binding.publicationBridge)

            func result(_ object: [String: Any]) throws -> NativeWorkspaceToolResult {
                .init(
                    success: true,
                    output: String(
                        decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
                        as: UTF8.self
                    ),
                    publicationFence: firstRun.binding.publicationFence
                )
            }

            let mutation = NativeWorkspaceToolCall(
                callID: UUID().uuidString.lowercased(),
                grantID: fixture.runtimeGrantID,
                toolName: "replaceFile",
                arguments: .init(
                    path: "Sources/App.swift",
                    text: "after\n",
                    expectedHash: fixture.digest("before\n")
                )
            )
            let command = NativeWorkspaceToolCall(
                callID: UUID().uuidString.lowercased(),
                grantID: fixture.runtimeGrantID,
                toolName: "runCommand",
                arguments: .init(path: ".", commandID: fixture.validationCommandID)
            )
            let mutationReceipt = try await bridge.commit(
                mutation,
                try result([
                    "path": "Sources/App.swift",
                    "byteCount": 6,
                    "sha256": fixture.digest("after\n"),
                    "recoveryPath": ".fusion-agent-recovery-aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
                    "status": "written-and-verified",
                ]),
                false
            )
            try await bridge.resolve(mutationReceipt, .delivered)
            let commandReceipt = try await bridge.commit(
                command,
                try result([
                    "status": "completed",
                    "output": "Declared check passed.\n",
                    "exitCode": 0,
                    "truncated": false,
                    "timedOut": false,
                    "cancelled": false,
                    "launched": true,
                    "cleanupIncomplete": false,
                    "workspaceChanged": false,
                    "message": "Declared check passed.",
                ]),
                true
            )
            try await bridge.resolve(commandReceipt, .delivered)

            let disposition = await coordinator.settleProviderFailure(
                run: firstRun,
                reason: "LiteLLM stream ended after delivering the declared validation result."
            )
            XCTAssertEqual(disposition, .resumable)
            let pausedTasks = try await store.tasks()
            let paused = try XCTUnwrap(pausedTasks.first)
            return CompletionOnlyResumeSetup(
                fixture: fixture,
                store: store,
                task: task,
                coordinator: coordinator,
                paused: paused,
                priorReceipts: paused.receipts,
                resumedLease: resumedLease
            )
        } catch {
            fixture.remove()
            throw error
        }
    }

    private func assertCompletionOnlyCompletionRejected(
        text: String,
        finishReason: String,
        expectedDiagnostic: NativeLocalWorkerRuntimeOwner.ResumableDiagnostic
    ) async throws {
        let setup = try await makeCompletionOnlyResumeSetup()
        defer { setup.fixture.remove() }
        let completion = CompletionRecorder()
        let runtime = CapturingRuntimePreparer(events: [
            .accepted,
            .completed(text: text, finishReason: finishReason, usage: nil),
        ])
        let owner = NativeLocalWorkerRuntimeOwner(
            coordinator: setup.coordinator,
            supervisor: runtime
        )
        let model = try await modelSnapshot(kind: .litellm, apiKey: "worker-api-key-no-prompt")
        let preparation = try await owner.prepare(
            taskID: setup.task.id,
            revalidatedSelection: setup.fixture.selection(),
            model: model,
            liveProof: nil
        )

        XCTAssertEqual(preparation.run.attempt, 2)
        XCTAssertEqual(preparation.run.promptContext.mode, .finalizeFromHistory)
        XCTAssertEqual(preparation.request.maximumTurnOutputTokens,
            NativeRuntimeGenerateRequest.defaultMaximumTurnOutputTokens)
        XCTAssertNil(preparation.request.workspace)
        XCTAssertNil(preparation.request.inferenceProfile)
        XCTAssertTrue(runtime.workspaceBindingWasNil)

        try await owner.start(preparation, completionSink: { value in
            await completion.record(value)
        })

        var observed: NativeLocalWorkerRuntimeOwner.Completion?
        for _ in 0..<200 {
            observed = await completion.value()
            if observed != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .resumable(let diagnostic)? = observed else {
            return XCTFail("An invalid completion-only response must remain resumable.")
        }
        XCTAssertEqual(diagnostic, expectedDiagnostic)

        let storedTasks = try await setup.store.tasks()
        let stored = try XCTUnwrap(storedTasks.first)
        XCTAssertEqual(stored.phase, .pausedNeedsRevalidation)
        XCTAssertFalse(stored.requiresNativeSettlement)
        XCTAssertEqual(stored.receipts, setup.priorReceipts)
        XCTAssertEqual(stored.receipts.map(\.attempt), [1, 1])
        XCTAssertFalse(stored.receipts.contains(where: { $0.attempt == 2 }))
        XCTAssertEqual(setup.resumedLease.cancelCount, 1)
        XCTAssertEqual(setup.resumedLease.drainCount, 1)
    }

    private func modelSnapshot(
        kind: NativeLocalProviderKind,
        apiKey: String,
        customContextLimit: Int? = nil,
        advertisedContextLimit: Int? = nil
    ) async throws -> NativeModelRunConfigurationSnapshot {
        let store = try await modelStore(kind: kind, apiKey: apiKey,
            customContextLimit: customContextLimit, advertisedContextLimit: advertisedContextLimit)
        return try await store.reserveLocalWorkerRunConfiguration(for: kind).snapshot
    }

    private func modelStore(
        kind: NativeLocalProviderKind,
        apiKey: String,
        customContextLimit: Int? = nil,
        advertisedContextLimit: Int? = nil
    ) async throws -> NativeModelConnectionStore {
        let discovered = advertisedContextLimit.map {
            [NativeDiscoveredModel(id: NativeLocalWorkerTaskStore.modelName, contextLimit: $0)]
        } ?? []
        let store = await MainActor.run {
            NativeModelConnectionStore(
                preferences: LocalWorkerModelPreferences(),
                vault: LocalWorkerModelCredentialVault(),
                catalog: LocalWorkerModelCatalog(discovered: discovered),
                contextProbe: LocalWorkerModelProofProbe()
            )
        }
        await store.load()
        let endpoint = kind == .litellm ? "http://127.0.0.1:31031/v1" : "http://127.0.0.1:11434"
        if advertisedContextLimit != nil {
            _ = try await store.discoveredModels(
                kind: kind,
                baseURL: endpoint,
                apiKeyUpdate: .replace(apiKey)
            )
        }
        try await store.save(
            kind: kind,
            baseURL: endpoint,
            modelID: NativeLocalWorkerTaskStore.modelName,
            customContextLimit: customContextLimit,
            advertisedContextLimit: advertisedContextLimit,
            apiKeyUpdate: .replace(apiKey)
        )
        return store
    }

    private final class LeaseService: NativeLocalWorkerWorktreeServing, @unchecked Sendable {
        let lease: Fixture.Lease
        init(lease: Fixture.Lease) { self.lease = lease }
        func worktreeLease(task: NativeLocalWorkerTaskStore.Task,
                           selection: ProjectSelectionContext) async throws -> any NativeLocalWorkerWorktreeLease {
            lease
        }
    }

    private final class SequenceLeaseService: NativeLocalWorkerWorktreeServing, @unchecked Sendable {
        private let lock = NSLock()
        private var leases: [Fixture.Lease]

        init(leases: [Fixture.Lease]) {
            self.leases = leases
        }

        func worktreeLease(task: NativeLocalWorkerTaskStore.Task,
                           selection: ProjectSelectionContext) async throws -> any NativeLocalWorkerWorktreeLease {
            try lock.withLock {
                guard !leases.isEmpty else { throw NativeLocalWorkerRunCoordinator.Failure.unavailable }
                return leases.removeFirst()
            }
        }
    }

    private actor GatedLeaseService: NativeLocalWorkerWorktreeServing {
        let lease: Fixture.Lease
        let gate: AdmissionGate
        private var count = 0

        init(lease: Fixture.Lease, gate: AdmissionGate) {
            self.lease = lease
            self.gate = gate
        }

        func worktreeLease(task: NativeLocalWorkerTaskStore.Task,
                           selection: ProjectSelectionContext) async throws -> any NativeLocalWorkerWorktreeLease {
            count += 1
            await gate.enter()
            await gate.waitForRelease()
            return lease
        }

        func requests() -> Int { count }
    }

    private struct Fixture {
        let root: URL
        let projectGrantID = ProjectGrantID(UUID(uuidString: "11111111-1111-1111-1111-111111111111")!)
        let runtimeGrantID = "12345678-1234-1234-1234-123456789abc"
        let profileID = LocalProfileID(UUID(uuidString: "22222222-2222-2222-2222-222222222222")!)
        let rootIdentity = try! ProjectFileIdentity(bytes: Data([1, 2, 3, 4]))
        let validationCommandID = "cccccccc-cccc-4ccc-8ccc-cccccccccccc"
        let currentSelection: ProjectSelectionContext

        init() throws {
            root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("FusionLocalWorkerCoordinator-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            guard chmod(root.path, 0o700) == 0 else { throw POSIXError(.EPERM) }
            currentSelection = .init(requestID: UUID(), windowID: UUID(), profileID: profileID,
                                     grantID: projectGrantID, grantRevision: 1, rootIdentity: rootIdentity,
                                     displayName: "Project", persistence: .sessionOnly)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        func digest(_ text: String) -> String {
            SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        }

        func gitEvidence(for task: NativeLocalWorkerTaskStore.Task) throws -> NativeLocalWorkerGitEvidence.Evidence {
            let statusBytes = Data("# branch.oid \(task.worktree.baseHEAD)\0# branch.head \(task.worktree.branch)\0".utf8)
            let status = try GitStatusParser.parse(statusBytes)
            let diff = Data()
            return .init(
                head: task.worktree.baseHEAD,
                status: status,
                statusBytes: statusBytes,
                diff: diff,
                digest: NativeLocalWorkerGitEvidence.evidenceDigest(status: statusBytes, diff: diff)
            )
        }

        func selection() -> ProjectSelectionContext { currentSelection }

        func draft() throws -> NativeLocalWorkerTaskStore.Draft {
            try .init(
                brief: "Read, update, and verify the isolated checkout.",
                compactPlan: "Use native receipts and report only durable evidence.",
                allowedPaths: ["README.md", "Sources/App.swift"],
                validationCommands: ["swift test --filter NativeLocalWorkerRunCoordinatorTests"],
                validationCommandIDs: [validationCommandID],
                project: try .init(selection: selection()),
                worktree: .init(relativePath: ".", repositoryIdentity: "repository", rootIdentity: "worktree",
                                baseHEAD: String(repeating: "a", count: 40), branch: "codex/local-worker-coordinator",
                                statusDigest: String(repeating: "b", count: 64)),
                scope: .init(toolNames: ["readFile", "replaceFile", "runCommand"], approvalMode: "fullAccess")
            )
        }

        func lease(task: NativeLocalWorkerTaskStore.Task,
                   worktree: NativeLocalWorkerTaskStore.WorktreeSnapshot? = nil,
                   cancelGate: CancelGate? = nil,
                   drainGate: DrainGate? = nil,
                   drainResults: [Bool] = []) throws -> Lease {
            try Lease(taskID: task.id, selection: selection(), worktree: worktree ?? task.worktree,
                      binding: binding(), cancelGate: cancelGate, drainGate: drainGate, drainResults: drainResults)
        }

        func binding() throws -> NativeWorkspaceRunBinding {
            let configuration = try NativeWorkspaceConfiguration(
                grantID: runtimeGrantID,
                tools: ["readFile", "replaceFile", "runCommand"],
                projectName: "Project",
                declaredCommandIDs: [validationCommandID]
            )
            return try NativeWorkspaceRunBinding(configuration: configuration) { _, _ in
                .init(success: false, output: "Fixture host should not run for a denied call.")
            }
        }

        fileprivate final class Lease: NativeLocalWorkerWorktreeLease, @unchecked Sendable {
            final class HandlerRecorder: @unchecked Sendable {
                private let lock = NSLock()
                private var calls = 0
                func record() { lock.withLock { calls += 1 } }
                var count: Int { lock.withLock { calls } }
            }

            let taskID: UUID
            let selection: ProjectSelectionContext
            let worktree: NativeLocalWorkerTaskStore.WorktreeSnapshot
            let projectRevalidation: NativeLocalWorkerTaskStore.ProjectSnapshot.Revalidation
            let binding: NativeWorkspaceRunBinding
            let cancelGate: CancelGate?
            let drainGate: DrainGate?
            private let handlerRecorder = HandlerRecorder()
            private let lock = NSLock()
            private var claims = 0, validations = 0, bindings = 0, cancellations = 0, drains = 0
            private var pendingDrainResults: [Bool]

            init(taskID: UUID, selection: ProjectSelectionContext,
                 worktree: NativeLocalWorkerTaskStore.WorktreeSnapshot,
                 binding: NativeWorkspaceRunBinding, cancelGate: CancelGate?, drainGate: DrainGate?, drainResults: [Bool]) throws {
                self.taskID = taskID; self.selection = selection; self.worktree = worktree
                // Test leases model the normal exact-device path. Recovered
                // evidence is minted only by the production source verifier.
                let project = try NativeLocalWorkerTaskStore.ProjectSnapshot(selection: selection)
                self.projectRevalidation = try XCTUnwrap(
                    project.exactRevalidation(taskID: taskID, selection)
                )
                self.cancelGate = cancelGate
                self.drainGate = drainGate
                pendingDrainResults = drainResults
                let configuration = binding.configuration
                let recorder = handlerRecorder
                self.binding = try NativeWorkspaceRunBinding(configuration: configuration) { _, _ in
                    recorder.record()
                    return .init(success: false, output: "Fixture host should not run for a denied call.")
                }
            }

            var claimCount: Int { lock.withLock { claims } }
            var validateCount: Int { lock.withLock { validations } }
            var bindingCount: Int { lock.withLock { bindings } }
            var cancelCount: Int { lock.withLock { cancellations } }
            var drainCount: Int { lock.withLock { drains } }
            var handlerCount: Int { handlerRecorder.count }

            func claim() async throws { lock.withLock { claims += 1 } }
            func validate() async throws { lock.withLock { validations += 1 } }
            func workspaceBinding() async throws -> NativeWorkspaceRunBinding {
                lock.withLock { bindings += 1 }
                return binding
            }
            func captureFinalGitEvidence() async -> NativeLocalWorkerGitEvidence.Outcome {
                .failed(.gitExecutionFailed)
            }
            func cancel() async {
                lock.withLock { cancellations += 1 }
                await cancelGate?.waitForCancel()
            }
            func drain() async -> Bool {
                lock.withLock { drains += 1 }
                await drainGate?.waitForDrain()
                return lock.withLock {
                    pendingDrainResults.isEmpty ? true : pendingDrainResults.removeFirst()
                }
            }
        }
    }

    private actor DrainGate {
        private var entered = false
        private var released = false
        private var entryWaiters: [CheckedContinuation<Void, Never>] = []
        private var drainWaiter: CheckedContinuation<Void, Never>?

        func waitForDrain() async {
            entered = true
            let waiters = entryWaiters
            entryWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
            guard !released else { return }
            await withCheckedContinuation { drainWaiter = $0 }
        }

        func waitUntilDrainEntered() async {
            guard !entered else { return }
            await withCheckedContinuation { entryWaiters.append($0) }
        }

        func releaseDrain() {
            released = true
            let waiter = drainWaiter
            drainWaiter = nil
            waiter?.resume()
        }
    }

    private actor CancelGate {
        private var entered = false
        private var released = false
        private var entryWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseWaiter: CheckedContinuation<Void, Never>?

        func waitForCancel() async {
            entered = true
            let waiters = entryWaiters
            entryWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
            guard !released else { return }
            await withCheckedContinuation { releaseWaiter = $0 }
        }

        func waitUntilCancelEntered() async {
            guard !entered else { return }
            await withCheckedContinuation { entryWaiters.append($0) }
        }

        func releaseCancel() {
            released = true
            let waiter = releaseWaiter
            releaseWaiter = nil
            waiter?.resume()
        }
    }

    private actor AdmissionGate {
        private var entered = false
        private var released = false
        private var entryWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseWaiter: CheckedContinuation<Void, Never>?

        func enter() {
            entered = true
            let waiters = entryWaiters
            entryWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }

        func waitUntilEntered() async {
            guard !entered else { return }
            await withCheckedContinuation { entryWaiters.append($0) }
        }

        func waitForRelease() async {
            guard !released else { return }
            await withCheckedContinuation { releaseWaiter = $0 }
        }

        func release() {
            released = true
            let waiter = releaseWaiter
            releaseWaiter = nil
            waiter?.resume()
        }
    }

    private actor PreparedCleanupGate {
        private var entered = false
        private var released = false
        private var entryWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseWaiter: CheckedContinuation<Void, Never>?

        func enter() {
            entered = true
            let waiters = entryWaiters
            entryWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }

        func waitUntilEntered() async {
            guard !entered else { return }
            await withCheckedContinuation { entryWaiters.append($0) }
        }

        func waitForRelease() async {
            guard !released else { return }
            await withCheckedContinuation { releaseWaiter = $0 }
        }

        func release() {
            released = true
            let waiter = releaseWaiter
            releaseWaiter = nil
            waiter?.resume()
        }
    }

    private actor CompletionRecorder {
        private var recorded: NativeLocalWorkerRuntimeOwner.Completion?

        func record(_ value: NativeLocalWorkerRuntimeOwner.Completion) {
            recorded = value
        }

        func value() -> NativeLocalWorkerRuntimeOwner.Completion? {
            recorded
        }
    }

    private final class CapturingRuntimePreparer: NativeLocalWorkerRuntimePreparing, @unchecked Sendable {
        private let lock = NSLock()
        private let events: [NativeRuntimeEvent]
        private let holdOpen: Bool
        let started = XCTestExpectation(description: "captured provider stream started")
        private var continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation?
        private var recordedPrepareCount = 0
        private var recordedStartCount = 0
        private var recordedCancelCount = 0
        private var recordedAcknowledgeCount = 0
        private var recordedWorkspaceBindingWasNil = false

        init(events: [NativeRuntimeEvent] = [], holdOpen: Bool = false) {
            self.events = events
            self.holdOpen = holdOpen
        }

        var prepareCount: Int { lock.withLock { recordedPrepareCount } }
        var startCount: Int { lock.withLock { recordedStartCount } }
        var cancelCount: Int { lock.withLock { recordedCancelCount } }
        var acknowledgeCount: Int { lock.withLock { recordedAcknowledgeCount } }
        var workspaceBindingWasNil: Bool { lock.withLock { recordedWorkspaceBindingWasNil } }

        func prepareRun(
            for request: NativeRuntimeGenerateRequest,
            toolHandler: NativeWorkspaceToolHandler?,
            subscriptionBinding: NativeSubscriptionRunBinding?,
            workspaceBinding: NativeWorkspaceRunBinding?
        ) throws -> NativePreparedRuntimeRun {
            _ = toolHandler
            _ = subscriptionBinding
            lock.withLock {
                recordedPrepareCount += 1
                recordedWorkspaceBindingWasNil = workspaceBinding == nil
            }
            return NativePreparedRuntimeRun(
                requestID: request.requestID,
                start: { [self, events] in
                    lock.withLock { recordedStartCount += 1 }
                    return AsyncThrowingStream { continuation in
                        lock.withLock { self.continuation = continuation }
                        for event in events {
                            continuation.yield(event)
                        }
                        started.fulfill()
                        if !holdOpen { continuation.finish() }
                    }
                },
                cancel: { [self] in
                    let retained = lock.withLock {
                        recordedCancelCount += 1
                        return continuation
                    }
                    retained?.finish(throwing: NativeRuntimeError.cancelled)
                },
                cleanup: { _ in .settled },
                acknowledge: { [self] in
                    lock.withLock { recordedAcknowledgeCount += 1 }
                    return true
                }
            )
        }
    }

    private final class ProviderFailureRuntimePreparer: NativeLocalWorkerRuntimePreparing, @unchecked Sendable {
        let cleanupGate: PreparedCleanupGate

        let error: NativeRuntimeError
        let events: [NativeRuntimeEvent]
        let cleanupResult: NativeRuntimeCleanupState
        let acknowledged: Bool

        init(cleanupGate: PreparedCleanupGate,
             error: NativeRuntimeError = .runtimeUnavailable,
             events: [NativeRuntimeEvent] = [],
             cleanupResult: NativeRuntimeCleanupState = .settled,
             acknowledged: Bool = true) {
            self.cleanupGate = cleanupGate
            self.error = error
            self.events = events
            self.cleanupResult = cleanupResult
            self.acknowledged = acknowledged
        }

        func prepareRun(
            for request: NativeRuntimeGenerateRequest,
            toolHandler: NativeWorkspaceToolHandler?,
            subscriptionBinding: NativeSubscriptionRunBinding?,
            workspaceBinding: NativeWorkspaceRunBinding?
        ) throws -> NativePreparedRuntimeRun {
            _ = toolHandler
            _ = subscriptionBinding
            _ = workspaceBinding
            return NativePreparedRuntimeRun(
                requestID: request.requestID,
                start: {
                    AsyncThrowingStream { continuation in
                        for event in self.events {
                            continuation.yield(event)
                        }
                        continuation.finish(throwing: self.error)
                    }
                },
                cancel: {},
                cleanup: { [self, cleanupGate] _ in
                    await cleanupGate.enter()
                    await cleanupGate.waitForRelease()
                    return cleanupResult
                },
                acknowledge: { [self] in acknowledged }
            )
        }
    }

    /// Ends its event stream normally, with no error and no `completed`
    /// event. `ProviderFailureRuntimePreparer` always finishes throwing, so it
    /// cannot reach the end-of-events classification this exercises.
    private final class EndOfStreamRuntimePreparer: NativeLocalWorkerRuntimePreparing, @unchecked Sendable {
        let cleanupGate: PreparedCleanupGate
        let events: [NativeRuntimeEvent]

        init(cleanupGate: PreparedCleanupGate, events: [NativeRuntimeEvent]) {
            self.cleanupGate = cleanupGate
            self.events = events
        }

        func prepareRun(
            for request: NativeRuntimeGenerateRequest,
            toolHandler: NativeWorkspaceToolHandler?,
            subscriptionBinding: NativeSubscriptionRunBinding?,
            workspaceBinding: NativeWorkspaceRunBinding?
        ) throws -> NativePreparedRuntimeRun {
            _ = toolHandler
            _ = subscriptionBinding
            _ = workspaceBinding
            return NativePreparedRuntimeRun(
                requestID: request.requestID,
                start: {
                    AsyncThrowingStream { continuation in
                        for event in self.events {
                            continuation.yield(event)
                        }
                        continuation.finish()
                    }
                },
                cancel: {},
                cleanup: { [cleanupGate] _ in
                    await cleanupGate.enter()
                    await cleanupGate.waitForRelease()
                    return .settled
                },
                acknowledge: { true }
            )
        }
    }

    private final class CompletedRuntimePreparer: NativeLocalWorkerRuntimePreparing, @unchecked Sendable {
        let cleanupGate: PreparedCleanupGate

        init(cleanupGate: PreparedCleanupGate) {
            self.cleanupGate = cleanupGate
        }

        func prepareRun(
            for request: NativeRuntimeGenerateRequest,
            toolHandler: NativeWorkspaceToolHandler?,
            subscriptionBinding: NativeSubscriptionRunBinding?,
            workspaceBinding: NativeWorkspaceRunBinding?
        ) throws -> NativePreparedRuntimeRun {
            _ = toolHandler
            _ = subscriptionBinding
            _ = workspaceBinding
            return NativePreparedRuntimeRun(
                requestID: request.requestID,
                start: {
                    AsyncThrowingStream { continuation in
                        continuation.yield(.completed(text: "done", finishReason: "stop", usage: nil))
                        continuation.finish()
                    }
                },
                cancel: {},
                cleanup: { [cleanupGate] _ in
                    await cleanupGate.enter()
                    await cleanupGate.waitForRelease()
                    return .settled
                },
                acknowledge: { true }
            )
        }
    }
}
