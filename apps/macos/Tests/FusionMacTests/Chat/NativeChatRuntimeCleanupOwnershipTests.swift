import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeChatRuntimeCleanupOwnershipTests: XCTestCase {
    func testSettledCleanupKeepsRetryingOriginalAcknowledgmentWithoutReplayingProducer() async throws {
        let fixture = try await makeFixture()
        let owner = runOwner(threadID: fixture.thread.id, generation: 1, requestID: "pending-acknowledgment")
        let probe = PreparedRunProbe(cleanupState: .settled, events: [.accepted], acknowledgmentAllowed: false)
        probe.acknowledgmentRejected.expectedFulfillmentCount = 3
        let prepared = probe.makePrepared(requestID: owner.requestID)
        try fixture.library.reserveRun(owner) { prepared }
        let joined = try fixture.library.startOwnedRun(owner) { await probe.consume(prepared) }
        await joined.value
        await fulfillment(of: [probe.acknowledgmentRejected], timeout: 3)
        XCTAssertTrue(fixture.library.isCurrent(owner))
        XCTAssertFalse(fixture.library.canStartRun(threadID: owner.threadID))
        XCTAssertEqual(fixture.library.runtimeCleanupState(threadID: owner.threadID), .pending)
        probe.allowAcknowledgment()
        await fulfillment(of: [probe.cleanupAcknowledged], timeout: 3)
        XCTAssertFalse(fixture.library.isCurrent(owner))
        XCTAssertTrue(fixture.library.canStartRun(threadID: owner.threadID))
        XCTAssertEqual(probe.startCount, 1)
        XCTAssertEqual(probe.acknowledgmentCount, 1)
        XCTAssertEqual(probe.cancellationCount, 0)
    }

    func testReturnedProducerKeepsLibraryAndThreadRetainedWhileCleanupIsPending() async throws {
        let ownerID = LocalProfileID()
        let storage = NativeChatThreadMemoryStorage(
            document: try NativeChatLibraryDocument(ownerID: ownerID)
        )
        var library: NativeChatLibraryService? = NativeChatLibraryService(
            ownerID: ownerID,
            profile: CleanupOwnershipProfile(ownerID),
            storage: storage
        )
        await library?.load()
        let thread = try await XCTUnwrap(library).createThread()
        let pane = NativeChatPaneStore(
            paneID: UUID(),
            runtime: CleanupOwnershipRuntime(),
            provider: .developerDefault,
            library: library
        )
        pane.select(threadID: thread.id)
        pane.draft = "next prompt"
        XCTAssertTrue(pane.canSend)
        let owner = runOwner(threadID: thread.id, generation: 1, requestID: "pending-cleanup")
        let probe = PreparedRunProbe(cleanupState: .pending, events: [.accepted])
        let prepared = probe.makePrepared(requestID: owner.requestID)

        try XCTUnwrap(library).reserveRun(owner) { prepared }
        var joined: Task<Void, Never>? = try XCTUnwrap(library).startOwnedRun(owner) {
            await probe.consume(prepared)
        }
        await joined?.value
        await fulfillment(of: [probe.cleanupObserved], timeout: 3)

        try await assertPendingCleanup(library, owner: owner, threadID: thread.id)
        XCTAssertFalse(pane.canSend)

        weak var retainedLibrary = library
        joined = nil
        library = nil
        let retained = try XCTUnwrap(retainedLibrary)
        XCTAssertNotNil(retained.thread(id: thread.id))

        probe.setCleanupState(.settled)
        let settledDrain = await retained.drain(threadID: thread.id)
        XCTAssertTrue(settledDrain)
        XCTAssertFalse(retained.isCurrent(owner))
        XCTAssertTrue(pane.canSend)
        XCTAssertEqual(probe.acknowledgmentCount, 1)
        XCTAssertTrue(probe.consumerErrors.isEmpty)
    }

    func testSettledNativeCleanupCannotAcknowledgeUntilExactProducerReturns() async throws {
        let fixture = try await makeFixture()
        let owner = runOwner(threadID: fixture.thread.id, generation: 1, requestID: "held-producer")
        let probe = PreparedRunProbe(cleanupState: .settled, events: [.accepted])
        let prepared = probe.makePrepared(requestID: owner.requestID)
        let producerGate = CleanupOwnershipGate()

        try fixture.library.reserveRun(owner) { prepared }
        let joined = try fixture.library.startOwnedRun(owner) {
            await probe.consume(prepared)
            await producerGate.hold()
        }
        await fulfillment(of: [producerGate.entered], timeout: 3)

        joined.cancel()
        await fulfillment(of: [probe.cleanupObserved], timeout: 3)
        fixture.library.releaseRun(owner)

        XCTAssertTrue(fixture.library.isCurrent(owner))
        XCTAssertEqual(fixture.library.runtimeCleanupState(threadID: owner.threadID), .pending)
        XCTAssertEqual(probe.acknowledgmentCount, 0)
        XCTAssertEqual(probe.cancellationCount, 1)
        let heldDrain = await fixture.library.drain(threadID: owner.threadID)
        XCTAssertFalse(heldDrain, "A drain must report the exact attached producer as pending")
        XCTAssertEqual(probe.acknowledgmentCount, 0)

        producerGate.release()
        await joined.value
        let drained = await fixture.library.drain(threadID: owner.threadID)
        XCTAssertTrue(drained)
        XCTAssertFalse(fixture.library.isCurrent(owner))
        XCTAssertEqual(probe.acknowledgmentCount, 1)
        XCTAssertEqual(probe.cancellationCount, 1)
        XCTAssertTrue(probe.consumerErrors.isEmpty)
    }

    func testCancelledQuitThawsAfterHeldProducerAndRuntimeCleanupSettle() async throws {
        let ownerID = LocalProfileID()
        let profile = CleanupOwnershipMintGateProfile(ownerID)
        let library = NativeChatLibraryService(
            ownerID: ownerID,
            profile: profile,
            storage: NativeChatThreadMemoryStorage(
                document: try NativeChatLibraryDocument(ownerID: ownerID)
            )
        )
        await library.load()
        let thread = try await library.createThread()
        let owner = runOwner(threadID: thread.id, generation: 1, requestID: "cancelled-quit")
        let probe = PreparedRunProbe(cleanupState: .settled, events: [.accepted])
        let prepared = probe.makePrepared(requestID: owner.requestID)
        let producerGate = CleanupOwnershipGate()

        try library.reserveRun(owner) { prepared }
        let joined = try library.startOwnedRun(owner) {
            await probe.consume(prepared)
            await producerGate.hold()
        }
        await fulfillment(of: [producerGate.entered], timeout: 3)

        profile.holdNextMint()
        let rename = Task { @MainActor in
            try await library.rename(
                threadID: thread.id,
                expectedRevision: thread.revision,
                title: "must not publish after freeze"
            )
        }
        await fulfillment(of: [profile.mintHeld], timeout: 3)

        let quit = try XCTUnwrap(library.prepareForNativeQuit())
        XCTAssertTrue(quit.freeze())
        XCTAssertEqual(library.state, .shuttingDown)
        quit.cancel()
        let earlyThaw = await library.cancelShutdownAndWait()

        XCTAssertFalse(earlyThaw)
        XCTAssertEqual(library.state, .shuttingDown)
        XCTAssertTrue(library.isCurrent(owner))
        XCTAssertFalse(library.isWriteRecoveryRequired)

        producerGate.release()
        await joined.value
        await fulfillment(of: [probe.cleanupAcknowledged], timeout: 3)

        XCTAssertEqual(library.state, .shuttingDown)
        XCTAssertFalse(library.isCurrent(owner))
        XCTAssertEqual(probe.cancellationCount, 1)
        XCTAssertEqual(probe.acknowledgmentCount, 1)
        XCTAssertFalse(library.isWriteRecoveryRequired)

        profile.releaseMint()
        do {
            _ = try await rename.value
            XCTFail("A mutation held before Quit published after the freeze")
        } catch let error as NativeChatLibraryServiceError {
            XCTAssertEqual(error, .shuttingDown)
        }
        XCTAssertEqual(library.state, .ready)
        XCTAssertEqual(library.thread(id: thread.id)?.title, thread.title)
        XCTAssertTrue(probe.consumerErrors.isEmpty)
    }

    func testCancelWhileReservedSealsAdapterAndRejectsLateProducerStart() async throws {
        let fixture = try await makeFixture()
        let owner = runOwner(threadID: fixture.thread.id, generation: 1, requestID: "reserved-cancel")
        let probe = PreparedRunProbe(cleanupState: .settled, events: [.accepted])
        let prepared = probe.makePrepared(requestID: owner.requestID)

        try fixture.library.reserveRun(owner) { prepared }
        fixture.library.cancelRun(owner)

        XCTAssertEqual(probe.cancellationCount, 1)
        XCTAssertEqual(probe.startCount, 0)
        XCTAssertThrowsError(try fixture.library.startOwnedRun(owner) {}) {
            XCTAssertEqual($0 as? NativeChatLibraryServiceError, .staleSelection)
        }
        XCTAssertEqual(probe.startCount, 0)
        await fulfillment(of: [probe.cleanupObserved], timeout: 3)
        let drained = await fixture.library.drain(threadID: owner.threadID)
        XCTAssertTrue(drained)
        XCTAssertFalse(fixture.library.isCurrent(owner))
        XCTAssertEqual(probe.acknowledgmentCount, 1)
    }

    func testStaleOwnerCallbacksCannotReleaseOrCancelSameThreadSuccessor() async throws {
        let fixture = try await makeFixture()
        let first = runOwner(threadID: fixture.thread.id, generation: 1, requestID: "first")
        let firstProbe = PreparedRunProbe(cleanupState: .settled, events: [])
        let firstPrepared = firstProbe.makePrepared(requestID: first.requestID)

        try fixture.library.reserveRun(first) { firstPrepared }
        fixture.library.cancelRun(first)
        let firstDrain = await fixture.library.drain(threadID: first.threadID)
        XCTAssertTrue(firstDrain)
        XCTAssertFalse(fixture.library.isCurrent(first))

        let successor = NativeChatRunOwner(
            paneID: first.paneID,
            threadID: first.threadID,
            selectionGeneration: 2,
            requestID: "successor"
        )
        let successorProbe = PreparedRunProbe(cleanupState: .pending, events: [.accepted])
        let successorPrepared = successorProbe.makePrepared(requestID: successor.requestID)
        try fixture.library.reserveRun(successor) { successorPrepared }

        fixture.library.releaseRun(first)
        fixture.library.cancelRun(first)

        XCTAssertTrue(fixture.library.isCurrent(successor))
        XCTAssertEqual(successorProbe.cancellationCount, 0)
        XCTAssertEqual(successorProbe.acknowledgmentCount, 0)
        XCTAssertEqual(fixture.library.runtimeCleanupState(threadID: successor.threadID), .pending)

        successorProbe.setCleanupState(.settled)
        fixture.library.cancelRun(successor)
        let successorDrain = await fixture.library.drain(threadID: successor.threadID)
        XCTAssertTrue(successorDrain)
        XCTAssertFalse(fixture.library.isCurrent(successor))
        XCTAssertEqual(successorProbe.acknowledgmentCount, 1)
    }

    func testUnknownRuntimeOwnershipDoesNotMasqueradeAsWriteRecoveryFailure() async throws {
        let fixture = try await makeFixture()
        let owner = runOwner(threadID: fixture.thread.id, generation: 1, requestID: "unknown-owner")
        let probe = PreparedRunProbe(cleanupState: .ownershipUnknown, events: [.accepted])
        let prepared = probe.makePrepared(requestID: owner.requestID)

        try fixture.library.reserveRun(owner) { prepared }
        let joined = try fixture.library.startOwnedRun(owner) {
            await probe.consume(prepared)
        }
        await joined.value
        await fulfillment(of: [probe.cleanupObserved], timeout: 3)

        let firstDrain = await fixture.library.drain(threadID: owner.threadID)
        XCTAssertFalse(firstDrain)
        XCTAssertEqual(fixture.library.runtimeCleanupState(threadID: owner.threadID), .ownershipUnknown)
        XCTAssertTrue(fixture.library.isCurrent(owner))
        XCTAssertFalse(fixture.library.isWriteRecoveryRequired)
        XCTAssertNotNil(fixture.library.thread(id: owner.threadID))
        XCTAssertEqual(probe.acknowledgmentCount, 0)

        probe.setCleanupState(.settled)
        let secondDrain = await fixture.library.drain(threadID: owner.threadID)
        XCTAssertFalse(secondDrain)
        XCTAssertEqual(fixture.library.runtimeCleanupState(threadID: owner.threadID), .ownershipUnknown)
        XCTAssertFalse(fixture.library.isWriteRecoveryRequired)
        XCTAssertEqual(probe.acknowledgmentCount, 0)
    }

    func testNormalCompletionRemainsCompleteAndUsesFinishCleanup() async throws {
        let fixture = try await makeFixture()
        let owner = runOwner(threadID: fixture.thread.id, generation: 1, requestID: "normal-completion")
        let completedText = "owned response"
        let probe = PreparedRunProbe(
            cleanupState: .settled,
            events: [.accepted, .completed(text: completedText, finishReason: "stop", usage: nil)]
        )
        let prepared = probe.makePrepared(requestID: owner.requestID)

        try fixture.library.reserveRun(owner) { prepared }
        _ = try await fixture.library.beginExecution(
            prompt: "Question",
            userMessageID: UUID(),
            assistantMessageID: UUID(),
            provider: .developerDefault,
            owner: owner
        )
        let joined = try fixture.library.startOwnedRun(owner) {
            do {
                for try await event in prepared.events() {
                    guard case .completed(let text, let finishReason, let usage) = event else { continue }
                    _ = try await fixture.library.completeExecution(
                        text: text,
                        finishReason: finishReason,
                        usage: usage,
                        owner: owner
                    )
                }
            } catch {
                probe.recordConsumerError(error)
            }
        }
        await joined.value
        await fulfillment(of: [probe.cleanupObserved], timeout: 3)
        let drained = await fixture.library.drain(threadID: owner.threadID)
        XCTAssertTrue(drained)

        let saved = try XCTUnwrap(fixture.library.thread(id: owner.threadID))
        XCTAssertEqual(saved.executions.first?.status, .complete)
        XCTAssertEqual(saved.messages.filter { $0.role == .assistant }.map(\.content), [completedText])
        XCTAssertFalse(fixture.library.isCurrent(owner))
        XCTAssertEqual(probe.cancellationCount, 0)
        XCTAssertFalse(probe.cleanupModes.isEmpty)
        XCTAssertTrue(probe.cleanupModes.allSatisfy { $0 == .finish })
        XCTAssertEqual(probe.acknowledgmentCount, 1)
        XCTAssertTrue(probe.consumerErrors.isEmpty)
    }

    func testDeleteWaitsForPendingCleanupThenDeletesOnceWithItsOriginalConfirmation() async throws {
        let fixture = try await makeFixture()
        let owner = runOwner(threadID: fixture.thread.id, generation: 1, requestID: "delete-pending-cleanup")
        let probe = PreparedRunProbe(cleanupState: .pending, events: [.accepted])
        let prepared = probe.makePrepared(requestID: owner.requestID)
        let producerGate = CleanupOwnershipGate()

        try fixture.library.reserveRun(owner) { prepared }
        let joined = try fixture.library.startOwnedRun(owner) {
            await probe.consume(prepared)
            await producerGate.hold()
        }
        await fulfillment(of: [producerGate.entered], timeout: 3)

        let confirmation = try XCTUnwrap(fixture.library.makeDeleteConfirmation(threadID: fixture.thread.id))
        let generationBeforeDelete = fixture.library.generation
        let deleting = Task { @MainActor in
            try await fixture.library.delete(confirmation, runtimeCleanupWait: .seconds(10))
        }
        await fulfillment(of: [probe.cleanupObserved], timeout: 3)

        XCTAssertNil(fixture.library.makeDeleteConfirmation(threadID: fixture.thread.id))
        XCTAssertNotNil(fixture.library.thread(id: fixture.thread.id))

        probe.setCleanupState(.settled)
        XCTAssertNotNil(fixture.library.thread(id: fixture.thread.id), "A settled cleanup cannot replace the held producer proof")

        producerGate.release()
        try await deleting.value

        XCTAssertNil(fixture.library.thread(id: fixture.thread.id))
        XCTAssertEqual(fixture.library.generation, generationBeforeDelete + 1)
        XCTAssertEqual(probe.cancellationCount, 1)
        XCTAssertEqual(probe.acknowledgmentCount, 1)
        XCTAssertTrue(probe.consumerErrors.isEmpty)
        await joined.value
    }

    func testDeleteWaitsForHeldProducerAfterNativeCleanupIsSettled() async throws {
        let fixture = try await makeFixture()
        let owner = runOwner(threadID: fixture.thread.id, generation: 1, requestID: "delete-held-producer")
        let probe = PreparedRunProbe(cleanupState: .settled, events: [.accepted])
        let prepared = probe.makePrepared(requestID: owner.requestID)
        let producerGate = CleanupOwnershipGate()

        try fixture.library.reserveRun(owner) { prepared }
        let joined = try fixture.library.startOwnedRun(owner) {
            await probe.consume(prepared)
            await producerGate.hold()
        }
        await fulfillment(of: [producerGate.entered], timeout: 3)

        let confirmation = try XCTUnwrap(fixture.library.makeDeleteConfirmation(threadID: fixture.thread.id))
        let deleting = Task { @MainActor in
            try await fixture.library.delete(confirmation, runtimeCleanupWait: .seconds(10))
        }
        await fulfillment(of: [probe.cleanupObserved], timeout: 3)

        XCTAssertTrue(fixture.library.isCurrent(owner))
        XCTAssertNotNil(fixture.library.thread(id: fixture.thread.id))
        XCTAssertEqual(fixture.library.runtimeCleanupState(threadID: fixture.thread.id), .pending)
        XCTAssertEqual(probe.acknowledgmentCount, 0)

        producerGate.release()
        try await deleting.value

        XCTAssertNil(fixture.library.thread(id: fixture.thread.id))
        XCTAssertEqual(probe.cancellationCount, 1)
        XCTAssertEqual(probe.acknowledgmentCount, 1)
        XCTAssertTrue(probe.consumerErrors.isEmpty)
        await joined.value
    }

    func testDeleteTimeoutRetainsThreadAndLaterCleanupDoesNotResumeDeletion() async throws {
        let fixture = try await makeFixture()
        let owner = runOwner(threadID: fixture.thread.id, generation: 1, requestID: "delete-cleanup-timeout")
        let probe = PreparedRunProbe(cleanupState: .pending, events: [.accepted])
        let prepared = probe.makePrepared(requestID: owner.requestID)
        let producerGate = CleanupOwnershipGate()

        try fixture.library.reserveRun(owner) { prepared }
        let joined = try fixture.library.startOwnedRun(owner) {
            await probe.consume(prepared)
            await producerGate.hold()
        }
        await fulfillment(of: [producerGate.entered], timeout: 3)

        let confirmation = try XCTUnwrap(fixture.library.makeDeleteConfirmation(threadID: fixture.thread.id))
        let deleting = Task { @MainActor in
            try await fixture.library.delete(confirmation, runtimeCleanupWait: .milliseconds(75))
        }
        await fulfillment(of: [probe.cleanupObserved], timeout: 3)

        do {
            try await deleting.value
            XCTFail("Delete succeeded after its runtime cleanup wait expired")
        } catch let error as NativeChatLibraryServiceError {
            XCTAssertEqual(error, .runtimeCleanupPending)
        }
        XCTAssertNotNil(fixture.library.thread(id: fixture.thread.id))
        XCTAssertNotNil(fixture.library.makeDeleteConfirmation(threadID: fixture.thread.id))

        probe.setCleanupState(.settled)
        producerGate.release()
        await joined.value
        await fulfillment(of: [probe.cleanupAcknowledged], timeout: 3)

        XCTAssertNotNil(fixture.library.thread(id: fixture.thread.id), "Cleanup must not resume a timed-out delete")
        XCTAssertTrue(fixture.library.canStartRun(threadID: fixture.thread.id))
        XCTAssertEqual(probe.acknowledgmentCount, 1)
    }

    func testCancellingDeleteRetainsThreadAndLaterCleanupDoesNotResumeDeletion() async throws {
        let fixture = try await makeFixture()
        let owner = runOwner(threadID: fixture.thread.id, generation: 1, requestID: "delete-cleanup-cancel")
        let probe = PreparedRunProbe(cleanupState: .pending, events: [.accepted])
        let prepared = probe.makePrepared(requestID: owner.requestID)
        let producerGate = CleanupOwnershipGate()

        try fixture.library.reserveRun(owner) { prepared }
        let joined = try fixture.library.startOwnedRun(owner) {
            await probe.consume(prepared)
            await producerGate.hold()
        }
        await fulfillment(of: [producerGate.entered], timeout: 3)

        let confirmation = try XCTUnwrap(fixture.library.makeDeleteConfirmation(threadID: fixture.thread.id))
        let deleting = Task { @MainActor in
            try await fixture.library.delete(confirmation, runtimeCleanupWait: .seconds(10))
        }
        await fulfillment(of: [probe.cleanupObserved], timeout: 3)
        deleting.cancel()

        do {
            try await deleting.value
            XCTFail("Cancelling delete did not cancel the cleanup wait")
        } catch is CancellationError {
            // Expected: the wait is cancellable before it can commit deletion.
        }
        XCTAssertNotNil(fixture.library.thread(id: fixture.thread.id))
        XCTAssertNotNil(fixture.library.makeDeleteConfirmation(threadID: fixture.thread.id))

        probe.setCleanupState(.settled)
        producerGate.release()
        await joined.value
        await fulfillment(of: [probe.cleanupAcknowledged], timeout: 3)

        XCTAssertNotNil(fixture.library.thread(id: fixture.thread.id), "Cleanup must not resume a cancelled delete")
        XCTAssertTrue(fixture.library.canStartRun(threadID: fixture.thread.id))
        XCTAssertEqual(probe.acknowledgmentCount, 1)
    }

    func testDeleteRejectsUnknownCapturedCleanupWithoutRemovingThread() async throws {
        let fixture = try await makeFixture()
        let owner = runOwner(threadID: fixture.thread.id, generation: 1, requestID: "delete-unknown-cleanup")
        let probe = PreparedRunProbe(cleanupState: .ownershipUnknown, events: [.accepted])
        let prepared = probe.makePrepared(requestID: owner.requestID)
        let producerGate = CleanupOwnershipGate()

        try fixture.library.reserveRun(owner) { prepared }
        let joined = try fixture.library.startOwnedRun(owner) {
            await probe.consume(prepared)
            await producerGate.hold()
        }
        await fulfillment(of: [producerGate.entered], timeout: 3)

        let confirmation = try XCTUnwrap(fixture.library.makeDeleteConfirmation(threadID: fixture.thread.id))
        let deleting = Task { @MainActor in
            try await fixture.library.delete(confirmation, runtimeCleanupWait: .seconds(10))
        }
        await fulfillment(of: [probe.cleanupObserved], timeout: 3)

        do {
            try await deleting.value
            XCTFail("Delete accepted unknown runtime cleanup ownership")
        } catch let error as NativeChatLibraryServiceError {
            XCTAssertEqual(error, .runtimeCleanupUnknown)
        }
        XCTAssertNotNil(fixture.library.thread(id: fixture.thread.id))
        XCTAssertNotNil(fixture.library.makeDeleteConfirmation(threadID: fixture.thread.id))

        producerGate.release()
        await joined.value
        XCTAssertNotNil(fixture.library.thread(id: fixture.thread.id), "Unknown cleanup ownership must never auto-delete")
        XCTAssertEqual(fixture.library.runtimeCleanupState(threadID: fixture.thread.id), .ownershipUnknown)
    }

    func testDeleteWaitDoesNotCancelOrBlockAdmissionForUnrelatedThread() async throws {
        let fixture = try await makeFixture()
        let unrelated = try await fixture.library.createThread()
        let targetOwner = runOwner(threadID: fixture.thread.id, generation: 1, requestID: "delete-target")
        let targetProbe = PreparedRunProbe(cleanupState: .pending, events: [.accepted])
        let targetPrepared = targetProbe.makePrepared(requestID: targetOwner.requestID)
        let targetGate = CleanupOwnershipGate()
        let unrelatedOwner = runOwner(threadID: unrelated.id, generation: 1, requestID: "unrelated-owner")
        let unrelatedProbe = PreparedRunProbe(cleanupState: .settled, events: [])
        let unrelatedPrepared = unrelatedProbe.makePrepared(requestID: unrelatedOwner.requestID)

        try fixture.library.reserveRun(targetOwner) { targetPrepared }
        let targetJoined = try fixture.library.startOwnedRun(targetOwner) {
            await targetProbe.consume(targetPrepared)
            await targetGate.hold()
        }
        await fulfillment(of: [targetGate.entered], timeout: 3)

        let confirmation = try XCTUnwrap(fixture.library.makeDeleteConfirmation(threadID: fixture.thread.id))
        let deleting = Task { @MainActor in
            try await fixture.library.delete(confirmation, runtimeCleanupWait: .seconds(10))
        }
        await fulfillment(of: [targetProbe.cleanupObserved], timeout: 3)

        try fixture.library.reserveRun(unrelatedOwner) { unrelatedPrepared }
        XCTAssertTrue(fixture.library.isCurrent(unrelatedOwner))
        XCTAssertEqual(unrelatedProbe.cancellationCount, 0)
        XCTAssertNotNil(fixture.library.thread(id: unrelated.id))

        targetProbe.setCleanupState(.settled)
        targetGate.release()
        try await deleting.value
        await targetJoined.value

        XCTAssertNil(fixture.library.thread(id: fixture.thread.id))
        XCTAssertNotNil(fixture.library.thread(id: unrelated.id))
        XCTAssertTrue(fixture.library.isCurrent(unrelatedOwner))
        XCTAssertEqual(unrelatedProbe.cancellationCount, 0)

        fixture.library.cancelRun(unrelatedOwner)
        await fulfillment(of: [unrelatedProbe.cleanupObserved, unrelatedProbe.cleanupAcknowledged], timeout: 3)
        let unrelatedDrained = await fixture.library.drain(threadID: unrelated.id)
        XCTAssertTrue(unrelatedDrained)
        XCTAssertTrue(fixture.library.canStartRun(threadID: unrelated.id))
    }

    func testRecoveryCompletionReceiptSurvivesPendingCleanupAndDeleteWaitsForRuntimeOwner() async throws {
        let ownerID = LocalProfileID()
        let fixture = try ProjectDirectoryFixture()
        defer { try? fixture.remove() }
        let storage = NativeChatFolderThreadStorage(rootURL: fixture.root, owner: ownerID)
        let disk = NativeChatFolderStore(rootURL: fixture.root, ownerID: ownerID)
        let library = NativeChatLibraryService(ownerID: ownerID, profile: ChatCleanupTestProfile(ownerID), storage: storage)
        await library.load()
        let thread = try await library.createThread()
        let owner = runOwner(threadID: thread.id, generation: 1, requestID: "recovery-complete")
        let completedText = "durable result"
        let probe = PreparedRunProbe(
            cleanupState: .pending,
            events: [.accepted, .completed(text: completedText, finishReason: "stop", usage: nil)]
        )
        let prepared = probe.makePrepared(requestID: owner.requestID)

        try library.reserveRun(owner) { prepared }
        _ = try await library.beginExecution(
            prompt: "Question",
            userMessageID: UUID(),
            assistantMessageID: UUID(),
            provider: .developerDefault,
            owner: owner
        )
        let joined = try library.startOwnedRun(owner) {
            do {
                for try await event in prepared.events() {
                    guard case .completed(let text, let finishReason, let usage) = event else { continue }
                    _ = try await library.completeExecution(
                        text: text,
                        finishReason: finishReason,
                        usage: usage,
                        owner: owner
                    )
                }
            } catch {
                probe.recordConsumerError(error)
            }
        }
        await joined.value
        await fulfillment(of: [probe.cleanupObserved], timeout: 3)

        var durable = try await storage.load(ownerID: ownerID)
        var saved = try XCTUnwrap(durable.threads.first { $0.id == thread.id })
        XCTAssertEqual(saved.executions.map(\.status), [.complete])
        XCTAssertEqual(saved.messages.filter { $0.role == .assistant }.map(\.content), [completedText])
        let transactions = try await disk.page(threadID: thread.id)
        XCTAssertEqual(transactions.records.reversed().compactMap { $0.runReceipt?.kind },
                       [.beginExecution, .completeExecution])
        XCTAssertEqual(library.runtimeCleanupState(threadID: thread.id), .pending)
        XCTAssertTrue(library.isCurrent(owner))

        let blockedConfirmation = try XCTUnwrap(library.makeDeleteConfirmation(threadID: thread.id))
        do {
            try await library.delete(blockedConfirmation)
            XCTFail("Delete escaped pending runtime cleanup ownership")
        } catch let error as NativeChatLibraryServiceError {
            XCTAssertEqual(error, .runtimeCleanupPending)
        }

        durable = try await storage.load(ownerID: ownerID)
        saved = try XCTUnwrap(durable.threads.first { $0.id == thread.id })
        XCTAssertEqual(saved.executions.map(\.status), [.complete])
        XCTAssertEqual(saved.messages.filter { $0.role == .assistant }.map(\.content), [completedText])
        let blockedTransactions = try await disk.page(threadID: thread.id)
        XCTAssertEqual(blockedTransactions, transactions)
        XCTAssertFalse(saved.executions.contains { $0.status == .cancelled })
        XCTAssertFalse(library.isWriteRecoveryRequired)
        XCTAssertEqual(probe.cancellationCount, 1)

        probe.setCleanupState(.settled)
        let settledDrain = await library.drain(threadID: thread.id)
        XCTAssertTrue(settledDrain)
        XCTAssertFalse(library.isCurrent(owner))
        XCTAssertEqual(probe.acknowledgmentCount, 1)

        let allowedConfirmation = try XCTUnwrap(library.makeDeleteConfirmation(threadID: thread.id))
        try await library.delete(allowedConfirmation)
        durable = try await storage.load(ownerID: ownerID)
        XCTAssertTrue(durable.threads.isEmpty)
        let remaining = try await disk.list()
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertTrue(probe.consumerErrors.isEmpty)
    }

    private func makeFixture() async throws -> CleanupOwnershipFixture {
        let ownerID = LocalProfileID()
        let storage = NativeChatThreadMemoryStorage(
            document: try NativeChatLibraryDocument(ownerID: ownerID)
        )
        let library = NativeChatLibraryService(
            ownerID: ownerID,
            profile: CleanupOwnershipProfile(ownerID),
            storage: storage
        )
        await library.load()
        return CleanupOwnershipFixture(library: library, thread: try await library.createThread())
    }

    private func assertPendingCleanup(
        _ library: NativeChatLibraryService?,
        owner: NativeChatRunOwner,
        threadID: UUID
    ) async throws {
        let library = try XCTUnwrap(library)
        let pendingDrain = await library.drain(threadID: threadID)
        XCTAssertFalse(pendingDrain)
        XCTAssertTrue(library.isCurrent(owner))
        XCTAssertEqual(library.runtimeCleanupState(threadID: threadID), .pending)
        XCTAssertNotNil(library.thread(id: threadID))
    }

    private func runOwner(
        threadID: UUID,
        generation: UInt64,
        requestID: String
    ) -> NativeChatRunOwner {
        NativeChatRunOwner(
            paneID: UUID(),
            threadID: threadID,
            selectionGeneration: generation,
            requestID: requestID
        )
    }
}

private struct CleanupOwnershipFixture {
    let library: NativeChatLibraryService
    let thread: NativeChatThreadRecord
}

private actor CleanupOwnershipProfile: NativeDeviceProfileProviding {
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

private final class CleanupOwnershipMintGateProfile: NativeDeviceProfileProviding, @unchecked Sendable {
    let mintHeld = XCTestExpectation(description: "ordinary mutation held during cancelled Quit")
    private let ownerID: LocalProfileID
    private let lock = NSLock()
    private var sequence: UInt64 = 0
    private var holdNext = false
    private var released = false
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    init(_ ownerID: LocalProfileID) { self.ownerID = ownerID }

    func bootstrap() async throws -> LocalProfileID { ownerID }

    func mintChatMutationID(for ownerID: LocalProfileID) async throws -> NativeChatMutationID {
        guard ownerID == self.ownerID else { throw NativeDeviceProfileError.ownerConflict }
        let shouldHold = lock.withLock { () -> Bool in
            guard holdNext else { return false }
            holdNext = false
            return true
        }
        if shouldHold {
            mintHeld.fulfill()
            await withCheckedContinuation { continuation in
                let resumeNow = lock.withLock { () -> Bool in
                    if released { return true }
                    releaseWaiters.append(continuation)
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }
        return try lock.withLock {
            sequence += 1
            return try NativeChatMutationID(sequence: sequence)
        }
    }

    func holdNextMint() {
        lock.withLock {
            holdNext = true
            released = false
        }
    }

    func releaseMint() {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            released = true
            let waiters = releaseWaiters
            releaseWaiters.removeAll()
            return waiters
        }
        waiters.forEach { $0.resume() }
    }
}

private actor CleanupOwnershipRuntime: NativeChatRuntime {
    nonisolated func events(
        for request: NativeRuntimeGenerateRequest
    ) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func cancel(requestID: String) async {}
}

private final class PreparedRunProbe: @unchecked Sendable {
    let acknowledgmentRejected = XCTestExpectation(description: "original acknowledgment rejected")
    let cleanupObserved = XCTestExpectation(description: "prepared runtime cleanup observed")
    let cleanupAcknowledged = XCTestExpectation(description: "prepared runtime cleanup acknowledged")
    private let lock = NSLock()
    private var state: NativeRuntimeCleanupState
    private let events: [NativeRuntimeEvent]
    private var starts = 0
    private var cancellations = 0
    private var cleanupHistory: [NativeRuntimeCleanupMode] = []
    private var acknowledgments = 0
    private var acknowledgmentAllowed: Bool
    private var rejectedAcknowledgments = 0
    private var errors: [String] = []

    init(cleanupState: NativeRuntimeCleanupState, events: [NativeRuntimeEvent], acknowledgmentAllowed: Bool = true) {
        state = cleanupState
        self.events = events
        self.acknowledgmentAllowed = acknowledgmentAllowed
    }

    var startCount: Int { lock.withLock { starts } }
    var cancellationCount: Int { lock.withLock { cancellations } }
    var cleanupModes: [NativeRuntimeCleanupMode] { lock.withLock { cleanupHistory } }
    var acknowledgmentCount: Int { lock.withLock { acknowledgments } }
    var consumerErrors: [String] { lock.withLock { errors } }

    func makePrepared(requestID: String) -> NativePreparedRuntimeRun {
        NativePreparedRuntimeRun(
            requestID: requestID,
            start: { [self] in makeStream() },
            cancel: { [self] in recordCancellation() },
            cleanup: { [self] mode in observeCleanup(mode) },
            acknowledge: { [self] in acknowledgeCleanup() }
        )
    }

    func consume(_ prepared: NativePreparedRuntimeRun) async {
        do {
            for try await _ in prepared.events() {}
        } catch {
            recordConsumerError(error)
        }
    }

    func setCleanupState(_ state: NativeRuntimeCleanupState) {
        lock.withLock { self.state = state }
    }
    func allowAcknowledgment() { lock.withLock { acknowledgmentAllowed = true } }

    func recordConsumerError(_ error: Error) {
        lock.withLock { errors.append(String(describing: error)) }
    }

    private func makeStream() -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        let captured = lock.withLock { () -> [NativeRuntimeEvent] in
            starts += 1
            return events
        }
        return AsyncThrowingStream { continuation in
            captured.forEach { continuation.yield($0) }
            continuation.finish()
        }
    }

    private func recordCancellation() {
        lock.withLock { cancellations += 1 }
    }

    private func observeCleanup(_ mode: NativeRuntimeCleanupMode) -> NativeRuntimeCleanupState {
        let result = lock.withLock { () -> (NativeRuntimeCleanupState, Bool) in
            let isFirst = cleanupHistory.isEmpty
            cleanupHistory.append(mode)
            return (state, isFirst)
        }
        if result.1 { cleanupObserved.fulfill() }
        return result.0
    }

    private func acknowledgeCleanup() -> Bool {
        let rejected = lock.withLock { () -> Int? in
            guard !acknowledgmentAllowed else { return nil }
            rejectedAcknowledgments += 1; return rejectedAcknowledgments
        }
        if let rejected {
            if rejected <= 3 { acknowledgmentRejected.fulfill() }
            return false
        }
        let first = lock.withLock { () -> Bool in
            acknowledgments += 1
            return acknowledgments == 1
        }
        if first { cleanupAcknowledged.fulfill() }
        return true
    }
}

private final class CleanupOwnershipGate: @unchecked Sendable {
    let entered = XCTestExpectation(description: "owned producer entered gate")
    private let lock = NSLock()
    private var released = false
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func hold() async {
        entered.fulfill()
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock { () -> Bool in
                if released { return true }
                releaseWaiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func release() {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            released = true
            let waiters = releaseWaiters
            releaseWaiters.removeAll()
            return waiters
        }
        waiters.forEach { $0.resume() }
    }
}
