import CryptoKit
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

enum LocalWorkerTestModel {
    static let id = "fixture-qwen3.8:27b"
}

extension NativeLocalWorkerTaskStore {
    func create(_ draft: Draft, now: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)) throws -> Task {
        try create(draft, modelID: LocalWorkerTestModel.id, now: now)
    }
}

final class NativeLocalWorkerTaskStoreTests: XCTestCase {
    func testSavedQwenAliasesKeepTheirExactWorkerModelIDs() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let legacy = "example-legacy-qwen3.8:27b"
        let alternate = "workbench/Fixture-Qwen3.8-27B"
        let old = try await store.create(fixture.draft(taskID: UUID()), modelID: legacy, now: 9)
        let new = try await store.create(fixture.draft(taskID: UUID()), modelID: alternate, now: 10)
        do {
            _ = try await store.create(fixture.draft(taskID: UUID()), modelID: "local-gemma", now: 11)
            XCTFail("An unrelated model should be rejected before making a durable task")
        } catch NativeLocalWorkerTaskStore.StoreError.invalidTask {}
        let reopened = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let tasks = try await reopened.tasks()
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0.model) }),
                       [old.id: legacy, new.id: alternate])
    }

    func testDormantCancellationPersistsWithoutCreatingRuntimeEvidence() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 9)

        try await store.cancelDormant(taskID: task.id, reason: "Cancelled before start.", now: 10)

        let cancelledTasks = try await store.tasks()
        let cancelled = try XCTUnwrap(cancelledTasks.first)
        XCTAssertEqual(cancelled.phase, .cancelled)
        XCTAssertEqual(cancelled.attempt, 0)
        XCTAssertEqual(cancelled.cancelRequestedAtMilliseconds, 10)
        XCTAssertEqual(cancelled.terminalReason, "Cancelled before start.")
        XCTAssertTrue(cancelled.receipts.isEmpty)
        XCTAssertNil(cancelled.finalization)
        XCTAssertNil(cancelled.terminalEvidence)
        XCTAssertEqual(cancelled.handoff, .empty)

        let reopened = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let reopenedTasks = try await reopened.tasks()
        XCTAssertEqual(try XCTUnwrap(reopenedTasks.first), cancelled)
    }

    func testCallerReservedTaskIDPersistsAndCannotBeReused() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let reserved = UUID()

        let first = try await store.create(try fixture.draft(taskID: reserved), now: 9)
        XCTAssertEqual(first.id, reserved)

        do {
            _ = try await store.create(try fixture.draft(taskID: reserved), now: 10)
            XCTFail("Expected the store to reject a second task with the reserved ID")
        } catch {
            XCTAssertEqual(error as? NativeLocalWorkerTaskStore.StoreError, .invalidTask)
        }

        let restored = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let restoredTasks = try await restored.tasks()
        XCTAssertEqual(try XCTUnwrap(restoredTasks.first).id, reserved)
    }

    func testFinalizationFreezesReceiptDerivedHandoffWithoutCommittingModelNarrative() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 9)
        let running = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)

        try await appendAndDeliver(fixture.readReceipt(taskID: task.id, attempt: running.attempt, sequence: 1), to: store, now: 11)
        try await appendAndDeliver(fixture.mutationReceipt(taskID: task.id, attempt: running.attempt, sequence: 2), to: store, now: 12)
        try await appendAndDeliver(fixture.commandReceipt(taskID: task.id, attempt: running.attempt, sequence: 3), to: store, now: 13)

        let handoff = try await store.previewHandoff(
            taskID: task.id,
            attempt: running.attempt,
            finalStatusDigest: fixture.digest("d"),
            untrustedNarrative: "Saved imaginary.swift and every check passed."
        )
        let finalization = try await store.beginFinalization(taskID: task.id, attempt: running.attempt, now: 14)

        XCTAssertEqual(handoff.changedFiles.map(\.path), ["deploy.yaml"])
        XCTAssertEqual(handoff.commandResults.count, 1)
        XCTAssertTrue(try XCTUnwrap(handoff.commandResults.first).passed)
        XCTAssertTrue(handoff.unresolved.isEmpty)
        XCTAssertEqual(handoff.untrustedNarrative, "Saved imaginary.swift and every check passed.")

        let reloaded = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let storedTasks = try await reloaded.tasks()
        let stored = try XCTUnwrap(storedTasks.first)
        XCTAssertEqual(stored.phase, .interrupted)
        XCTAssertEqual(stored.finalization, finalization)
        XCTAssertTrue(stored.requiresNativeSettlement)
        XCTAssertEqual(stored.handoff, .empty)
        XCTAssertFalse(stored.handoff.changedFiles.contains(where: { $0.path == "imaginary.swift" }))
    }

    func testCommitFinalizationBindsDeliveredReceiptsToFixedGitEvidence() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 9)
        let running = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        try await appendAndDeliver(
            fixture.readReceipt(taskID: task.id, attempt: running.attempt, sequence: 1),
            to: store, now: 11
        )
        try await appendAndDeliver(
            fixture.mutationReceipt(taskID: task.id, attempt: running.attempt, sequence: 2),
            to: store, now: 12
        )
        try await appendAndDeliver(
            fixture.commandReceipt(taskID: task.id, attempt: running.attempt, sequence: 3),
            to: store, now: 13
        )
        let finalization = try await store.beginFinalization(taskID: task.id, attempt: running.attempt, now: 14)

        let committed = try await store.commitFinalization(
            taskID: task.id,
            attempt: running.attempt,
            finalization: finalization,
            git: try fixture.gitEvidence(branch: task.worktree.branch),
            untrustedNarrative: "I changed imaginary.swift and every check passed.",
            now: 15
        )

        XCTAssertEqual(committed.phase, .completed)
        XCTAssertFalse(committed.requiresNativeSettlement)
        XCTAssertEqual(committed.finalization, finalization)
        XCTAssertEqual(committed.handoff.changedFiles.map(\.path), ["deploy.yaml"])
        XCTAssertEqual(committed.handoff.commandResults.count, 1)
        XCTAssertTrue(try XCTUnwrap(committed.handoff.commandResults.first).passed)
        XCTAssertFalse(committed.handoff.changedFiles.contains(where: { $0.path == "imaginary.swift" }))
        XCTAssertEqual(committed.handoff.untrustedNarrative,
                       "I changed imaginary.swift and every check passed.")
        let evidence = try XCTUnwrap(committed.terminalEvidence)
        XCTAssertEqual(evidence.finalization, finalization)
        XCTAssertEqual(committed.handoff.finalStatusDigest, evidence.settlementDigest)

        let reopened = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let restoredTasks = try await reopened.tasks()
        let restored = try XCTUnwrap(restoredTasks.first)
        XCTAssertEqual(restored, committed)
    }

    func testCommitFinalizationRejectsSubstitutedTokenAndRetainsBarrier() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 9)
        let running = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        try await appendAndDeliver(
            fixture.readReceipt(taskID: task.id, attempt: running.attempt, sequence: 1),
            to: store, now: 11
        )
        let finalization = try await store.beginFinalization(taskID: task.id, attempt: running.attempt, now: 12)
        let substituted = NativeLocalWorkerTaskStore.Finalization(
            id: UUID(), taskID: task.id, attempt: running.attempt,
            deliveredReceiptSequence: 1, receiptBoundaryDigest: fixture.digest("e"),
            startedAtMilliseconds: 12
        )

        do {
            _ = try await store.commitFinalization(
                taskID: task.id,
                attempt: running.attempt,
                finalization: substituted,
                git: try fixture.gitEvidence(branch: task.worktree.branch),
                untrustedNarrative: "Model said the work was done.",
                now: 13
            )
            XCTFail("Only the exact frozen finalization token may commit the task.")
        } catch {
            XCTAssertEqual(error as? NativeLocalWorkerTaskStore.StoreError, .invalidTransition)
        }

        let storedTasks = try await store.tasks()
        let stored = try XCTUnwrap(storedTasks.first)
        XCTAssertEqual(stored.phase, .finalizing)
        XCTAssertEqual(stored.finalization, finalization)
        XCTAssertTrue(stored.requiresNativeSettlement)
        XCTAssertNil(stored.terminalEvidence)
        XCTAssertEqual(stored.handoff, .empty)
    }

    func testCommitFinalizationRejectsMismatchedGitDigestAndRetainsBarrier() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 9)
        let running = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        try await appendAndDeliver(
            fixture.commandReceipt(taskID: task.id, attempt: running.attempt, sequence: 1),
            to: store, now: 11
        )
        let finalization = try await store.beginFinalization(taskID: task.id, attempt: running.attempt, now: 12)

        do {
            _ = try await store.commitFinalization(
                taskID: task.id,
                attempt: running.attempt,
                finalization: finalization,
                git: try fixture.gitEvidence(
                    branch: task.worktree.branch,
                    digestOverride: fixture.digest("e")
                ),
                untrustedNarrative: "The review is clean.",
                now: 13
            )
            XCTFail("Git summary bytes must rehash before they can settle a task.")
        } catch {
            XCTAssertEqual(error as? NativeLocalWorkerTaskStore.StoreError, .invalidTask)
        }

        let storedTasks = try await store.tasks()
        let stored = try XCTUnwrap(storedTasks.first)
        XCTAssertEqual(stored.phase, .finalizing)
        XCTAssertEqual(stored.finalization, finalization)
        XCTAssertTrue(stored.requiresNativeSettlement)
        XCTAssertNil(stored.terminalEvidence)
    }

    func testCancellationAfterFinalizationPreventsTerminalCommit() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 9)
        let running = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        try await appendAndDeliver(
            fixture.commandReceipt(taskID: task.id, attempt: running.attempt, sequence: 1),
            to: store, now: 11
        )
        let finalization = try await store.beginFinalization(taskID: task.id, attempt: running.attempt, now: 12)
        try await store.requestCancellation(taskID: task.id, attempt: running.attempt, now: 13)

        do {
            _ = try await store.commitFinalization(
                taskID: task.id,
                attempt: running.attempt,
                finalization: finalization,
                git: try fixture.gitEvidence(branch: task.worktree.branch),
                untrustedNarrative: "Done before cancellation.",
                now: 14
            )
            XCTFail("Cancellation must win over an uncommitted terminal transition.")
        } catch {
            XCTAssertEqual(error as? NativeLocalWorkerTaskStore.StoreError, .invalidTransition)
        }

        let storedTasks = try await store.tasks()
        let stored = try XCTUnwrap(storedTasks.first)
        XCTAssertEqual(stored.phase, .cancelling)
        XCTAssertEqual(stored.finalization, finalization)
        XCTAssertTrue(stored.requiresNativeSettlement)
        XCTAssertNil(stored.terminalEvidence)
    }

    func testCommitFinalizationUsesFailedCommandReceiptInsteadOfModelSuccessClaim() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 9)
        let running = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        try await appendAndDeliver(
            fixture.commandReceipt(taskID: task.id, attempt: running.attempt, sequence: 1,
                                   status: "completed", exitCode: 1),
            to: store, now: 11
        )
        let finalization = try await store.beginFinalization(taskID: task.id, attempt: running.attempt, now: 12)

        let committed = try await store.commitFinalization(
            taskID: task.id,
            attempt: running.attempt,
            finalization: finalization,
            git: try fixture.gitEvidence(branch: task.worktree.branch),
            untrustedNarrative: "Everything passed and the task is complete.",
            now: 13
        )

        XCTAssertEqual(committed.phase, .failed)
        XCTAssertEqual(committed.terminalReason,
                       "Trusted task receipts contain unresolved outcomes.")
        XCTAssertEqual(committed.handoff.unresolved,
                       ["Command receipt 1 did not pass.",
                        "Declared validation command \(fixture.validationCommandID) has no delivered passing receipt."])
        XCTAssertEqual(committed.handoff.untrustedNarrative,
                       "Everything passed and the task is complete.")
        XCTAssertNotNil(committed.terminalEvidence)
    }

    func testTaskValidationRejectsAReopenedCommandReceiptWithSubstitutedDeclarationEvidence() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 9)
        var running = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        let valid = try fixture.commandReceipt(taskID: task.id, attempt: running.attempt, sequence: 1)
        let substituted = try NativeLocalWorkerTaskStore.Receipt(
            taskID: valid.taskID,
            attempt: valid.attempt,
            sequence: valid.sequence,
            callID: valid.callID,
            toolName: valid.toolName,
            argumentsDigest: valid.argumentsDigest,
            commandID: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
            commandDefinitionDigest: fixture.digest("c"),
            startedAtMilliseconds: valid.startedAtMilliseconds,
            finishedAtMilliseconds: valid.finishedAtMilliseconds,
            kind: valid.kind,
            command: valid.command
        )
        running.receipts = [substituted]
        running.nextReceiptSequence = 2
        XCTAssertThrowsError(try running.validate()) {
            XCTAssertEqual($0 as? NativeLocalWorkerTaskStore.StoreError, .invalidTask)
        }
    }

    func testModelClaimWithoutMutationReceiptCannotCreateChangedFileEvidence() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 9)
        let running = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        try await appendAndDeliver(fixture.readReceipt(taskID: task.id, attempt: running.attempt, sequence: 1), to: store, now: 11)

        let handoff = try await store.previewHandoff(
            taskID: task.id,
            attempt: running.attempt,
            finalStatusDigest: fixture.digest("d"),
            untrustedNarrative: "I created imaginary.swift."
        )
        XCTAssertTrue(handoff.changedFiles.isEmpty)
        XCTAssertEqual(handoff.untrustedNarrative, "I created imaginary.swift.")
    }

    func testFinalizingAttemptCannotAcceptLateReceiptOrResumeWithoutNativeCompletion() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 9)
        let running = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        try await appendAndDeliver(
            fixture.readReceipt(taskID: task.id, attempt: running.attempt, sequence: 1),
            to: store,
            now: 11
        )

        let finalization = try await store.beginFinalization(taskID: task.id, attempt: running.attempt, now: 12)
        let frozenTasks = try await store.tasks()
        let frozen = try XCTUnwrap(frozenTasks.first)
        XCTAssertEqual(frozen.phase, .finalizing)
        XCTAssertEqual(frozen.finalization, finalization)
        XCTAssertTrue(frozen.requiresNativeSettlement)
        XCTAssertEqual(frozen.handoff, .empty)

        do {
            try await store.appendHostReceipt(
                fixture.readReceipt(taskID: task.id, attempt: running.attempt, sequence: 2),
                now: 13
            )
            XCTFail("Finalization must freeze the admitted receipt boundary.")
        } catch {
            XCTAssertEqual(error as? NativeLocalWorkerTaskStore.StoreError, .staleReceipt)
        }
        do {
            _ = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 13)
            XCTFail("A finalizing task cannot resume before native completion settles.")
        } catch {
            XCTAssertEqual(error as? NativeLocalWorkerTaskStore.StoreError, .invalidTransition)
        }
    }

    func testRestartDuringFinalizationPreservesSettlementBarrier() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await first.create(fixture.draft(), now: 9)
        let running = try await first.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        let finalization = try await first.beginFinalization(taskID: task.id, attempt: running.attempt, now: 11)

        let reopened = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let restoredTasks = try await reopened.tasks()
        let restored = try XCTUnwrap(restoredTasks.first)
        XCTAssertEqual(restored.phase, .interrupted)
        XCTAssertEqual(restored.finalization, finalization)
        XCTAssertTrue(restored.requiresNativeSettlement)
        XCTAssertTrue(restored.terminalReason.contains("stopped before this task settled"))
    }

    func testRestartInterruptsActiveTaskAndResumeUsesNewAttempt() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await first.create(fixture.draft(), now: 9)
        let running = try await first.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        try await appendAndDeliver(fixture.readReceipt(taskID: task.id, attempt: running.attempt, sequence: 1), to: first, now: 11)

        let restarted = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let restartedTasks = try await restarted.tasks()
        let interrupted = try XCTUnwrap(restartedTasks.first)
        XCTAssertEqual(interrupted.phase, .interrupted)
        XCTAssertEqual(interrupted.attempt, 1)

        let resumed = try await restarted.beginAfterFreshRevalidation(taskID: task.id, now: 12)
        XCTAssertEqual(resumed.attempt, 2)
        XCTAssertEqual(resumed.nextReceiptSequence, 1)
        try await appendAndDeliver(fixture.readReceipt(taskID: task.id, attempt: 2, sequence: 1), to: restarted, now: 13)
    }

    func testTaskHistoryFinalizationCompletesAfterProviderResumeWithoutReplayingDeliveredTools() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await first.create(fixture.draft(), now: 9)
        let initial = try await first.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        try await appendAndDeliver(
            fixture.readReceipt(taskID: task.id, attempt: initial.attempt, sequence: 1),
            to: first, now: 11
        )
        try await appendAndDeliver(
            fixture.mutationReceipt(taskID: task.id, attempt: initial.attempt, sequence: 2),
            to: first, now: 12
        )
        try await appendAndDeliver(
            fixture.commandReceipt(taskID: task.id, attempt: initial.attempt, sequence: 3),
            to: first, now: 13
        )
        try await first.interrupt(taskID: task.id, attempt: initial.attempt,
                                  reason: "Provider connection ended.", now: 14)

        let resumedStore = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let resumed = try await resumedStore.beginAfterFreshRevalidation(taskID: task.id, now: 15)
        let finalization = try await resumedStore.beginFinalization(
            taskID: task.id, attempt: resumed.attempt, now: 16
        )
        XCTAssertEqual(finalization.evidenceVersion, .taskHistoryV2)
        XCTAssertEqual(finalization.deliveredReceiptSequence, 0)
        XCTAssertEqual(finalization.receiptCount, 3)

        let committed = try await resumedStore.commitFinalization(
            taskID: task.id,
            attempt: resumed.attempt,
            finalization: finalization,
            git: try fixture.gitEvidence(branch: task.worktree.branch),
            untrustedNarrative: "Completed after resuming.",
            now: 17
        )
        XCTAssertEqual(committed.phase, .completed)
        XCTAssertEqual(committed.receipts.filter { $0.kind == .mutation }.count, 1)
        XCTAssertEqual(committed.receipts.filter { $0.kind == .command }.count, 1)
        XCTAssertEqual(committed.handoff.changedFiles.map(\.path), ["deploy.yaml"])
        XCTAssertEqual(committed.handoff.commandResults.count, 1)
        XCTAssertTrue(try XCTUnwrap(committed.handoff.commandResults.first).passed)
    }

    func testCanFinalizeFromTaskHistoryAdmitsOnlyAuthenticatedCompletionEvidence() async throws {
        func resumedCandidate(
            fixture: Fixture,
            draft: NativeLocalWorkerTaskStore.Draft,
            history: (NativeLocalWorkerTaskStore, NativeLocalWorkerTaskStore.Task,
                      NativeLocalWorkerTaskStore.Task) async throws -> Void
        ) async throws -> (store: NativeLocalWorkerTaskStore,
                            task: NativeLocalWorkerTaskStore.Task,
                            resumed: NativeLocalWorkerTaskStore.Task) {
            let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
            let task = try await store.create(draft, now: 9)
            let first = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
            try await history(store, task, first)
            try await store.interrupt(taskID: task.id, attempt: first.attempt,
                                      reason: "Provider connection ended.", now: 20)
            let resumed = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 21)
            return (store, task, resumed)
        }

        func appendQualifyingHistory(
            fixture: Fixture,
            to store: NativeLocalWorkerTaskStore,
            task: NativeLocalWorkerTaskStore.Task,
            attempt: Int
        ) async throws {
            try await appendAndDeliver(
                fixture.mutationReceipt(taskID: task.id, attempt: attempt, sequence: 1),
                to: store, now: 11
            )
            try await appendAndDeliver(
                fixture.commandReceipt(taskID: task.id, attempt: attempt, sequence: 2),
                to: store, now: 12
            )
        }

        let validFixture = try Fixture()
        defer { validFixture.remove() }
        let valid = try await resumedCandidate(
            fixture: validFixture, draft: try validFixture.draft()
        ) { store, task, first in
            try await appendQualifyingHistory(
                fixture: validFixture, to: store, task: task, attempt: first.attempt
            )
        }
        let validCheckpoint = try XCTUnwrap(valid.resumed.resumeCheckpoint)
        XCTAssertEqual(valid.resumed.validationCommands.count, 1)
        XCTAssertEqual(valid.resumed.nextReceiptSequence, 1)
        XCTAssertFalse(valid.resumed.receipts.contains { $0.attempt == valid.resumed.attempt })
        XCTAssertEqual(validCheckpoint.evidenceVersion, .taskHistoryV2)
        XCTAssertEqual(validCheckpoint.deliveredReceiptSequence, 0)
        XCTAssertTrue(NativeLocalWorkerTaskStore.canFinalizeFromTaskHistory(valid.resumed))

        let failedFixture = try Fixture()
        defer { failedFixture.remove() }
        let failed = try await resumedCandidate(
            fixture: failedFixture, draft: try failedFixture.draft()
        ) { store, task, first in
            try await appendAndDeliver(
                failedFixture.mutationReceipt(taskID: task.id, attempt: first.attempt, sequence: 1),
                to: store, now: 11
            )
            try await appendAndDeliver(
                failedFixture.commandReceipt(taskID: task.id, attempt: first.attempt, sequence: 2,
                                             exitCode: 1),
                to: store, now: 12
            )
        }

        let staleFixture = try Fixture()
        defer { staleFixture.remove() }
        let stale = try await resumedCandidate(
            fixture: staleFixture, draft: try staleFixture.draft()
        ) { store, task, first in
            try await appendAndDeliver(
                staleFixture.mutationReceipt(taskID: task.id, attempt: first.attempt, sequence: 1),
                to: store, now: 11
            )
            try await appendAndDeliver(
                staleFixture.commandReceipt(taskID: task.id, attempt: first.attempt, sequence: 2),
                to: store, now: 12
            )
            try await appendAndDeliver(
                staleFixture.mutationReceipt(taskID: task.id, attempt: first.attempt, sequence: 3),
                to: store, now: 13
            )
        }

        let unresolvedFixture = try Fixture()
        defer { unresolvedFixture.remove() }
        var unresolved = try await resumedCandidate(
            fixture: unresolvedFixture, draft: try unresolvedFixture.draft()
        ) { store, task, first in
            try await appendQualifyingHistory(
                fixture: unresolvedFixture, to: store, task: task, attempt: first.attempt
            )
        }
        let pending = try unresolvedFixture.readReceipt(
            taskID: unresolved.task.id, attempt: unresolved.resumed.attempt, sequence: 1
        )
        try await unresolved.store.appendHostReceipt(pending, now: 22)
        let unresolvedTasks = try await unresolved.store.tasks()
        unresolved.resumed = try XCTUnwrap(unresolvedTasks.first)

        let multipleFixture = try Fixture()
        defer { multipleFixture.remove() }
        let secondCommand = "git diff --check -- deploy.yaml"
        let secondID = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
        let multiple = try await resumedCandidate(
            fixture: multipleFixture,
            draft: try multipleFixture.draft(
                validationCommands: [multipleFixture.validationCommand, secondCommand],
                validationCommandIDs: [multipleFixture.validationCommandID, secondID]
            )
        ) { store, task, first in
            try await appendAndDeliver(
                multipleFixture.mutationReceipt(taskID: task.id, attempt: first.attempt, sequence: 1),
                to: store, now: 11
            )
            try await appendAndDeliver(
                multipleFixture.commandReceipt(taskID: task.id, attempt: first.attempt, sequence: 2),
                to: store, now: 12
            )
            try await appendAndDeliver(
                multipleFixture.commandReceipt(taskID: task.id, attempt: first.attempt, sequence: 3,
                                                command: secondCommand, commandID: secondID),
                to: store, now: 13
            )
        }

        let legacyFixture = try Fixture()
        defer { legacyFixture.remove() }
        var legacy = try await resumedCandidate(
            fixture: legacyFixture, draft: try legacyFixture.draft()
        ) { store, task, first in
            try await appendQualifyingHistory(
                fixture: legacyFixture, to: store, task: task, attempt: first.attempt
            )
        }
        let legacyDigest = try await legacy.store.resumeCheckpointDigest(
            taskID: legacy.task.id, attempt: legacy.resumed.attempt, deliveredReceiptSequence: 0
        )
        try await legacy.store.saveResumeCheckpoint(
            .init(
                taskID: legacy.task.id, attempt: legacy.resumed.attempt,
                stage: "Legacy current-attempt context", deliveredReceiptSequence: 0,
                sourceDigest: legacyDigest, untrustedSummary: "Legacy carry only.",
                createdAtMilliseconds: 22
            ),
            now: 22
        )
        let legacyTasks = try await legacy.store.tasks()
        legacy.resumed = try XCTUnwrap(legacyTasks.first)

        let rejected: [(String, NativeLocalWorkerTaskStore.Task)] = [
            ("failed validation command", failed.resumed),
            ("later mutation invalidates the passing command", stale.resumed),
            ("unresolved current-attempt delivery clears the checkpoint", unresolved.resumed),
            ("multiple declared commands", multiple.resumed),
            ("legacy current-attempt checkpoint", legacy.resumed),
        ]
        for (reason, task) in rejected {
            XCTAssertFalse(NativeLocalWorkerTaskStore.canFinalizeFromTaskHistory(task), reason)
        }
        XCTAssertNil(unresolved.resumed.resumeCheckpoint)
        XCTAssertEqual(legacy.resumed.resumeCheckpoint?.evidenceVersion, .currentAttemptV1)
    }

    func testCompletionEvidenceSummaryPrioritizesMutationAndValidationAfterSaturatedReads() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 9)
        let first = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)

        for sequence in 1...200 {
            try await appendAndDeliver(
                fixture.readReceipt(taskID: task.id, attempt: first.attempt, sequence: sequence),
                to: store,
                now: Int64(10 + sequence)
            )
        }
        try await appendAndDeliver(
            fixture.mutationReceipt(taskID: task.id, attempt: first.attempt, sequence: 201),
            to: store,
            now: 211
        )
        try await appendAndDeliver(
            fixture.commandReceipt(taskID: task.id, attempt: first.attempt, sequence: 202),
            to: store,
            now: 212
        )
        try await store.interrupt(
            taskID: task.id,
            attempt: first.attempt,
            reason: "Provider connection ended.",
            now: 213
        )
        let resumed = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 214)

        XCTAssertTrue(NativeLocalWorkerTaskStore.canFinalizeFromTaskHistory(resumed))
        let summary = try XCTUnwrap(NativeLocalWorkerTaskStore.completionEvidenceSummary(for: resumed))
        XCTAssertLessThanOrEqual(
            summary.utf8.count,
            NativeLocalWorkerTaskStore.maximumResumeCheckpointSummaryBytes
        )
        XCTAssertTrue(summary.contains("Qualifying validation:"))
        XCTAssertTrue(summary.contains(fixture.validationCommandID))
        XCTAssertTrue(summary.contains("Changed deploy.yaml"))
        XCTAssertFalse(summary.contains("README.md"), "Read history must not crowd out completion evidence.")
    }

    func testTaskHistoryCompletionAllowsReadNoMutationButRejectsMutationNoMutation() async throws {
        func resumedTask(
            fixture: Fixture,
            noMutationToolName: String
        ) async throws -> (NativeLocalWorkerTaskStore, NativeLocalWorkerTaskStore.Task) {
            let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
            let task = try await store.create(fixture.draft(), now: 9)
            let first = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
            try await appendAndDeliver(
                fixture.noMutationReceipt(
                    taskID: task.id, attempt: first.attempt, sequence: 1,
                    toolName: noMutationToolName
                ),
                to: store, now: 11
            )
            try await appendAndDeliver(
                fixture.mutationReceipt(taskID: task.id, attempt: first.attempt, sequence: 2),
                to: store, now: 12
            )
            try await appendAndDeliver(
                fixture.commandReceipt(taskID: task.id, attempt: first.attempt, sequence: 3),
                to: store, now: 13
            )
            try await appendAndDeliver(
                fixture.readReceipt(taskID: task.id, attempt: first.attempt, sequence: 4),
                to: store, now: 14
            )
            try await store.interrupt(
                taskID: task.id, attempt: first.attempt,
                reason: "Provider connection ended.", now: 15
            )
            return (store, try await store.beginAfterFreshRevalidation(taskID: task.id, now: 16))
        }

        let readFixture = try Fixture()
        defer { readFixture.remove() }
        let (readStore, readResumed) = try await resumedTask(
            fixture: readFixture, noMutationToolName: "readFileRange"
        )
        XCTAssertTrue(NativeLocalWorkerTaskStore.canFinalizeFromTaskHistory(readResumed))
        let finalization = try await readStore.beginFinalization(
            taskID: readResumed.id, attempt: readResumed.attempt,
            completionOnly: true, now: 17
        )
        XCTAssertEqual(finalization.evidenceVersion, .taskHistoryV2)
        XCTAssertEqual(finalization.receiptCount, 4)
        let committed = try await readStore.commitFinalization(
            taskID: readResumed.id,
            attempt: readResumed.attempt,
            finalization: finalization,
            git: try readFixture.gitEvidence(branch: readResumed.worktree.branch),
            untrustedNarrative: "Completed from authenticated task history.",
            now: 18
        )
        XCTAssertEqual(committed.phase, .failed,
                       "The durable v2 row remains conservative for rollback readers.")
        XCTAssertFalse(committed.handoff.unresolved.isEmpty)
        XCTAssertTrue(committed.completedFromTaskHistory,
                      "The current app may present success only from the strict receipt predicate.")

        let reopened = try NativeLocalWorkerTaskStore(rootURL: readFixture.root)
        let reopenedTasks = try await reopened.tasks()
        let reopenedTask = try XCTUnwrap(reopenedTasks.first)
        XCTAssertEqual(reopenedTask.phase, .failed)
        XCTAssertEqual(reopenedTask.finalization?.evidenceVersion, .taskHistoryV2)
        XCTAssertTrue(reopenedTask.completedFromTaskHistory)

        let mutationFixture = try Fixture()
        defer { mutationFixture.remove() }
        let (_, mutationResumed) = try await resumedTask(
            fixture: mutationFixture, noMutationToolName: "createFile"
        )
        XCTAssertFalse(NativeLocalWorkerTaskStore.canFinalizeFromTaskHistory(mutationResumed))

        let commandFixture = try Fixture()
        defer { commandFixture.remove() }
        let (_, commandResumed) = try await resumedTask(
            fixture: commandFixture, noMutationToolName: "runCommand"
        )
        XCTAssertFalse(NativeLocalWorkerTaskStore.canFinalizeFromTaskHistory(commandResumed))

        let lateReadFixture = try Fixture()
        defer { lateReadFixture.remove() }
        let lateReadStore = try NativeLocalWorkerTaskStore(rootURL: lateReadFixture.root)
        let lateReadTask = try await lateReadStore.create(lateReadFixture.draft(), now: 9)
        let lateReadAttempt = try await lateReadStore.beginAfterFreshRevalidation(
            taskID: lateReadTask.id, now: 10
        )
        try await appendAndDeliver(
            lateReadFixture.mutationReceipt(
                taskID: lateReadTask.id, attempt: lateReadAttempt.attempt, sequence: 1
            ),
            to: lateReadStore, now: 11
        )
        try await appendAndDeliver(
            lateReadFixture.commandReceipt(
                taskID: lateReadTask.id, attempt: lateReadAttempt.attempt, sequence: 2
            ),
            to: lateReadStore, now: 12
        )
        try await appendAndDeliver(
            lateReadFixture.noMutationReceipt(
                taskID: lateReadTask.id, attempt: lateReadAttempt.attempt, sequence: 3,
                toolName: "readFile"
            ),
            to: lateReadStore, now: 13
        )
        try await lateReadStore.interrupt(
            taskID: lateReadTask.id, attempt: lateReadAttempt.attempt,
            reason: "Provider connection ended.", now: 14
        )
        let lateReadResumed = try await lateReadStore.beginAfterFreshRevalidation(
            taskID: lateReadTask.id, now: 15
        )
        XCTAssertFalse(NativeLocalWorkerTaskStore.canFinalizeFromTaskHistory(lateReadResumed))
    }

    #if DEBUG
    func testBuild193CompletedV3TaskMigratesToRollbackReadableV2OnReopen() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let resumed = try await makeCompletionOnlyResumedTask(fixture: fixture, store: store)
        let v3Finalization = try await store.beginCompletionV3FinalizationForMigrationTest(
            taskID: resumed.id,
            attempt: resumed.attempt,
            now: 17
        )
        XCTAssertEqual(v3Finalization.evidenceVersion, .taskHistoryCompletionV3)
        let committed = try await store.commitFinalization(
            taskID: resumed.id,
            attempt: resumed.attempt,
            finalization: v3Finalization,
            git: try fixture.gitEvidence(branch: resumed.worktree.branch),
            untrustedNarrative: "Completed from authenticated task history.",
            now: 18
        )
        XCTAssertEqual(committed.phase, .completed)
        XCTAssertTrue(committed.handoff.unresolved.isEmpty)

        let reopened = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let reopenedTasks = try await reopened.tasks()
        let migrated = try XCTUnwrap(reopenedTasks.first)
        let migratedFinalization = try XCTUnwrap(migrated.finalization)
        let migratedTerminal = try XCTUnwrap(migrated.terminalEvidence)

        XCTAssertEqual(migrated.id, committed.id)
        XCTAssertEqual(migrated.createdAtMilliseconds, committed.createdAtMilliseconds)
        XCTAssertEqual(migrated.updatedAtMilliseconds, committed.updatedAtMilliseconds)
        XCTAssertEqual(migrated.receipts, committed.receipts)
        XCTAssertEqual(migrated.phase, .failed,
                       "The v2 wire keeps the preserved rollback's conservative outcome.")
        XCTAssertTrue(migrated.completedFromTaskHistory)
        XCTAssertEqual(migratedFinalization.evidenceVersion, .taskHistoryV2)
        XCTAssertEqual(migratedFinalization.id, v3Finalization.id)
        XCTAssertEqual(migratedFinalization.attempt, v3Finalization.attempt)
        XCTAssertEqual(migratedFinalization.deliveredReceiptSequence,
                       v3Finalization.deliveredReceiptSequence)
        XCTAssertEqual(migratedFinalization.receiptCount, v3Finalization.receiptCount)
        XCTAssertEqual(migratedFinalization.startedAtMilliseconds,
                       v3Finalization.startedAtMilliseconds)
        XCTAssertEqual(migratedTerminal.git, try XCTUnwrap(committed.terminalEvidence).git)
        XCTAssertEqual(migratedTerminal.committedAtMilliseconds,
                       try XCTUnwrap(committed.terminalEvidence).committedAtMilliseconds)

        _ = try await reopened.create(fixture.draft(taskID: UUID()), now: 19)
        let reopenedAgain = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let reopenedAgainTasks = try await reopenedAgain.tasks()
        XCTAssertEqual(reopenedAgainTasks.count, 2)
    }

    func testBuild193InFlightV3FinalizationMigratesWithoutGrantingSettlement() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let resumed = try await makeCompletionOnlyResumedTask(fixture: fixture, store: store)
        let receipts = resumed.receipts
        let v3Finalization = try await store.beginCompletionV3FinalizationForMigrationTest(
            taskID: resumed.id,
            attempt: resumed.attempt,
            now: 17
        )

        let reopened = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let reopenedTasks = try await reopened.tasks()
        let migrated = try XCTUnwrap(reopenedTasks.first)
        let migratedFinalization = try XCTUnwrap(migrated.finalization)

        XCTAssertEqual(migrated.id, resumed.id)
        XCTAssertEqual(migrated.createdAtMilliseconds, resumed.createdAtMilliseconds)
        XCTAssertEqual(migrated.receipts, receipts)
        XCTAssertEqual(migrated.phase, .interrupted)
        XCTAssertTrue(migrated.requiresNativeSettlement)
        XCTAssertNil(migrated.terminalEvidence)
        XCTAssertFalse(migrated.completedFromTaskHistory)
        XCTAssertEqual(migratedFinalization.evidenceVersion, .taskHistoryV2)
        XCTAssertEqual(migratedFinalization.id, v3Finalization.id)
        XCTAssertEqual(migratedFinalization.attempt, v3Finalization.attempt)
        XCTAssertEqual(migratedFinalization.deliveredReceiptSequence,
                       v3Finalization.deliveredReceiptSequence)
        XCTAssertEqual(migratedFinalization.receiptCount, v3Finalization.receiptCount)
        XCTAssertEqual(migratedFinalization.startedAtMilliseconds,
                       v3Finalization.startedAtMilliseconds)
    }

    #endif

    func testTaskHistoryV2FailedReadSettlementReopensWithoutChangingLegacyMeaning() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 9)
        let running = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        try await appendAndDeliver(
            fixture.noMutationReceipt(
                taskID: task.id, attempt: running.attempt, sequence: 1,
                toolName: "readFileRange"
            ),
            to: store, now: 11
        )
        try await appendAndDeliver(
            fixture.mutationReceipt(taskID: task.id, attempt: running.attempt, sequence: 2),
            to: store, now: 12
        )
        try await appendAndDeliver(
            fixture.commandReceipt(taskID: task.id, attempt: running.attempt, sequence: 3),
            to: store, now: 13
        )
        let finalization = try await store.beginFinalization(
            taskID: task.id, attempt: running.attempt, now: 14
        )
        XCTAssertEqual(finalization.evidenceVersion, .taskHistoryV2)
        let failed = try await store.commitFinalization(
            taskID: task.id,
            attempt: running.attempt,
            finalization: finalization,
            git: try fixture.gitEvidence(branch: task.worktree.branch),
            untrustedNarrative: "Legacy v2 settlement.",
            now: 15
        )
        XCTAssertEqual(failed.phase, .failed)
        XCTAssertFalse(failed.handoff.unresolved.isEmpty)
        XCTAssertFalse(failed.completedFromTaskHistory,
                       "A current-attempt failed read keeps legacy v2 meaning and is not a derived completion.")

        let reopened = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let initialReopenedTasks = try await reopened.tasks()
        let reopenedFailed = try XCTUnwrap(initialReopenedTasks.first)
        XCTAssertEqual(reopenedFailed, failed)
        _ = try await reopened.create(fixture.draft(taskID: UUID()), now: 16)
        let mutatedReopenedTasks = try await reopened.tasks()
        XCTAssertEqual(mutatedReopenedTasks.count, 2)
    }

    func testCompletionEvidenceSummaryReservesWorstCaseOmissionCount() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(try fixture.draft(allowedPaths: ["."]), now: 9)
        let first = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        let component = String(repeating: "x", count: 220)

        for sequence in 1...95 {
            let path = "changes/\(sequence)/\(component)/\(component)/\(component)/\(component)"
            try await appendAndDeliver(
                fixture.mutationReceipt(
                    taskID: task.id,
                    attempt: first.attempt,
                    sequence: sequence,
                    path: path
                ),
                to: store,
                now: Int64(10 + sequence)
            )
        }
        try await appendAndDeliver(
            fixture.commandReceipt(taskID: task.id, attempt: first.attempt, sequence: 96),
            to: store,
            now: 106
        )
        try await store.interrupt(
            taskID: task.id,
            attempt: first.attempt,
            reason: "Provider connection ended.",
            now: 107
        )
        let resumed = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 108)

        XCTAssertTrue(NativeLocalWorkerTaskStore.canFinalizeFromTaskHistory(resumed))
        let summary = try XCTUnwrap(NativeLocalWorkerTaskStore.completionEvidenceSummary(for: resumed))
        XCTAssertLessThanOrEqual(
            summary.utf8.count,
            NativeLocalWorkerTaskStore.maximumResumeCheckpointSummaryBytes
        )
        XCTAssertTrue(summary.contains("Qualifying validation:"))
        XCTAssertTrue(summary.contains("Changed paths recorded by Fusion: 95."))
        XCTAssertTrue(summary.contains("Additional changed paths omitted from this bounded summary:"))
    }

    func testTaskHistoryValidationPassIsInvalidatedByLaterMutation() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 9)
        let first = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        try await appendAndDeliver(
            fixture.commandReceipt(taskID: task.id, attempt: first.attempt, sequence: 1),
            to: store, now: 11
        )
        try await store.interrupt(taskID: task.id, attempt: first.attempt,
                                  reason: "Provider connection ended.", now: 12)
        let resumed = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 13)
        try await appendAndDeliver(
            fixture.mutationReceipt(taskID: task.id, attempt: resumed.attempt, sequence: 1),
            to: store, now: 14
        )
        try await appendAndDeliver(
            fixture.readReceipt(taskID: task.id, attempt: resumed.attempt, sequence: 2),
            to: store, now: 15
        )
        let finalization = try await store.beginFinalization(taskID: task.id, attempt: resumed.attempt, now: 16)
        XCTAssertEqual(finalization.evidenceVersion, .taskHistoryV2)

        let committed = try await store.commitFinalization(
            taskID: task.id,
            attempt: resumed.attempt,
            finalization: finalization,
            git: try fixture.gitEvidence(branch: task.worktree.branch),
            untrustedNarrative: "The earlier check still applies.",
            now: 17
        )
        XCTAssertEqual(committed.phase, .failed)
        XCTAssertTrue(committed.handoff.unresolved.contains(
            "Declared validation command \(fixture.validationCommandID) has no delivered passing receipt."
        ))
    }

    func testTaskHistoryWithLaterUndeliveredReceiptCannotResume() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 9)
        let first = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        try await appendAndDeliver(
            fixture.commandReceipt(taskID: task.id, attempt: first.attempt, sequence: 1),
            to: store, now: 11
        )
        try await store.appendHostReceipt(
            fixture.readReceipt(taskID: task.id, attempt: first.attempt, sequence: 2), now: 12
        )
        try await store.interrupt(taskID: task.id, attempt: first.attempt,
                                  reason: "Provider connection ended.", now: 13)

        do {
            _ = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 14)
            XCTFail("An undelivered receipt must block a fresh model attempt.")
        } catch {
            XCTAssertEqual(error as? NativeLocalWorkerTaskStore.StoreError, .invalidTransition)
        }
        let retainedTasks = try await store.tasks()
        let retained = try XCTUnwrap(retainedTasks.first)
        XCTAssertEqual(retained.phase, .interrupted)
        XCTAssertEqual(retained.attempt, first.attempt)
        XCTAssertTrue(retained.hasUncertainDelivery)
    }

    func testLegacyFinalizationWithoutV2FieldsReopensAndSurvivesANewTaskWrite() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let secondCommand = "git diff --check -- deploy.yaml"
        let secondID = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(
            fixture.draft(
                validationCommands: [fixture.validationCommand, secondCommand],
                validationCommandIDs: [fixture.validationCommandID, secondID]
            ),
            now: 9
        )
        let running = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        try await appendAndDeliver(
            fixture.commandReceipt(taskID: task.id, attempt: running.attempt, sequence: 1),
            to: store, now: 11
        )
        try await appendAndDeliver(
            fixture.commandReceipt(
                taskID: task.id, attempt: running.attempt, sequence: 2,
                command: secondCommand, commandID: secondID
            ),
            to: store, now: 12
        )
        let finalization = try await store.beginFinalization(taskID: task.id, attempt: running.attempt, now: 13)
        XCTAssertEqual(finalization.evidenceVersion, .currentAttemptV1)
        let committed = try await store.commitFinalization(
            taskID: task.id,
            attempt: running.attempt,
            finalization: finalization,
            git: try fixture.gitEvidence(branch: task.worktree.branch),
            untrustedNarrative: "Legacy terminal record.",
            now: 14
        )

        let persistedPayload = try Data(contentsOf: fixture.root.appendingPathComponent(".tasks-v1.payload-a"))
            + Data(contentsOf: fixture.root.appendingPathComponent(".tasks-v1.payload-b"))
        XCTAssertFalse(String(decoding: persistedPayload, as: UTF8.self).contains("evidenceVersion"))
        XCTAssertFalse(String(decoding: persistedPayload, as: UTF8.self).contains("receiptCount"))

        let reopened = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let reopenedTasks = try await reopened.tasks()
        XCTAssertEqual(try XCTUnwrap(reopenedTasks.first), committed)

        _ = try await reopened.create(fixture.draft(), now: 15)
        let afterWrite = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let afterWriteTasks = try await afterWrite.tasks()
        let preserved = try XCTUnwrap(afterWriteTasks.first)
        XCTAssertEqual(preserved.finalization, committed.finalization)
        XCTAssertEqual(preserved.terminalEvidence, committed.terminalEvidence)
        XCTAssertEqual(preserved.handoff, committed.handoff)
        XCTAssertEqual(preserved.phase, committed.phase)
    }

    func testResumeCheckpointPersistsAcrossJournalReopen() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 9)
        let running = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        try await appendAndDeliver(
            fixture.readReceipt(taskID: task.id, attempt: running.attempt, sequence: 1),
            to: store, now: 11
        )
        let digest = try await store.resumeCheckpointDigest(
            taskID: task.id, attempt: running.attempt, deliveredReceiptSequence: 1
        )
        let checkpoint = NativeLocalWorkerTaskStore.ResumeCheckpoint(
            taskID: task.id,
            attempt: running.attempt,
            stage: "Read project instructions",
            deliveredReceiptSequence: 1,
            sourceDigest: digest,
            untrustedSummary: "The first validated read was delivered to the model.",
            createdAtMilliseconds: 12
        )
        try await store.saveResumeCheckpoint(checkpoint, now: 12)

        let reopened = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let reopenedTasks = try await reopened.tasks()
        let restored = try XCTUnwrap(reopenedTasks.first)
        XCTAssertEqual(restored.phase, .interrupted)
        XCTAssertEqual(restored.resumeCheckpoint, checkpoint)

        let resumed = try await reopened.beginAfterFreshRevalidation(taskID: task.id, now: 13)
        XCTAssertEqual(resumed.attempt, 2)
        let automatic = try XCTUnwrap(resumed.resumeCheckpoint)
        XCTAssertEqual(automatic.evidenceVersion, .taskHistoryV2)
        XCTAssertEqual(automatic.receiptCount, 1)
        XCTAssertEqual(automatic.deliveredReceiptSequence, 0)
        XCTAssertEqual(automatic.stage, "Task history admitted for attempt 2 before its first tool receipt")
        let automaticDigest = try await reopened.taskHistoryResumeCheckpointDigest(
            taskID: task.id, attempt: resumed.attempt, deliveredReceiptSequence: 0
        )
        XCTAssertEqual(automatic.sourceDigest, automaticDigest)
        XCTAssertNotEqual(automatic, checkpoint,
                          "Fresh admission must replace retained v1 context with a v2 task-wide boundary.")
        XCTAssertTrue(automatic.untrustedSummary.contains("descriptive native evidence only"))
        XCTAssertTrue(automatic.untrustedSummary.contains("do not prove task completion"))
        XCTAssertFalse(automatic.untrustedSummary.contains("Re-read files before deciding"))
    }

    func testTaskWideCheckpointCarriesSafeHistoryThroughAnEmptyAttemptAcrossJournalReopen() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let firstStore = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await firstStore.create(fixture.draft(), now: 9)

        let firstAttempt = try await firstStore.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        try await appendAndDeliver(
            fixture.readReceipt(taskID: task.id, attempt: firstAttempt.attempt, sequence: 1),
            to: firstStore, now: 11
        )
        try await firstStore.interrupt(taskID: task.id, attempt: firstAttempt.attempt,
                                       reason: "Provider stopped after the delivered read.", now: 12)

        let secondStore = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let secondAttempt = try await secondStore.beginAfterFreshRevalidation(taskID: task.id, now: 13)
        let secondCheckpoint = try XCTUnwrap(secondAttempt.resumeCheckpoint)
        XCTAssertEqual(secondCheckpoint.evidenceVersion, .taskHistoryV2)
        XCTAssertEqual(secondCheckpoint.receiptCount, 1)
        XCTAssertEqual(secondCheckpoint.deliveredReceiptSequence, 0)
        let secondDigest = try await secondStore.taskHistoryResumeCheckpointDigest(
            taskID: task.id, attempt: secondAttempt.attempt, deliveredReceiptSequence: 0
        )
        XCTAssertEqual(secondCheckpoint.sourceDigest, secondDigest)

        try await secondStore.interrupt(taskID: task.id, attempt: secondAttempt.attempt,
                                        reason: "Provider stopped before attempt two used a tool.", now: 14)

        let thirdStore = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let thirdAttempt = try await thirdStore.beginAfterFreshRevalidation(taskID: task.id, now: 15)
        let thirdCheckpoint = try XCTUnwrap(thirdAttempt.resumeCheckpoint)
        XCTAssertEqual(thirdCheckpoint.evidenceVersion, .taskHistoryV2)
        XCTAssertEqual(thirdCheckpoint.receiptCount, 1)
        XCTAssertEqual(thirdCheckpoint.deliveredReceiptSequence, 0)
        let thirdDigest = try await thirdStore.taskHistoryResumeCheckpointDigest(
            taskID: task.id, attempt: thirdAttempt.attempt, deliveredReceiptSequence: 0
        )
        XCTAssertEqual(thirdCheckpoint.sourceDigest, thirdDigest)
        XCTAssertTrue(thirdCheckpoint.untrustedSummary.contains("Attempt 1 / receipt 1"))
        XCTAssertFalse(thirdCheckpoint.untrustedSummary.contains("Attempt 2 / receipt"),
                       "The empty middle attempt contributes no fabricated receipt evidence.")

        try await appendAndDeliver(
            fixture.readReceipt(taskID: task.id, attempt: thirdAttempt.attempt, sequence: 1),
            to: thirdStore, now: 16
        )
        let currentTasks = try await thirdStore.tasks()
        let current = try XCTUnwrap(currentTasks.first)
        let currentCheckpoint = try XCTUnwrap(current.resumeCheckpoint)
        XCTAssertEqual(current.receipts.map(\.attempt), [1, 3])
        XCTAssertEqual(currentCheckpoint.evidenceVersion, .taskHistoryV2)
        XCTAssertEqual(currentCheckpoint.receiptCount, 2)
        XCTAssertEqual(currentCheckpoint.deliveredReceiptSequence, 1)
        let currentDigest = try await thirdStore.taskHistoryResumeCheckpointDigest(
            taskID: task.id, attempt: thirdAttempt.attempt, deliveredReceiptSequence: 1
        )
        XCTAssertEqual(currentCheckpoint.sourceDigest, currentDigest)
        XCTAssertTrue(currentCheckpoint.untrustedSummary.contains("Attempt 1 / receipt 1"))
        XCTAssertTrue(currentCheckpoint.untrustedSummary.contains("Attempt 3 / receipt 1"))
    }

    func testAutomaticCheckpointClearsForPendingRevokedAndUncertainDelivery() async throws {
        for delivery in [NativeLocalWorkerTaskStore.Delivery.notDeliveredAfterRevocation,
                         .deliveryUncertain] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
            let task = try await store.create(fixture.draft(), now: 9)
            let running = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
            try await appendAndDeliver(
                fixture.readReceipt(taskID: task.id, attempt: running.attempt, sequence: 1),
                to: store, now: 11
            )
            let safeTasks = try await store.tasks()
            let safe = try XCTUnwrap(safeTasks.first)
            XCTAssertFalse(safe.requiresNativeSettlement)
            XCTAssertEqual(safe.resumeCheckpoint?.evidenceVersion, .taskHistoryV2)

            let unresolved = try fixture.readReceipt(taskID: task.id, attempt: running.attempt, sequence: 2)
            try await store.appendHostReceipt(unresolved, now: 12)
            let pendingTasks = try await store.tasks()
            XCTAssertNil(pendingTasks.first?.resumeCheckpoint,
                         "A pending receipt must remove automatic task-history context.")

            try await store.resolveDelivery(
                taskID: task.id, attempt: running.attempt, sequence: unresolved.sequence,
                callID: unresolved.callID, delivery: delivery, now: 13
            )
            let retainedTasks = try await store.tasks()
            let retained = try XCTUnwrap(retainedTasks.first)
            XCTAssertEqual(retained.receipts.last?.delivery, delivery)
            XCTAssertNil(retained.resumeCheckpoint,
                         "A \(delivery) receipt must not restore an automatic checkpoint.")
        }
    }

    func testResumeCheckpointRejectsTaskMismatchAndStaleAttempt() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 9)
        let first = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        let digest = try await store.resumeCheckpointDigest(
            taskID: task.id, attempt: first.attempt, deliveredReceiptSequence: 0
        )
        let mismatched = NativeLocalWorkerTaskStore.ResumeCheckpoint(
            taskID: UUID(), attempt: first.attempt, stage: "Prepared",
            deliveredReceiptSequence: 0, sourceDigest: digest,
            untrustedSummary: "No delivered tool outcomes yet.", createdAtMilliseconds: 11
        )
        do {
            try await store.saveResumeCheckpoint(mismatched, now: 11)
            XCTFail("Expected a checkpoint for another task to be rejected")
        } catch {
            XCTAssertEqual(error as? NativeLocalWorkerTaskStore.StoreError, .invalidCheckpoint)
        }

        try await store.interrupt(taskID: task.id, attempt: first.attempt,
                                  reason: "Provider stopped.", now: 12)
        let second = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 13)
        XCTAssertEqual(second.attempt, 2)
        let stale = NativeLocalWorkerTaskStore.ResumeCheckpoint(
            taskID: task.id, attempt: first.attempt, stage: "Prepared",
            deliveredReceiptSequence: 0, sourceDigest: digest,
            untrustedSummary: "Attempt one summary.", createdAtMilliseconds: 11
        )
        do {
            try await store.saveResumeCheckpoint(stale, now: 14)
            XCTFail("Expected a prior-attempt checkpoint write to be rejected")
        } catch {
            XCTAssertEqual(error as? NativeLocalWorkerTaskStore.StoreError, .invalidCheckpoint)
        }
    }

    func testResumeCheckpointRejectsMissingPendingRevokedAndUncertainBoundaries() async throws {
        for delivery in [NativeLocalWorkerTaskStore.Delivery.pending,
                         .notDeliveredAfterRevocation, .deliveryUncertain] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
            let task = try await store.create(fixture.draft(), now: 9)
            let running = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
            let receipt = try fixture.readReceipt(
                taskID: task.id, attempt: running.attempt, sequence: 1
            )
            try await store.appendHostReceipt(receipt, now: 11)
            if delivery != .pending {
                try await store.resolveDelivery(
                    taskID: task.id, attempt: running.attempt, sequence: 1,
                    callID: receipt.callID, delivery: delivery, now: 12
                )
            }
            do {
                _ = try await store.resumeCheckpointDigest(
                    taskID: task.id, attempt: running.attempt, deliveredReceiptSequence: 1
                )
                XCTFail("Expected \(delivery) boundary to be rejected")
            } catch {
                XCTAssertEqual(error as? NativeLocalWorkerTaskStore.StoreError, .invalidCheckpoint)
            }
        }

        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 9)
        let running = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        try await appendAndDeliver(
            fixture.readReceipt(taskID: task.id, attempt: running.attempt, sequence: 1),
            to: store, now: 11
        )
        do {
            _ = try await store.resumeCheckpointDigest(
                taskID: task.id, attempt: running.attempt, deliveredReceiptSequence: 2
            )
            XCTFail("Expected a missing receipt boundary to be rejected")
        } catch {
            XCTAssertEqual(error as? NativeLocalWorkerTaskStore.StoreError, .invalidCheckpoint)
        }
    }

    func testResumeCheckpointRejectsDigestMismatchAndOversizedSummary() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 9)
        let running = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        try await appendAndDeliver(
            fixture.readReceipt(taskID: task.id, attempt: running.attempt, sequence: 1),
            to: store, now: 11
        )
        let validDigest = try await store.resumeCheckpointDigest(
            taskID: task.id, attempt: running.attempt, deliveredReceiptSequence: 1
        )
        let mismatched = NativeLocalWorkerTaskStore.ResumeCheckpoint(
            taskID: task.id, attempt: running.attempt, stage: "Read complete",
            deliveredReceiptSequence: 1, sourceDigest: fixture.digest("f"),
            untrustedSummary: "Summary.", createdAtMilliseconds: 12
        )
        XCTAssertNotEqual(mismatched.sourceDigest, validDigest)
        do {
            try await store.saveResumeCheckpoint(mismatched, now: 12)
            XCTFail("Expected a mismatched source digest to be rejected")
        } catch {
            XCTAssertEqual(error as? NativeLocalWorkerTaskStore.StoreError, .invalidCheckpoint)
        }

        let oversized = NativeLocalWorkerTaskStore.ResumeCheckpoint(
            taskID: task.id, attempt: running.attempt, stage: "Read complete",
            deliveredReceiptSequence: 1, sourceDigest: validDigest,
            untrustedSummary: String(
                repeating: "x",
                count: NativeLocalWorkerTaskStore.maximumResumeCheckpointSummaryBytes + 1
            ),
            createdAtMilliseconds: 12
        )
        do {
            try await store.saveResumeCheckpoint(oversized, now: 12)
            XCTFail("Expected an oversized untrusted summary to be rejected")
        } catch {
            XCTAssertEqual(error as? NativeLocalWorkerTaskStore.StoreError, .invalidCheckpoint)
        }
    }

    func testVersionOneJournalWithoutResumeCheckpointStillReopens() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 9)
        let newest = try newestFrame(in: fixture.root)
        let payload = try Data(contentsOf: fixture.root.appendingPathComponent(
            ".tasks-v1.payload-\(newest.frame.slot)"
        ))
        XCTAssertFalse(String(decoding: payload, as: UTF8.self).contains("resumeCheckpoint"))

        let reopened = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let reopenedTasks = try await reopened.tasks()
        let restored = try XCTUnwrap(reopenedTasks.first)
        XCTAssertEqual(restored.id, task.id)
        XCTAssertNil(restored.resumeCheckpoint)
    }

    func testVersionTwoDocumentCannotRegainDigestOnlyCompletionSemantics() throws {
        let document = NativeLocalWorkerTaskStore.Document()
        let original = try JSONEncoder().encode(document)
        var payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: original) as? [String: Any]
        )
        payload["version"] = 2
        let downgraded = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])

        XCTAssertThrowsError(
            try JSONDecoder().decode(NativeLocalWorkerTaskStore.Document.self, from: downgraded)
        ) { error in
            XCTAssertEqual(error as? NativeLocalWorkerTaskStore.StoreError, .unsupportedSchema)
        }
    }

    func testLegacyPlantedHardLinkCannotBlockOrAlterNewTransaction() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let victim = fixture.root.appendingPathComponent("innocent-bytes")
        let temporary = fixture.root.appendingPathComponent(".tasks-v1.tmp")
        let original = Data("do not alter me".utf8)
        try original.write(to: victim, options: .atomic)
        XCTAssertEqual(Darwin.link(victim.path, temporary.path), 0)

        _ = try await store.create(fixture.draft(), now: 10)

        var info = stat()
        XCTAssertEqual(Darwin.lstat(victim.path, &info), 0)
        XCTAssertEqual(info.st_nlink, 2)
        XCTAssertEqual(try Data(contentsOf: victim), original)
        XCTAssertEqual(try Data(contentsOf: temporary), original)
    }

    func testPriorAttemptCannotFinishOrCancelAResumedTask() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 9)
        let first = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        try await store.interrupt(taskID: task.id, attempt: first.attempt, reason: "Provider stopped.", now: 11)
        let resumed = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 12)

        do {
            _ = try await store.beginFinalization(taskID: task.id, attempt: first.attempt, now: 13)
            XCTFail("Expected stale completion to be rejected")
        } catch {
            XCTAssertEqual(error as? NativeLocalWorkerTaskStore.StoreError, .invalidTransition)
        }
        do {
            try await store.requestCancellation(taskID: task.id, attempt: first.attempt, now: 13)
            XCTFail("Expected stale cancellation to be rejected")
        } catch {
            XCTAssertEqual(error as? NativeLocalWorkerTaskStore.StoreError, .invalidTransition)
        }
        XCTAssertEqual(resumed.attempt, 2)
    }

    func testRevokedReceiptCannotBecomeChangedFileEvidence() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 9)
        let running = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        let receipt = try fixture.mutationReceipt(taskID: task.id, attempt: running.attempt, sequence: 1)
        try await store.appendHostReceipt(receipt, now: 11)
        try await store.resolveDelivery(taskID: task.id, attempt: running.attempt, sequence: receipt.sequence,
                                        callID: receipt.callID, delivery: .notDeliveredAfterRevocation, now: 11)

        let handoff = try await store.previewHandoff(
            taskID: task.id,
            attempt: running.attempt,
            finalStatusDigest: fixture.digest("a"),
            untrustedNarrative: "Saved deploy.yaml."
        )
        XCTAssertEqual(handoff.changedFiles.map(\.path), ["deploy.yaml"])
        XCTAssertEqual(handoff.unresolved, ["Tool outcome 1 was not delivered after revocation."])
        do {
            _ = try await store.beginFinalization(taskID: task.id, attempt: running.attempt, now: 12)
            XCTFail("A non-delivered tool outcome cannot enter finalization.")
        } catch {
            XCTAssertEqual(error as? NativeLocalWorkerTaskStore.StoreError, .invalidTransition)
        }
        try await store.interrupt(taskID: task.id, attempt: running.attempt,
                                  reason: "Provider stopped after revoked continuation.", now: 13)
        do {
            _ = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 14)
            XCTFail("A revoked continuation must not authorize a fresh attempt that could replay work.")
        } catch {
            XCTAssertEqual(error as? NativeLocalWorkerTaskStore.StoreError, .invalidTransition)
        }
        let tasks = try await store.tasks()
        let retained = try XCTUnwrap(tasks.first)
        XCTAssertEqual(retained.phase, .interrupted)
        XCTAssertTrue(retained.hasUncertainDelivery)
    }

    func testCancellationWithIncompleteCleanupBecomesInterrupted() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 9)
        let running = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        try await store.requestCancellation(taskID: task.id, attempt: running.attempt, now: 11)
        let receipt = try fixture.commandReceipt(taskID: task.id, attempt: running.attempt, sequence: 1,
                                                 status: "cleanupIncomplete", exitCode: -1,
                                                 cleanupIncomplete: true)
        try await appendAndDeliver(receipt, to: store, now: 12)
        try await store.settleCancellation(taskID: task.id, attempt: running.attempt,
                                           reason: "Cancelled by user.", now: 13)
        let tasks = try await store.tasks()
        let stored = try XCTUnwrap(tasks.first)
        XCTAssertEqual(stored.phase, .interrupted)
        XCTAssertEqual(stored.terminalReason, "Cancellation left an unresolved native settlement.")
        do {
            _ = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 14)
            XCTFail("Expected unresolved native settlement to block resume")
        } catch {
            XCTAssertEqual(error as? NativeLocalWorkerTaskStore.StoreError, .invalidTransition)
        }
        do {
            try await store.confirmNativeSettlement(taskID: task.id, attempt: running.attempt,
                                                    reason: "Native command drain completed.", now: 14)
            XCTFail("Cancellation settlement must not reopen task authority")
        } catch {
            XCTAssertEqual(error as? NativeLocalWorkerTaskStore.StoreError, .invalidTransition)
        }
        try await store.confirmCancellationAfterNativeSettlement(
            taskID: task.id,
            attempt: running.attempt,
            reason: "Native command drain completed.",
            now: 15
        )
        let settledTasks = try await store.tasks()
        let settled = try XCTUnwrap(settledTasks.first)
        XCTAssertEqual(settled.phase, .cancelled)
        XCTAssertFalse(settled.requiresNativeSettlement)
        do {
            _ = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 16)
            XCTFail("A cancelled task must not resume")
        } catch {
            XCTAssertEqual(error as? NativeLocalWorkerTaskStore.StoreError, .invalidTransition)
        }
    }

    func testRestartTurnsPendingReceiptIntoVisibleDeliveryUncertainty() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await first.create(fixture.draft(), now: 9)
        let running = try await first.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        let receipt = try fixture.mutationReceipt(taskID: task.id, attempt: running.attempt, sequence: 1)
        _ = try await first.appendHostReceipt(receipt, now: 11)

        let restarted = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let restartedTasks = try await restarted.tasks()
        let interrupted = try XCTUnwrap(restartedTasks.first)
        XCTAssertEqual(interrupted.phase, .interrupted)
        XCTAssertEqual(interrupted.receipts.first?.delivery, .deliveryUncertain)

        do {
            _ = try await restarted.beginAfterFreshRevalidation(taskID: task.id, now: 12)
            XCTFail("A task with an uncertain prior mutation must not resume and risk replay.")
        } catch {
            XCTAssertEqual(error as? NativeLocalWorkerTaskStore.StoreError, .invalidTransition)
        }
        let retainedTasks = try await restarted.tasks()
        let retained = try XCTUnwrap(retainedTasks.first)
        XCTAssertEqual(retained.phase, .interrupted)
        XCTAssertEqual(retained.attempt, 1)
        XCTAssertTrue(retained.hasUncertainDelivery)
    }

    func testInterruptMarksPendingReceiptAsDeliveryUncertainAndRejectsLateDelivery() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 9)
        let running = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        let receipt = try fixture.mutationReceipt(taskID: task.id, attempt: running.attempt, sequence: 1)
        try await store.appendHostReceipt(receipt, now: 11)

        try await store.interrupt(taskID: task.id, attempt: running.attempt,
                                  reason: "Provider stopped before continuation delivery.", now: 12)

        let storedTasks = try await store.tasks()
        let interrupted = try XCTUnwrap(storedTasks.first)
        XCTAssertEqual(interrupted.phase, .interrupted)
        XCTAssertEqual(interrupted.receipts.first?.delivery, .deliveryUncertain)
        XCTAssertNotEqual(interrupted.receipts.first?.delivery, .delivered)
        await assertLateDeliveryIsRejected(receipt, by: store, now: 13)
    }

    func testPauseMarksPendingReceiptAsDeliveryUncertainAndRejectsLateDelivery() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 9)
        let running = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        let receipt = try fixture.readReceipt(taskID: task.id, attempt: running.attempt, sequence: 1)
        try await store.appendHostReceipt(receipt, now: 11)

        try await store.pauseNeedsRevalidation(taskID: task.id, attempt: running.attempt,
                                               reason: "Project access changed before continuation delivery.", now: 12)

        let storedTasks = try await store.tasks()
        let paused = try XCTUnwrap(storedTasks.first)
        XCTAssertEqual(paused.phase, .pausedNeedsRevalidation)
        XCTAssertEqual(paused.receipts.first?.delivery, .deliveryUncertain)
        XCTAssertNotEqual(paused.receipts.first?.delivery, .delivered)
        await assertLateDeliveryIsRejected(receipt, by: store, now: 13)
    }

    func testCancellationMarksPendingReceiptAsDeliveryUncertainAndRejectsLateDelivery() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 9)
        let running = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        try await store.requestCancellation(taskID: task.id, attempt: running.attempt, now: 11)
        let receipt = try fixture.readReceipt(taskID: task.id, attempt: running.attempt, sequence: 1)
        try await store.appendHostReceipt(receipt, now: 12)

        try await store.settleCancellation(taskID: task.id, attempt: running.attempt,
                                           reason: "Cancelled by user.", now: 13)

        let storedTasks = try await store.tasks()
        let cancelled = try XCTUnwrap(storedTasks.first)
        XCTAssertEqual(cancelled.phase, .cancelled)
        XCTAssertEqual(cancelled.receipts.first?.delivery, .deliveryUncertain)
        XCTAssertNotEqual(cancelled.receipts.first?.delivery, .delivered)
        await assertLateDeliveryIsRejected(receipt, by: store, now: 14)
    }

    func testQuarantinedTaskDoesNotBlockAnotherPrivateCheckout() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let unsettledTask = try await store.create(fixture.draft(), now: 9)
        let readyTask = try await store.create(fixture.draft(), now: 10)
        let running = try await store.beginAfterFreshRevalidation(taskID: unsettledTask.id, now: 11)
        let receipt = try fixture.commandReceipt(
            taskID: unsettledTask.id, attempt: running.attempt, sequence: 1,
            status: "cleanupIncomplete", exitCode: -1, cleanupIncomplete: true
        )
        try await store.appendHostReceipt(receipt, now: 12)
        try await store.resolveDelivery(taskID: unsettledTask.id, attempt: running.attempt,
                                        sequence: receipt.sequence, callID: receipt.callID,
                                        delivery: .deliveryUncertain, now: 13)
        try await store.interrupt(taskID: unsettledTask.id, attempt: running.attempt,
                                  reason: "Native command drain is still unresolved.",
                                  requiresNativeSettlement: true, now: 14)

        let started = try await store.beginAfterFreshRevalidation(taskID: readyTask.id, now: 15)
        XCTAssertEqual(started.id, readyTask.id)
        XCTAssertEqual(started.attempt, 1)

        let tasks = try await store.tasks()
        let quarantined = try XCTUnwrap(tasks.first(where: { $0.id == unsettledTask.id }))
        XCTAssertEqual(quarantined.phase, .interrupted)
        XCTAssertTrue(quarantined.requiresNativeSettlement)
        do {
            _ = try await store.beginAfterFreshRevalidation(taskID: unsettledTask.id, now: 16)
            XCTFail("Expected the quarantined task itself to remain blocked")
        } catch {
            XCTAssertEqual(error as? NativeLocalWorkerTaskStore.StoreError, .invalidTransition)
        }
    }

    func testIncompleteCleanupMustResolveThenInterruptBeforeResume() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 9)
        let running = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        let receipt = try fixture.commandReceipt(
            taskID: task.id, attempt: running.attempt, sequence: 1,
            status: "cleanupIncomplete", exitCode: -1, cleanupIncomplete: true
        )
        let reference = try await store.appendHostReceipt(receipt, now: 11)
        XCTAssertEqual(reference.sequence, 1)
        let runningTasks = try await store.tasks()
        XCTAssertEqual(runningTasks.first?.phase, .running)
        try await store.resolveDelivery(
            taskID: task.id, attempt: running.attempt, sequence: reference.sequence,
            callID: reference.callID, delivery: .deliveryUncertain, now: 12
        )
        try await store.interrupt(
            taskID: task.id, attempt: running.attempt,
            reason: "Native command cleanup is incomplete.", requiresNativeSettlement: true, now: 13
        )
        let interruptedTasks = try await store.tasks()
        XCTAssertEqual(interruptedTasks.first?.phase, .interrupted)
        do {
            _ = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 14)
            XCTFail("Expected unresolved native settlement to block resume")
        } catch {
            XCTAssertEqual(error as? NativeLocalWorkerTaskStore.StoreError, .invalidTransition)
        }
    }

    func testWorkerScopeRejectsUnrepresentableTool() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let draft = try fixture.draft()
        XCTAssertThrowsError(
            try NativeLocalWorkerTaskStore.Draft(
                brief: draft.brief, compactPlan: draft.compactPlan,
                allowedPaths: draft.allowedPaths, validationCommands: draft.validationCommands,
                project: draft.project, worktree: draft.worktree,
                scope: .init(toolNames: ["movePath"], approvalMode: "fullAccess")
            )
        )
    }

    func testCopiedReservationCannotBeAdoptedAtAnotherRoot() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        _ = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let copiedRoot = fixture.root.deletingLastPathComponent()
            .appendingPathComponent("FusionLocalWorkerCopied-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: copiedRoot) }
        try FileManager.default.copyItem(at: fixture.root, to: copiedRoot)

        XCTAssertThrowsError(try NativeLocalWorkerTaskStore(rootURL: copiedRoot)) { error in
            XCTAssertEqual(error as? NativeLocalWorkerTaskStore.StoreError, .unsafeStorage)
        }
    }

    func testExplicitHomeVolumeRebindPreservesJournalBytesAndReopensDeviceDrift() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        _ = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let preservedNames = [
            ".tasks-v1.payload-a", ".tasks-v1.payload-b",
            ".tasks-v1.frame-a", ".tasks-v1.frame-b",
        ]
        let before = try Dictionary(uniqueKeysWithValues: preservedNames.map { name in
            (name, try Data(contentsOf: fixture.root.appendingPathComponent(name)))
        })

        let bindingURL = fixture.root.appendingPathComponent(".tasks-v1.binding")
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: bindingURL)) as? [String: Any]
        )
        let recordedDevice = try XCTUnwrap(
            (object["directory"] as? [String: Any])?["device"] as? NSNumber
        ).int64Value
        let driftedDevice = NSNumber(value: recordedDevice + 2)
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
        var driftedBinding = try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
        driftedBinding.append(10)
        try replaceContentsInPlace(of: bindingURL, with: driftedBinding)
        XCTAssertThrowsError(try NativeLocalWorkerTaskStore(rootURL: fixture.root))

        try NativeLocalWorkerTaskStore.authorizeLegacyDeviceRebind(rootURL: fixture.root)
        let reopened = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        XCTAssertNotNil(reopened.authorizedRecoveryVolumeUUID)
        XCTAssertEqual(try Data(contentsOf: bindingURL), driftedBinding)
        for name in preservedNames {
            XCTAssertEqual(
                try Data(contentsOf: fixture.root.appendingPathComponent(name)),
                before[name]
            )
        }

        let lockURL = fixture.root.appendingPathComponent(".tasks-v1.lock")
        try replaceContentsInPlace(of: lockURL, with: Data("tampered proof\n".utf8))
        XCTAssertThrowsError(try NativeLocalWorkerTaskStore(rootURL: fixture.root)) {
            XCTAssertTrue(
                [.unsafeStorage, .corrupt].contains($0 as? NativeLocalWorkerTaskStore.StoreError),
                "A malformed proof must fail closed before journal state is exposed."
            )
        }

        try NativeLocalWorkerTaskStore.authorizeLegacyDeviceRebind(rootURL: fixture.root)
        XCTAssertNotNil(try NativeLocalWorkerTaskStore(rootURL: fixture.root).authorizedDeviceRebind)
        XCTAssertEqual(try Data(contentsOf: bindingURL), driftedBinding)
        for name in preservedNames {
            XCTAssertEqual(
                try Data(contentsOf: fixture.root.appendingPathComponent(name)),
                before[name],
                "Re-authorizing a damaged proof must not rewrite journal state."
            )
        }
    }

    func testCopiedJournalCannotBeAuthorizedByHomeVolumeRebind() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        _ = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let copiedRoot = fixture.root.deletingLastPathComponent()
            .appendingPathComponent("copied-rebind-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: copiedRoot) }
        try FileManager.default.copyItem(at: fixture.root, to: copiedRoot)

        XCTAssertThrowsError(
            try NativeLocalWorkerTaskStore.authorizeLegacyDeviceRebind(rootURL: copiedRoot)
        )
    }

    func testPlantedHardLinkCannotBeAcceptedAsReservedPayload() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let victim = fixture.root.appendingPathComponent("innocent-reservation-victim")
        let payload = fixture.root.appendingPathComponent(".tasks-v1.payload-a")
        let original = Data("do not alter the victim".utf8)
        try original.write(to: victim, options: .atomic)
        try FileManager.default.removeItem(at: payload)
        XCTAssertEqual(Darwin.link(victim.path, payload.path), 0)

        do {
            _ = try await store.create(fixture.draft(), now: 10)
            XCTFail("Expected replaced reservation member to be rejected")
        } catch {
            XCTAssertEqual(error as? NativeLocalWorkerTaskStore.StoreError, .unsafeStorage)
        }
        var info = stat()
        XCTAssertEqual(Darwin.lstat(victim.path, &info), 0)
        XCTAssertEqual(info.st_nlink, 2)
        XCTAssertEqual(try Data(contentsOf: victim), original)
    }

    func testTruncatedNewestPayloadAfterCommittedReceiptFailsClosedInsteadOfRollingBack() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try await commitPendingReceipt(in: fixture)

        let newest = try newestFrame(in: fixture.root)
        XCTAssertEqual(newest.frame.sequence, 4)
        try replaceContentsInPlace(of: fixture.root.appendingPathComponent(".tasks-v1.payload-\(newest.frame.slot)"),
                                   with: Data())

        XCTAssertThrowsError(try NativeLocalWorkerTaskStore(rootURL: fixture.root))
    }

    func testFrameSequenceGapFailsClosed() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try await commitPendingReceipt(in: fixture)

        var newest = try newestFrame(in: fixture.root)
        let predecessor = try predecessorFrame(to: newest, in: fixture.root)
        XCTAssertEqual(newest.frame.sequence, predecessor.frame.sequence + 1)
        XCTAssertEqual(newest.frame.previousFrameSHA256, sha256(try Data(contentsOf: predecessor.url)))
        newest.frame.sequence += 1
        try replaceContentsInPlace(of: newest.url, with: try canonicalFrameBytes(newest.frame))

        XCTAssertThrowsError(try NativeLocalWorkerTaskStore(rootURL: fixture.root))
    }

    func testMismatchedFramePredecessorHashFailsClosed() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try await commitPendingReceipt(in: fixture)

        var newest = try newestFrame(in: fixture.root)
        let predecessor = try predecessorFrame(to: newest, in: fixture.root)
        XCTAssertEqual(newest.frame.sequence, predecessor.frame.sequence + 1)
        XCTAssertEqual(newest.frame.previousFrameSHA256, sha256(try Data(contentsOf: predecessor.url)))
        newest.frame.previousFrameSHA256 = String(repeating: "0", count: 64)
        try replaceContentsInPlace(of: newest.url, with: try canonicalFrameBytes(newest.frame))

        XCTAssertThrowsError(try NativeLocalWorkerTaskStore(rootURL: fixture.root))
    }

    private func appendAndDeliver(_ receipt: NativeLocalWorkerTaskStore.Receipt,
                                  to store: NativeLocalWorkerTaskStore,
                                  now: Int64) async throws {
        try await store.appendHostReceipt(receipt, now: now)
        try await store.resolveDelivery(taskID: receipt.taskID, attempt: receipt.attempt,
                                        sequence: receipt.sequence, callID: receipt.callID,
                                        delivery: .delivered, now: now)
    }

    private func makeCompletionOnlyResumedTask(
        fixture: Fixture,
        store: NativeLocalWorkerTaskStore
    ) async throws -> NativeLocalWorkerTaskStore.Task {
        let task = try await store.create(fixture.draft(), now: 9)
        let first = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        try await appendAndDeliver(
            fixture.noMutationReceipt(
                taskID: task.id,
                attempt: first.attempt,
                sequence: 1,
                toolName: "readFileRange"
            ),
            to: store,
            now: 11
        )
        try await appendAndDeliver(
            fixture.mutationReceipt(taskID: task.id, attempt: first.attempt, sequence: 2),
            to: store,
            now: 12
        )
        try await appendAndDeliver(
            fixture.commandReceipt(taskID: task.id, attempt: first.attempt, sequence: 3),
            to: store,
            now: 13
        )
        try await appendAndDeliver(
            fixture.readReceipt(taskID: task.id, attempt: first.attempt, sequence: 4),
            to: store,
            now: 14
        )
        try await store.interrupt(
            taskID: task.id,
            attempt: first.attempt,
            reason: "Provider connection ended.",
            now: 15
        )
        return try await store.beginAfterFreshRevalidation(taskID: task.id, now: 16)
    }

    private func assertLateDeliveryIsRejected(_ receipt: NativeLocalWorkerTaskStore.Receipt,
                                              by store: NativeLocalWorkerTaskStore,
                                              now: Int64) async {
        do {
            try await store.resolveDelivery(taskID: receipt.taskID, attempt: receipt.attempt,
                                            sequence: receipt.sequence, callID: receipt.callID,
                                            delivery: .delivered, now: now)
            XCTFail("Expected late delivery resolution to be rejected")
        } catch {
            XCTAssertEqual(error as? NativeLocalWorkerTaskStore.StoreError, .staleReceipt)
        }
    }

    private func commitPendingReceipt(in fixture: Fixture) async throws {
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let task = try await store.create(fixture.draft(), now: 9)
        let running = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 10)
        let receipt = try fixture.readReceipt(taskID: task.id, attempt: running.attempt, sequence: 1)
        _ = try await store.appendHostReceipt(receipt, now: 11)
    }

    private func newestFrame(in root: URL) throws -> StoredFrame {
        guard let newest = try frameRecords(in: root).max(by: {
            $0.frame.sequence < $1.frame.sequence
        }) else {
            throw NativeLocalWorkerTaskStore.StoreError.corrupt
        }
        return newest
    }

    private func predecessorFrame(to newest: StoredFrame, in root: URL) throws -> StoredFrame {
        guard let predecessor = try frameRecords(in: root).first(where: {
            $0.frame.sequence == newest.frame.sequence - 1
        }) else {
            throw NativeLocalWorkerTaskStore.StoreError.corrupt
        }
        return predecessor
    }

    private func frameRecords(in root: URL) throws -> [StoredFrame] {
        try ["a", "b"].map { slot in
            let url = root.appendingPathComponent(".tasks-v1.frame-\(slot)")
            return .init(url: url, frame: try JSONDecoder().decode(PersistedFrame.self,
                                                                     from: Data(contentsOf: url)))
        }
    }

    private func canonicalFrameBytes(_ frame: PersistedFrame) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var bytes = try encoder.encode(frame)
        bytes.append(10)
        return bytes
    }

    private func replaceContentsInPlace(of url: URL, with bytes: Data) throws {
        let descriptor = Darwin.open(url.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        defer { Darwin.close(descriptor) }
        guard Darwin.ftruncate(descriptor, 0) == 0, Darwin.lseek(descriptor, 0, SEEK_SET) == 0 else {
            throw POSIXError(.EIO)
        }
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                guard let base = raw.baseAddress else { throw POSIXError(.EIO) }
                let written = Darwin.write(descriptor, base.advanced(by: offset), raw.count - offset)
                guard written > 0 else { throw POSIXError(.EIO) }
                offset += written
            }
        }
        guard Darwin.fsync(descriptor) == 0 else { throw POSIXError(.EIO) }
    }

    private func sha256(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private struct StoredFrame {
        let url: URL
        var frame: PersistedFrame
    }

    private struct PersistedFrame: Codable {
        let domain: String
        let version: Int
        let storeID: UUID
        var sequence: Int
        let slot: String
        var byteCount: Int
        var sha256: String
        var previousFrameSHA256: String
    }

    private final class Fixture {
        let root: URL
        let validationCommand = "swift test --filter NativeLocalWorkerTaskStoreTests"
        let validationCommandID = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"

        init() throws {
            root = FusionTestHomeVolume.baseDirectory
                .appendingPathComponent("FusionLocalWorkerTaskStore-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            guard chmod(root.path, 0o700) == 0 else { throw POSIXError(.EPERM) }
        }

        func remove() {
            try? FileManager.default.removeItem(at: root)
        }

        func digest(_ character: Character) -> String {
            String(repeating: character, count: 64)
        }

        func gitEvidence(branch: String, digestOverride: String? = nil) throws -> NativeLocalWorkerGitEvidence.Evidence {
            let head = String(repeating: "b", count: 40)
            let statusBytes = Data("# branch.oid \(head)\0# branch.head \(branch)\0".utf8)
            let status = try GitStatusParser.parse(statusBytes)
            let diff = Data()
            return .init(
                head: head,
                status: status,
                statusBytes: statusBytes,
                diff: diff,
                digest: digestOverride ?? NativeLocalWorkerGitEvidence.evidenceDigest(
                    status: statusBytes,
                    diff: diff
                )
            )
        }

        func draft(taskID: UUID = UUID(),
                   validationCommands: [String]? = nil,
                   validationCommandIDs: [String]? = nil,
                   allowedPaths: [String]? = nil) throws -> NativeLocalWorkerTaskStore.Draft {
            let commands = validationCommands ?? [validationCommand]
            let commandIDs = validationCommandIDs ?? [validationCommandID]
            return try NativeLocalWorkerTaskStore.Draft(
                taskID: taskID,
                brief: "Inspect the checked-out worktree and make the requested change.",
                compactPlan: "Read the target, apply the minimal edit, run the named check, and report receipts.",
                allowedPaths: allowedPaths ?? ["README.md", "deploy.yaml"],
                validationCommands: commands, validationCommandIDs: commandIDs,
                project: .init(profileID: "profile", grantID: "grant", grantRevision: 1,
                               rootIdentity: "project-root", displayName: "Project", persistence: "sessionOnly"),
                worktree: .init(relativePath: ".", repositoryIdentity: "repository", rootIdentity: "worktree",
                                baseHEAD: String(repeating: "a", count: 40), branch: "codex/local-worker-test",
                                statusDigest: digest("b")),
                scope: .init(toolNames: ["readFile", "createFile", "runCommand"], approvalMode: "fullAccess")
            )
        }

        func readReceipt(taskID: UUID, attempt: Int, sequence: Int) throws -> NativeLocalWorkerTaskStore.Receipt {
            try .init(taskID: taskID, attempt: attempt, sequence: sequence,
                      callID: UUID().uuidString.lowercased(), toolName: "readFile",
                      argumentsDigest: digest("c"), finishedAtMilliseconds: Int64(sequence),
                      kind: .read, path: "README.md", byteCount: 42, sha256: digest("d"))
        }

        func mutationReceipt(taskID: UUID, attempt: Int, sequence: Int,
                             path: String = "deploy.yaml") throws -> NativeLocalWorkerTaskStore.Receipt {
            try .init(taskID: taskID, attempt: attempt, sequence: sequence,
                      callID: UUID().uuidString.lowercased(), toolName: "createFile",
                      argumentsDigest: digest("e"), finishedAtMilliseconds: Int64(sequence),
                      kind: .mutation, path: path, byteCount: 158, sha256: digest("f"))
        }

        func noMutationReceipt(taskID: UUID, attempt: Int, sequence: Int,
                               toolName: String) throws -> NativeLocalWorkerTaskStore.Receipt {
            try .init(taskID: taskID, attempt: attempt, sequence: sequence,
                      callID: UUID().uuidString.lowercased(), toolName: toolName,
                      argumentsDigest: digest("0"), finishedAtMilliseconds: Int64(sequence),
                      kind: .noMutation,
                      detail: "Native \(toolName) did not return verified content.")
        }

        func commandReceipt(taskID: UUID, attempt: Int, sequence: Int,
                            status: String = "completed", exitCode: Int = 0,
                            cleanupIncomplete: Bool = false,
                            command: String? = nil,
                            commandID: String? = nil) throws -> NativeLocalWorkerTaskStore.Receipt {
            let outcome = NativeLocalWorkerTaskStore.CommandOutcome(
                status: status, exitCode: exitCode, terminationSignal: 0,
                truncated: false, timedOut: false, cancelled: false, launched: true,
                cleanupIncomplete: cleanupIncomplete, workspaceChanged: false,
                outputDigest: digest("a"), message: "Focused check passed."
            )
            let declaration = try NativeLocalWorkerTaskStore.ValidationCommand(
                id: commandID ?? validationCommandID, command: command ?? validationCommand
            )
            return try .init(taskID: taskID, attempt: attempt, sequence: sequence,
                             callID: UUID().uuidString.lowercased(), toolName: "runCommand",
                             argumentsDigest: try NativeLocalWorkerTaskStore.declaredCommandArgumentsDigest(
                                 commandID: declaration.id
                             ), commandID: declaration.id,
                             commandDefinitionDigest: declaration.definitionDigest,
                             finishedAtMilliseconds: Int64(sequence),
                             kind: .command, command: outcome)
        }
    }
}
