import Foundation
import FusionCore
import Observation
import XCTest
@testable import FusionMac

@MainActor
final class NativeChatLibraryServiceTests: XCTestCase {
    func testStartupEmptyCleanupKeepsDraftProtectedAndMessagedNewChatRows() async throws {
        let owner = LocalProfileID(), profile = LibraryProfile(owner)
        let created = Date(timeIntervalSince1970: 2_000_000_000)
        let abandoned = try NativeChatThreadRecord(createdAt: created)
        let drafted = try NativeChatThreadRecord(createdAt: created)
        let renamed = try NativeChatThreadRecord(title: "Saved name", titleIsUserDefined: true, createdAt: created)
        let explicitlyNamedNew = try NativeChatThreadRecord(title: "New Chat", titleIsUserDefined: true,
            createdAt: created)
        let message = try NativeChatMessageRecord(role: .user, content: "Keep this chat", createdAt: created)
        let sent = try NativeChatThreadRecord(createdAt: created, messages: [message])
        let storage = NativeChatThreadMemoryStorage(document: try NativeChatLibraryDocument(
            ownerID: owner, threads: [abandoned, drafted, renamed, explicitlyNamedNew, sent]))
        let service = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await service.load()

        try await service.cleanupAbandonedEmptyChats(protectedThreadIDs: [drafted.id])

        XCTAssertNil(service.thread(id: abandoned.id))
        XCTAssertNotNil(service.thread(id: drafted.id))
        XCTAssertNotNil(service.thread(id: renamed.id))
        XCTAssertNotNil(service.thread(id: explicitlyNamedNew.id))
        XCTAssertEqual(service.thread(id: sent.id)?.messages, [message])
        let persisted = try await storage.load(ownerID: owner)
        XCTAssertEqual(Set(persisted.threads.map(\.id)),
            [drafted.id, renamed.id, explicitlyNamedNew.id, sent.id])
    }

    func testDeleteCancellationDuringFinalReadbackDoesNotAdmitDeletion() async throws {
        let owner = LocalProfileID(), profile = LibraryProfile(owner)
        let storage = LibraryDeleteReadbackGateStorage()
        let service = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await service.load()
        let thread = try await service.createThread()
        let confirmation = try XCTUnwrap(service.makeDeleteConfirmation(threadID: thread.id))
        await storage.holdNextLoad()
        let deleting = Task { try await service.delete(confirmation, runtimeCleanupWait: .seconds(1)) }
        try await libraryEventually { await storage.isHeld }
        deleting.cancel()
        await storage.release()
        do {
            try await deleting.value
            XCTFail("Cancelled final readback admitted deletion")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertNotNil(service.thread(id: thread.id))
        let durable = try await storage.load(ownerID: owner)
        XCTAssertEqual(durable.threads.map(\.id), [thread.id])
        XCTAssertEqual(durable.mutationReceipts.filter { $0.kind == .deleteThread }.count, 0)
        let retry = try XCTUnwrap(service.makeDeleteConfirmation(threadID: thread.id))
        try await service.delete(retry)
        XCTAssertNil(service.thread(id: thread.id))
    }

    func testLoadReconcilesAbandonedRunningExecutionsBeforePublishingReady() async throws {
        let owner = LocalProfileID(), profile = LibraryProfile(owner)
        let started = Date(timeIntervalSince1970: 2_000_000_000)
        let user = try NativeChatMessageRecord(
            id: UUID(), role: .user, content: "Abandoned", createdAt: started
        )
        let running = try NativeChatExecutionRecord(
            executionID: "abandoned-run",
            userMessageID: user.id,
            startedAtMilliseconds: user.createdAtMilliseconds,
            providerKind: "ollama",
            providerID: "local",
            modelID: "test-model",
            status: .running
        )
        let thread = try NativeChatThreadRecord(
            revision: 2,
            title: "Abandoned",
            createdAt: started,
            updatedAt: started,
            messages: [user],
            executions: [running]
        )
        let storage = NativeChatThreadMemoryStorage(
            document: try NativeChatLibraryDocument(ownerID: owner, threads: [thread])
        )
        let service = NativeChatLibraryService(
            ownerID: owner,
            profile: profile,
            storage: storage,
            now: { Date(timeIntervalSince1970: 2_000_000_001) }
        )

        await service.load()

        XCTAssertEqual(service.state, .ready)
        let reconciled = try XCTUnwrap(service.thread(id: thread.id)?.executions.first)
        XCTAssertEqual(reconciled.status, .interrupted)
        XCTAssertEqual(reconciled.failureCode, .appRestart)
        XCTAssertEqual(reconciled.completedAtMilliseconds, 2_000_000_001_000)
        XCTAssertNil(reconciled.assistantMessageID)
        let readBack = try await storage.load(ownerID: owner)
        XCTAssertEqual(readBack.threads.first?.executions, [reconciled])
        XCTAssertFalse(readBack.threads.contains { $0.executions.contains { $0.status == .running } })
    }

    func testLoadingAndFailedStatesNeverAdmitMutationsOrPublishAnEmptyLibrary() async throws {
        let owner = LocalProfileID(), profile = LibraryProfile(owner)
        let loading = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        do { _ = try await loading.createThread(); XCTFail("Loading library admitted Create") }
        catch { XCTAssertEqual(error as? NativeChatLibraryServiceError, .notReady) }
        XCTAssertTrue(loading.threads.isEmpty)

        let failed = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: LibraryFailingStorage(.corrupt)
        )
        await failed.load()
        XCTAssertEqual(failed.state, .failed("The local chat library is corrupt and was left unchanged."))
        do { _ = try await failed.createThread(); XCTFail("Failed library admitted Create") }
        catch { XCTAssertEqual(error as? NativeChatLibraryServiceError, .notReady) }
        XCTAssertTrue(failed.threads.isEmpty)
    }

    func testQuitDrainJoinsCreateHeldAtMutationMintAndPreventsItsPostFreezeWrite() async throws {
        let owner = LocalProfileID(), profile = LibraryMintBarrierProfile(owner)
        let storage = NativeChatThreadMemoryStorage()
        let service = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await service.load()
        await profile.holdNextMint()
        let creating = Task { try await service.createThread() }
        try await libraryEventually { await profile.isMintHeld() }

        let preparation = try XCTUnwrap(service.prepareForNativeQuit())
        XCTAssertTrue(preparation.freeze())
        var drained = false
        let draining = Task {
            let result = await preparation.drain()
            drained = true
            return result
        }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertFalse(drained, "Quit drain escaped an admitted mutation suspended before storage")
        let frozenReadBack = try await storage.load(ownerID: owner)
        XCTAssertTrue(frozenReadBack.threads.isEmpty)
        do {
            _ = try await service.createThread()
            XCTFail("Shutdown admitted a new ordinary mutation")
        } catch {
            XCTAssertEqual(error as? NativeChatLibraryServiceError, .shuttingDown)
        }

        await profile.releaseMint()
        do {
            _ = try await creating.value
            XCTFail("The pre-storage create wrote after the shutdown boundary")
        } catch {
            XCTAssertEqual(error as? NativeChatLibraryServiceError, .shuttingDown)
        }
        let drainResult = await draining.value
        XCTAssertTrue(drainResult)
        let finalReadBack = try await storage.load(ownerID: owner)
        XCTAssertTrue(finalReadBack.threads.isEmpty)
        XCTAssertEqual(service.state, .shuttingDown)
        preparation.cancel()
        XCTAssertEqual(service.state, .ready)
    }

    func testCancelledQuitThawsOnlyAfterRenameHeldAtMutationMintSettlesWithoutWriting() async throws {
        let owner = LocalProfileID(), profile = LibraryMintBarrierProfile(owner)
        let storage = NativeChatThreadMemoryStorage()
        let service = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await service.load()
        let thread = try await service.createThread()
        await profile.holdNextMint()
        let renaming = Task {
            try await service.rename(
                threadID: thread.id,
                expectedRevision: thread.revision,
                title: "Must not cross shutdown"
            )
        }
        try await libraryEventually { await profile.isMintHeld() }

        let preparation = try XCTUnwrap(service.prepareForNativeQuit())
        XCTAssertTrue(preparation.freeze())
        var drained = false
        let draining = Task {
            let result = await preparation.drain()
            drained = true
            return result
        }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertFalse(drained)
        preparation.cancel()
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(service.state, .shuttingDown, "Cancelled Quit thawed before admitted work settled")
        XCTAssertEqual(service.thread(id: thread.id)?.title, thread.title)

        await profile.releaseMint()
        do {
            _ = try await renaming.value
            XCTFail("The pre-storage rename wrote after the shutdown boundary")
        } catch {
            XCTAssertEqual(error as? NativeChatLibraryServiceError, .shuttingDown)
        }
        _ = await draining.value
        try await libraryEventually { service.state == .ready }
        let readBack = try await storage.load(ownerID: owner)
        XCTAssertEqual(readBack.threads.first(where: { $0.id == thread.id })?.title, thread.title)
        _ = try await service.rename(
            threadID: thread.id,
            expectedRevision: thread.revision,
            title: "Allowed after thaw"
        )
        XCTAssertEqual(service.thread(id: thread.id)?.title, "Allowed after thaw")
    }

    func testRecentOrderingSearchRenameAndFreshServiceDecodeKeepExactIdentity() async throws {
        let owner = LocalProfileID(), profile = LibraryProfile(owner)
        let storage = NativeChatThreadMemoryStorage()
        let clock = LibraryClock(Date(timeIntervalSince1970: 2_000_000_000))
        let service = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: storage, now: { clock.now() }
        )
        await service.load()
        let first = try await service.createThread()
        clock.advance()
        let second = try await service.createThread()
        clock.advance()
        _ = try await service.rename(
            threadID: first.id, expectedRevision: first.revision, title: "Alpha Durable Chat"
        )

        XCTAssertEqual(service.recentThreads.map(\.id), [first.id, second.id])
        let generationBeforeSearch = service.generation
        XCTAssertEqual(service.search("dUrAbLe").map(\.id), [first.id])
        XCTAssertEqual(service.search("no match"), [])
        XCTAssertEqual(service.generation, generationBeforeSearch, "Filtering mutated durable state")

        let relaunched = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await relaunched.load()
        XCTAssertEqual(relaunched.thread(id: first.id)?.title, "Alpha Durable Chat")
        XCTAssertEqual(relaunched.thread(id: first.id)?.titleIsUserDefined, true)
        XCTAssertNotNil(relaunched.thread(id: second.id))
    }

    func testThreadLookupParticipatesInObservableTitleUpdates() async throws {
        let owner = LocalProfileID(), profile = LibraryProfile(owner)
        let service = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await service.load()
        let thread = try await service.createThread(), change = LibraryObservationFlag()

        withObservationTracking {
            _ = service.thread(id: thread.id)?.title
        } onChange: {
            change.markChanged()
        }
        _ = try await service.rename(
            threadID: thread.id, expectedRevision: thread.revision, title: "Observed Header"
        )

        XCTAssertTrue(change.didChange)
        XCTAssertEqual(service.thread(id: thread.id)?.title, "Observed Header")
    }

    func testStaleDeleteConfirmationCannotDeleteRenamedThreadAndExactFreshTokenCan() async throws {
        let owner = LocalProfileID(), profile = LibraryProfile(owner)
        let storage = NativeChatThreadMemoryStorage()
        let service = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await service.load()
        let thread = try await service.createThread()
        let stale = try XCTUnwrap(service.makeDeleteConfirmation(threadID: thread.id))
        let renamed = try await service.rename(
            threadID: thread.id, expectedRevision: thread.revision, title: "Keep Exact"
        )

        do { try await service.delete(stale); XCTFail("Stale confirmation deleted a changed chat") }
        catch { XCTAssertEqual(error as? NativeChatLibraryServiceError, .staleConfirmation) }
        XCTAssertEqual(service.thread(id: thread.id)?.title, "Keep Exact")

        let exact = try XCTUnwrap(service.makeDeleteConfirmation(threadID: renamed.id))
        try await service.delete(exact)
        XCTAssertNil(service.thread(id: thread.id))
        let relaunched = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await relaunched.load()
        XCTAssertNil(relaunched.thread(id: thread.id))
    }

    func testDeleteRejectsUpdatedAtOnlyDriftAndPreservesTheThread() async throws {
        let owner = LocalProfileID(), profile = LibraryProfile(owner)
        let storage = LibraryUpdatedAtDriftStorage()
        let service = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await service.load()
        let thread = try await service.createThread()
        let confirmation = try XCTUnwrap(service.makeDeleteConfirmation(threadID: thread.id))
        await storage.driftNextLoad(threadID: thread.id)

        do {
            try await service.delete(confirmation)
            XCTFail("Delete accepted a thread whose only changed field was updatedAtMilliseconds")
        } catch {
            XCTAssertEqual(error as? NativeChatLibraryServiceError, .staleConfirmation)
        }
        let readBack = try await storage.load(ownerID: owner)
        let preserved = try XCTUnwrap(readBack.threads.first(where: { $0.id == thread.id }))
        XCTAssertEqual(preserved.revision, thread.revision)
        XCTAssertEqual(preserved.title, thread.title)
        XCTAssertEqual(preserved.updatedAtMilliseconds, thread.updatedAtMilliseconds + 1)
    }

    func testOutOfOrderStorageReturnsNeverRollPublishedLibraryBackward() async throws {
        let owner = LocalProfileID(), profile = LibraryProfile(owner)
        let storage = LibraryOutOfOrderStorage()
        let service = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await service.load()

        let firstCreate = Task { try await service.createThread() }
        await storage.waitUntilFirstReturnIsHeld()
        let second = try await service.createThread()
        XCTAssertEqual(service.generation, 2)
        XCTAssertEqual(service.threads.count, 2)
        XCTAssertTrue(service.threads.contains(where: { $0.id == second.id }))

        await storage.releaseFirstReturn()
        let first = try await firstCreate.value
        XCTAssertEqual(service.generation, 2)
        XCTAssertEqual(Set(service.threads.map(\.id)), Set([first.id, second.id]))

        let loaded = try await storage.load(ownerID: owner)
        XCTAssertEqual(service.generation, loaded.generation)
        XCTAssertEqual(Set(service.threads.map(\.id)), Set(loaded.threads.map(\.id)))
    }

    func testRetryAndEditConfirmationsCommitDurableBranchesAcrossFreshServiceLoad() async throws {
        let owner = LocalProfileID(), profile = LibraryProfile(owner)
        let answered = try libraryThread(
            ordinal: 1,
            contents: [(.user, "Question one"), (.assistant, "Answer one")]
        )
        let unanswered = try libraryThread(
            ordinal: 2,
            contents: [(.user, "Question two"), (.assistant, "Answer two"), (.user, "Retry me")]
        )
        let storage = NativeChatThreadMemoryStorage(
            document: try NativeChatLibraryDocument(ownerID: owner, threads: [answered, unanswered])
        )
        let clock = LibraryClock(Date(timeIntervalSince1970: 2_100_000_000))
        let ids = LibraryUUIDSource()
        let service = NativeChatLibraryService(
            ownerID: owner,
            profile: profile,
            storage: storage,
            now: { clock.now() },
            uuid: { ids.next() }
        )
        await service.load()

        let answeredRetry = try XCTUnwrap(service.makeRetryConfirmation(threadID: answered.id))
        XCTAssertEqual(answeredRetry.targetMessageID, answered.messages[0].id)
        let firstBranch = try await service.commitBranch(answeredRetry)
        XCTAssertEqual(firstBranch.thread.messages.map(\.content), ["Question one"])
        XCTAssertEqual(firstBranch.thread.lineage?.kind, .retry)
        XCTAssertEqual(firstBranch.thread.lineage?.parentThreadID, answered.id)
        XCTAssertEqual(service.thread(id: answered.id), answered)
        do {
            _ = try await service.commitBranch(answeredRetry)
            XCTFail("A consumed branch confirmation was reusable")
        } catch { XCTAssertEqual(error as? NativeChatLibraryServiceError, .staleBranchConfirmation) }

        let relaunched = NativeChatLibraryService(
            ownerID: owner,
            profile: profile,
            storage: storage,
            now: { clock.now() },
            uuid: { ids.next() }
        )
        await relaunched.load()
        let unansweredRetry = try XCTUnwrap(relaunched.makeRetryConfirmation(threadID: unanswered.id))
        XCTAssertEqual(unansweredRetry.targetMessageID, unanswered.messages.last?.id)
        let secondBranch = try await relaunched.commitBranch(unansweredRetry)
        XCTAssertEqual(secondBranch.thread.messages.map(\.content),
                       ["Question two", "Answer two", "Retry me"])
        XCTAssertEqual(secondBranch.thread.lineage?.parentMessageID, unanswered.messages.last?.id)

        let edit = try XCTUnwrap(relaunched.makeEditConfirmation(
            threadID: unanswered.id,
            messageID: unanswered.messages[0].id
        ))
        let edited = try await relaunched.commitBranch(edit, editedPrompt: "  Revised question  ")
        XCTAssertEqual(edited.thread.messages.map(\.content), ["Revised question"])
        XCTAssertEqual(edited.thread.title, "Revised question")
        XCTAssertFalse(edited.thread.titleIsUserDefined)
        XCTAssertEqual(edited.thread.lineage?.kind, .edit)

        let fresh = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await fresh.load()
        XCTAssertEqual(fresh.thread(id: answered.id), answered)
        XCTAssertEqual(fresh.thread(id: unanswered.id), unanswered)
        XCTAssertEqual(fresh.thread(id: firstBranch.thread.id), firstBranch.thread)
        XCTAssertEqual(fresh.thread(id: secondBranch.thread.id), secondBranch.thread)
        XCTAssertEqual(fresh.thread(id: edited.thread.id), edited.thread)
    }

    func testBranchConfirmationFailsStaleAfterFreshStorageChangeAndRemainsSingleUse() async throws {
        let owner = LocalProfileID(), profile = LibraryProfile(owner)
        let source = try libraryThread(ordinal: 1, contents: [(.user, "Original")])
        let initial = try NativeChatLibraryDocument(ownerID: owner, threads: [source])
        let storage = NativeChatThreadMemoryStorage(document: initial)
        let service = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await service.load()
        let confirmation = try XCTUnwrap(service.makeEditConfirmation(
            threadID: source.id,
            messageID: source.messages[0].id
        ))

        let externalMessage = try NativeChatMessageRecord(
            role: .assistant,
            content: "Changed elsewhere",
            createdAt: Date(timeIntervalSince1970: 2_200_000_000)
        )
        _ = try await storage.mutate(
            ownerID: owner,
            mutationID: NativeChatMutationID(sequence: 50),
            mutation: .append(
                threadID: source.id,
                expectedThreadRevision: source.revision,
                message: externalMessage,
                updatedAt: externalMessage.createdAt,
                expectedGeneration: 0
            )
        )
        do {
            _ = try await service.commitBranch(confirmation, editedPrompt: "Edited")
            XCTFail("A stale confirmation committed")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
        do {
            _ = try await service.commitBranch(confirmation, editedPrompt: "Edited")
            XCTFail("A failed consumed confirmation was reused")
        } catch { XCTAssertEqual(error as? NativeChatLibraryServiceError, .staleBranchConfirmation) }
        let loaded = try await storage.load(ownerID: owner)
        XCTAssertEqual(loaded.threads.count, 1)
        XCTAssertEqual(loaded.threads[0].messages.last, externalMessage)
    }

    func testUncertainBranchCommitRetriesTheExactPremintedIntentOnlyOnce() async throws {
        let owner = LocalProfileID(), profile = LibraryProfile(owner)
        let source = try libraryThread(ordinal: 1, contents: [(.user, "Retry exactly")])
        let storage = LibraryUncertainBranchStorage(
            document: try NativeChatLibraryDocument(ownerID: owner, threads: [source])
        )
        let ids = LibraryUUIDSource()
        let service = NativeChatLibraryService(
            ownerID: owner,
            profile: profile,
            storage: storage,
            now: { Date(timeIntervalSince1970: 2_300_000_000) },
            uuid: { ids.next() }
        )
        await service.load()
        let confirmation = try XCTUnwrap(service.makeRetryConfirmation(threadID: source.id))

        let result = try await service.commitBranch(confirmation)
        let attempted = await storage.attemptedIntents()
        XCTAssertEqual(attempted, [result.intent, result.intent])
        XCTAssertTrue(result.replayed)
        XCTAssertEqual(service.thread(id: result.thread.id), result.thread)
        let loaded = try await storage.load(ownerID: owner)
        XCTAssertEqual(loaded.threads.filter { $0.id == result.thread.id }.count, 1)
    }

    func testBranchConfirmationsAreRoleAwareBusySafeAndConsumeInvalidSubmissions() async throws {
        let owner = LocalProfileID(), profile = LibraryProfile(owner)
        let valid = try libraryThread(
            ordinal: 1,
            contents: [(.user, "Prompt"), (.assistant, "Answer")]
        )
        let invalidEnding = try libraryThread(
            ordinal: 2,
            contents: [(.assistant, "One"), (.assistant, "Two")]
        )
        let storage = NativeChatThreadMemoryStorage(
            document: try NativeChatLibraryDocument(
                ownerID: owner,
                threads: [valid, invalidEnding]
            )
        )
        let service = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await service.load()
        XCTAssertNil(service.makeRetryConfirmation(threadID: invalidEnding.id))
        XCTAssertNil(service.makeEditConfirmation(
            threadID: valid.id,
            messageID: valid.messages[1].id
        ))

        let run = NativeChatRunOwner(
            paneID: UUID(),
            threadID: valid.id,
            selectionGeneration: 1,
            requestID: "busy"
        )
        try service.reserveRun(run)
        XCTAssertNil(service.makeRetryConfirmation(threadID: valid.id))
        XCTAssertNil(service.makeEditConfirmation(
            threadID: valid.id,
            messageID: valid.messages[0].id
        ))
        service.releaseRun(run)

        let edit = try XCTUnwrap(service.makeEditConfirmation(
            threadID: valid.id,
            messageID: valid.messages[0].id
        ))
        do {
            _ = try await service.commitBranch(edit, editedPrompt: "   ")
            XCTFail("An empty edited prompt committed")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .invalidMessage) }
        do {
            _ = try await service.commitBranch(edit, editedPrompt: "Valid now")
            XCTFail("An invalid submission left its token reusable")
        } catch { XCTAssertEqual(error as? NativeChatLibraryServiceError, .staleBranchConfirmation) }
        let loaded = try await storage.load(ownerID: owner)
        XCTAssertEqual(loaded.threads, [valid, invalidEnding])
    }
}

private func libraryThread(
    ordinal: UInt64,
    contents: [(NativeChatMessageRole, String)]
) throws -> NativeChatThreadRecord {
    let messages = try contents.enumerated().map { index, value in
        try NativeChatMessageRecord(
            id: UUID(uuidString: String(
                format: "2%07llX-0000-0000-0000-%012llX",
                ordinal,
                UInt64(index + 1)
            ))!,
            role: value.0,
            content: value.1,
            createdAt: Date(timeIntervalSince1970: 2_000_000_000 + Double(index + 1))
        )
    }
    return try NativeChatThreadRecord(
        id: UUID(uuidString: String(format: "1%07llX-0000-0000-0000-%012llX", ordinal, ordinal))!,
        revision: UInt64(messages.count + 1),
        title: "Source \(ordinal)",
        titleIsUserDefined: true,
        createdAt: Date(timeIntervalSince1970: 2_000_000_000),
        updatedAt: messages.last?.createdAt ?? Date(timeIntervalSince1970: 2_000_000_000),
        messages: messages
    )
}

private actor LibraryProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    private var sequence: UInt64 = 0
    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }
}

private actor LibraryMintBarrierProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    private var sequence: UInt64 = 0
    private var shouldHoldNextMint = false
    private var mintHeld = false
    private var mintReleased = false
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }

    func mintChatMutationID(for ownerID: LocalProfileID) async throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        if shouldHoldNextMint {
            shouldHoldNextMint = false
            mintHeld = true
            if !mintReleased {
                await withCheckedContinuation { releaseWaiters.append($0) }
            }
        }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }

    func holdNextMint() {
        shouldHoldNextMint = true
        mintHeld = false
        mintReleased = false
    }

    func isMintHeld() -> Bool { mintHeld }

    func releaseMint() {
        mintReleased = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

@MainActor
private func libraryEventually(
    timeout: Duration = .seconds(2),
    _ condition: @escaping @MainActor () async -> Bool,
    file: StaticString = #filePath,
    line: UInt = #line
) async throws {
    let clock = ContinuousClock(), deadline = clock.now.advanced(by: timeout)
    while !(await condition()) {
        guard clock.now < deadline else {
            XCTFail("Condition was not satisfied before timeout", file: file, line: line)
            return
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

private actor LibraryFailingStorage: NativeChatThreadStoring {
    let error: NativeChatLibraryError
    init(_ error: NativeChatLibraryError) { self.error = error }
    func load(ownerID _: LocalProfileID) throws -> NativeChatLibraryDocument { throw error }
    func mutate(ownerID _: LocalProfileID, mutationID _: NativeChatMutationID,
                mutation _: NativeChatStorageMutation) throws -> NativeChatStorageMutationResult { throw error }
}

private actor LibraryUpdatedAtDriftStorage: NativeChatThreadStoring {
    private var base = NativeChatThreadMemoryStorage()
    private var driftThreadID: UUID?

    func load(ownerID: LocalProfileID) async throws -> NativeChatLibraryDocument {
        let loaded = try await base.load(ownerID: ownerID)
        guard let driftThreadID,
              let index = loaded.threads.firstIndex(where: { $0.id == driftThreadID }) else {
            return loaded
        }
        self.driftThreadID = nil
        var threads = loaded.threads
        let thread = threads[index]
        threads[index] = try NativeChatThreadRecord(
            id: thread.id,
            revision: thread.revision,
            title: thread.title,
            titleIsUserDefined: thread.titleIsUserDefined,
            createdAtMilliseconds: thread.createdAtMilliseconds,
            updatedAtMilliseconds: thread.updatedAtMilliseconds + 1,
            messages: thread.messages,
            executions: thread.executions,
            lineage: thread.lineage
        )
        let drifted = try NativeChatLibraryDocument(
            ownerID: loaded.ownerID,
            generation: loaded.generation + 1,
            mutationReceiptFloor: loaded.mutationReceiptFloor,
            mutationReceipts: loaded.mutationReceipts,
            threads: threads
        )
        base = NativeChatThreadMemoryStorage(document: drifted)
        return drifted
    }

    func mutate(
        ownerID: LocalProfileID,
        mutationID: NativeChatMutationID,
        mutation: NativeChatStorageMutation
    ) async throws -> NativeChatStorageMutationResult {
        try await base.mutate(ownerID: ownerID, mutationID: mutationID, mutation: mutation)
    }

    func driftNextLoad(threadID: UUID) { driftThreadID = threadID }
}

private actor LibraryOutOfOrderStorage: NativeChatThreadStoring {
    private let base = NativeChatThreadMemoryStorage()
    private var mutationCount = 0
    private var firstReturnHeld = false
    private var firstReturnReleased = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func load(ownerID: LocalProfileID) async throws -> NativeChatLibraryDocument {
        try await base.load(ownerID: ownerID)
    }

    func mutate(ownerID: LocalProfileID, mutationID: NativeChatMutationID,
                mutation: NativeChatStorageMutation) async throws -> NativeChatStorageMutationResult {
        mutationCount += 1
        let call = mutationCount
        let result = try await base.mutate(
            ownerID: ownerID, mutationID: mutationID, mutation: mutation
        )
        if call == 1 {
            firstReturnHeld = true
            let waiters = entryWaiters; entryWaiters.removeAll(); waiters.forEach { $0.resume() }
            if !firstReturnReleased {
                await withCheckedContinuation { releaseWaiters.append($0) }
            }
        }
        return result
    }

    func waitUntilFirstReturnIsHeld() async {
        if firstReturnHeld { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }

    func releaseFirstReturn() {
        firstReturnReleased = true
        let waiters = releaseWaiters; releaseWaiters.removeAll(); waiters.forEach { $0.resume() }
    }
}

private actor LibraryUncertainBranchStorage: NativeChatThreadStoring {
    private let base: NativeChatThreadMemoryStorage
    private var intents: [NativeChatBranchIntent] = []
    private var hasInjectedFailure = false

    init(document: NativeChatLibraryDocument) {
        base = NativeChatThreadMemoryStorage(document: document)
    }

    func load(ownerID: LocalProfileID) async throws -> NativeChatLibraryDocument {
        try await base.load(ownerID: ownerID)
    }

    func mutate(
        ownerID: LocalProfileID,
        mutationID: NativeChatMutationID,
        mutation: NativeChatStorageMutation
    ) async throws -> NativeChatStorageMutationResult {
        if case .branch(let intent) = mutation { intents.append(intent) }
        let result = try await base.mutate(
            ownerID: ownerID,
            mutationID: mutationID,
            mutation: mutation
        )
        if !hasInjectedFailure {
            hasInjectedFailure = true
            throw NativeChatLibraryError.unavailable
        }
        return result
    }

    func attemptedIntents() -> [NativeChatBranchIntent] { intents }
}

private final class LibraryClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ value: Date) { self.value = value }
    func now() -> Date { lock.withLock { value } }
    func advance() { lock.withLock { value.addTimeInterval(1) } }
}

private final class LibraryUUIDSource: @unchecked Sendable {
    private let lock = NSLock()
    private var nextValue: UInt64 = 1

    func next() -> UUID {
        lock.withLock {
            defer { nextValue += 1 }
            return UUID(uuidString: String(
                format: "F0000000-0000-0000-0000-%012llX",
                nextValue
            ))!
        }
    }
}

private final class LibraryObservationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var changed = false
    var didChange: Bool { lock.withLock { changed } }
    func markChanged() { lock.withLock { changed = true } }
}

private actor LibraryDeleteReadbackGateStorage: NativeChatThreadStoring {
    private let base = NativeChatThreadMemoryStorage()
    private var hold = false
    private(set) var isHeld = false
    private var waiter: CheckedContinuation<Void, Never>?

    func holdNextLoad() { hold = true }
    func release() { waiter?.resume(); waiter = nil }
    func load(ownerID: LocalProfileID) async throws -> NativeChatLibraryDocument {
        if hold {
            hold = false
            await withCheckedContinuation { waiter = $0; isHeld = true }
        }
        return try await base.load(ownerID: ownerID)
    }
    func mutate(ownerID: LocalProfileID, mutationID: NativeChatMutationID,
                mutation: NativeChatStorageMutation) async throws -> NativeChatStorageMutationResult {
        try await base.mutate(ownerID: ownerID, mutationID: mutationID, mutation: mutation)
    }
}
