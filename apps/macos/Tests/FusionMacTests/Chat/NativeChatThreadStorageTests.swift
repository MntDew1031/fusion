import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

private enum ChatStorageTestOutcome: Equatable, Sendable {
    case success
    case failure(NativeChatLibraryError?)
}

final class NativeChatThreadStorageTests: XCTestCase {
    func testExecutionLifecycleMutationsAreAtomicAndBindExactPriorState() async throws {
        let owner = LocalProfileID(), store = NativeChatThreadMemoryStorage()
        let thread = try makeThread()
        let created = try await store.mutate(
            ownerID: owner,
            mutationID: mutationID(1),
            mutation: .create(thread: thread, expectedGeneration: 0)
        )
        let user = try NativeChatMessageRecord(
            id: branchUUID(namespace: 0x71, value: 1),
            role: .user,
            content: "Run this",
            createdAt: date(1)
        )
        let running = try runningExecution(id: "run-atomic", userMessageID: user.id, startedAt: date(1))
        let begunMutation = NativeChatStorageMutation.beginExecution(
            threadID: thread.id,
            expectedThreadRevision: thread.revision,
            userMessage: user,
            execution: running,
            updatedAt: date(1),
            expectedGeneration: created.document.generation
        )
        let begun = try await store.mutate(
            ownerID: owner, mutationID: mutationID(2), mutation: begunMutation
        )
        let begunThread = try XCTUnwrap(begun.document.threads.first)
        XCTAssertEqual(begunThread.messages, [user])
        XCTAssertEqual(begunThread.executions, [running])
        XCTAssertEqual(begun.receipt.executionID, running.executionID)
        XCTAssertEqual(begun.receipt.messageID, user.id)
        XCTAssertEqual(begun.receipt.digestSchemaVersion, .currentV3)
        let begunReplay = try await store.mutate(
            ownerID: owner, mutationID: mutationID(2), mutation: begunMutation
        )
        XCTAssertTrue(begunReplay.replayed)
        let changedRunning = try NativeChatExecutionRecord(
            executionID: running.executionID,
            userMessageID: user.id,
            startedAtMilliseconds: running.startedAtMilliseconds,
            providerKind: running.providerKind,
            providerID: running.providerID,
            modelID: "changed-model",
            status: .running
        )
        do {
            _ = try await store.mutate(
                ownerID: owner,
                mutationID: mutationID(2),
                mutation: .beginExecution(
                    threadID: thread.id,
                    expectedThreadRevision: thread.revision,
                    userMessage: user,
                    execution: changedRunning,
                    updatedAt: date(1),
                    expectedGeneration: created.document.generation
                )
            )
            XCTFail("A retained begin receipt accepted a changed provider snapshot")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }

        let assistant = try NativeChatMessageRecord(
            id: branchUUID(namespace: 0x72, value: 1),
            role: .assistant,
            content: "Done",
            createdAt: date(2)
        )
        let completed = try running.transitioning(
            status: .complete,
            assistantMessageID: assistant.id,
            completedAtMilliseconds: try NativeChatMessageRecord.milliseconds(date(2)),
            finishReason: "stop",
            tokenUsage: NativeChatTokenUsage(inputTokens: 12, outputTokens: 7, totalTokens: 19)
        )
        let completeMutation = NativeChatStorageMutation.completeExecution(
            threadID: thread.id,
            expectedThreadRevision: begunThread.revision,
            expectedRunning: running,
            assistantMessage: assistant,
            completedExecution: completed,
            updatedAt: date(2),
            expectedGeneration: begun.document.generation
        )
        let completion = try await store.mutate(
            ownerID: owner, mutationID: mutationID(3), mutation: completeMutation
        )
        let completedThread = try XCTUnwrap(completion.document.threads.first)
        XCTAssertEqual(completedThread.messages, [user, assistant])
        XCTAssertEqual(completedThread.executions, [completed])
        XCTAssertEqual(completion.receipt.executionID, running.executionID)
        XCTAssertEqual(completion.receipt.messageID, assistant.id)

        let replay = try await store.mutate(
            ownerID: owner, mutationID: mutationID(3), mutation: completeMutation
        )
        XCTAssertTrue(replay.replayed)
        let alteredTerminal = try running.transitioning(
            status: .complete,
            assistantMessageID: assistant.id,
            completedAtMilliseconds: try NativeChatMessageRecord.milliseconds(date(2)),
            finishReason: "length"
        )
        do {
            _ = try await store.mutate(
                ownerID: owner,
                mutationID: mutationID(3),
                mutation: .completeExecution(
                    threadID: thread.id,
                    expectedThreadRevision: begunThread.revision,
                    expectedRunning: running,
                    assistantMessage: assistant,
                    completedExecution: alteredTerminal,
                    updatedAt: date(2),
                    expectedGeneration: begun.document.generation
                )
            )
            XCTFail("A retained completion receipt accepted changed metadata")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
    }

    func testStartTerminalAndInterruptTransitionsNeverInventAssistantMessages() async throws {
        let owner = LocalProfileID()
        for (offset, status, code, kind) in [
            (0, NativeChatExecutionStatus.cancelled, nil, NativeChatMutationKind.terminalExecution),
            (1, .error, NativeChatExecutionFailureCode.providerFailure, .terminalExecution),
            (2, .interrupted, .appRestart, .interruptExecution),
        ] {
            let user = try NativeChatMessageRecord(
                id: branchUUID(namespace: 0x73, value: UInt64(offset + 1)),
                role: .user,
                content: "Existing branch prompt",
                createdAt: date(1)
            )
            let thread = try NativeChatThreadRecord(
                id: branchUUID(namespace: 0x74, value: UInt64(offset + 1)),
                revision: 1,
                createdAt: date(0),
                updatedAt: date(1),
                messages: [user]
            )
            let store = NativeChatThreadMemoryStorage(
                document: try NativeChatLibraryDocument(ownerID: owner, threads: [thread])
            )
            let running = try runningExecution(
                id: "terminal-\(offset)", userMessageID: user.id, startedAt: date(1)
            )
            let startMutation = NativeChatStorageMutation.startExecution(
                threadID: thread.id,
                expectedThreadRevision: thread.revision,
                execution: running,
                updatedAt: date(1),
                expectedGeneration: 0
            )
            _ = try await store.mutate(
                ownerID: owner,
                mutationID: mutationID(UInt64(10 + offset * 2)),
                mutation: startMutation
            )
            let startReplay = try await store.mutate(
                ownerID: owner,
                mutationID: mutationID(UInt64(10 + offset * 2)),
                mutation: startMutation
            )
            XCTAssertTrue(startReplay.replayed)
            do {
                _ = try await store.mutate(
                    ownerID: owner,
                    mutationID: mutationID(UInt64(10 + offset * 2)),
                    mutation: .startExecution(
                        threadID: thread.id,
                        expectedThreadRevision: thread.revision,
                        execution: running,
                        updatedAt: date(2),
                        expectedGeneration: 0
                    )
                )
                XCTFail("A retained start receipt accepted a changed timestamp")
            } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
            let terminal = try running.transitioning(
                status: status,
                completedAtMilliseconds: try NativeChatMessageRecord.milliseconds(date(2)),
                failureCode: code
            )
            let mutation: NativeChatStorageMutation = status == .interrupted
                ? .interruptExecution(
                    threadID: thread.id,
                    expectedThreadRevision: 2,
                    expectedRunning: running,
                    interruptedExecution: terminal,
                    updatedAt: date(2),
                    expectedGeneration: 1
                )
                : .terminalExecution(
                    threadID: thread.id,
                    expectedThreadRevision: 2,
                    expectedRunning: running,
                    terminalExecution: terminal,
                    updatedAt: date(2),
                    expectedGeneration: 1
                )
            let result = try await store.mutate(
                ownerID: owner,
                mutationID: mutationID(UInt64(11 + offset * 2)),
                mutation: mutation
            )
            XCTAssertEqual(result.receipt.kind, kind)
            XCTAssertEqual(result.document.threads[0].messages, [user])
            XCTAssertEqual(result.document.threads[0].executions, [terminal])
            XCTAssertNil(result.receipt.messageID)
            let terminalReplay = try await store.mutate(
                ownerID: owner,
                mutationID: mutationID(UInt64(11 + offset * 2)),
                mutation: mutation
            )
            XCTAssertTrue(terminalReplay.replayed)
            let changedMutation: NativeChatStorageMutation = status == .interrupted
                ? .interruptExecution(
                    threadID: thread.id,
                    expectedThreadRevision: 2,
                    expectedRunning: running,
                    interruptedExecution: terminal,
                    updatedAt: date(3),
                    expectedGeneration: 1
                )
                : .terminalExecution(
                    threadID: thread.id,
                    expectedThreadRevision: 2,
                    expectedRunning: running,
                    terminalExecution: terminal,
                    updatedAt: date(3),
                    expectedGeneration: 1
                )
            do {
                _ = try await store.mutate(
                    ownerID: owner,
                    mutationID: mutationID(UInt64(11 + offset * 2)),
                    mutation: changedMutation
                )
                XCTFail("A retained terminal receipt accepted a changed timestamp")
            } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
        }
    }

    func testCompactedExecutionReceiptsRequireExactResultProjection() async throws {
        let owner = LocalProfileID(), store = NativeChatThreadMemoryStorage()
        let thread = try makeThread()
        var result = try await store.mutate(
            ownerID: owner,
            mutationID: mutationID(1),
            mutation: .create(thread: thread, expectedGeneration: 0)
        )
        let user = try NativeChatMessageRecord(role: .user, content: "compact", createdAt: date(1))
        let running = try runningExecution(id: "compacted-run", userMessageID: user.id, startedAt: date(1))
        let begin = NativeChatStorageMutation.beginExecution(
            threadID: thread.id,
            expectedThreadRevision: 1,
            userMessage: user,
            execution: running,
            updatedAt: date(1),
            expectedGeneration: 1
        )
        result = try await store.mutate(ownerID: owner, mutationID: mutationID(2), mutation: begin)
        for sequence in 3...270 {
            let current = try XCTUnwrap(result.document.threads.first)
            result = try await store.mutate(
                ownerID: owner,
                mutationID: mutationID(UInt64(sequence)),
                mutation: .rename(
                    threadID: current.id,
                    expectedThreadRevision: current.revision,
                    title: "Compaction \(sequence)",
                    updatedAt: date(sequence),
                    expectedGeneration: result.document.generation
                )
            )
        }
        XCTAssertGreaterThanOrEqual(result.document.mutationReceiptFloor, 2)
        let replay = try await store.mutate(ownerID: owner, mutationID: mutationID(2), mutation: begin)
        XCTAssertTrue(replay.replayed)
        XCTAssertEqual(replay.receipt.executionID, running.executionID)

        let changed = try runningExecution(id: running.executionID, userMessageID: user.id, startedAt: date(2))
        do {
            _ = try await store.mutate(
                ownerID: owner,
                mutationID: mutationID(2),
                mutation: .beginExecution(
                    threadID: thread.id,
                    expectedThreadRevision: 1,
                    userMessage: user,
                    execution: changed,
                    updatedAt: date(1),
                    expectedGeneration: 1
                )
            )
            XCTFail("Compacted begin replay accepted altered immutable metadata")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .expiredIdempotency) }

        let current = try XCTUnwrap(result.document.threads.first)
        let terminal = try running.transitioning(
            status: .error,
            completedAtMilliseconds: try NativeChatMessageRecord.milliseconds(date(271)),
            failureCode: .providerFailure
        )
        let terminalMutation = NativeChatStorageMutation.terminalExecution(
            threadID: thread.id,
            expectedThreadRevision: current.revision,
            expectedRunning: running,
            terminalExecution: terminal,
            updatedAt: date(271),
            expectedGeneration: result.document.generation
        )
        result = try await store.mutate(
            ownerID: owner, mutationID: mutationID(271), mutation: terminalMutation
        )
        for sequence in 272...540 {
            let renamedThread = try XCTUnwrap(result.document.threads.first)
            result = try await store.mutate(
                ownerID: owner,
                mutationID: mutationID(UInt64(sequence)),
                mutation: .rename(
                    threadID: renamedThread.id,
                    expectedThreadRevision: renamedThread.revision,
                    title: "Terminal \(sequence)",
                    updatedAt: date(sequence),
                    expectedGeneration: result.document.generation
                )
            )
        }
        XCTAssertGreaterThanOrEqual(result.document.mutationReceiptFloor, 271)
        let terminalReplay = try await store.mutate(
            ownerID: owner, mutationID: mutationID(271), mutation: terminalMutation
        )
        XCTAssertTrue(terminalReplay.replayed)
        XCTAssertEqual(terminalReplay.receipt.kind, .terminalExecution)
    }

    func testCompactedLifecycleProjectionsEnumerateExactDriftMissingAndIllegalResults() async throws {
        let owner = LocalProfileID()
        let threadID = branchUUID(namespace: 0x75, value: 1)
        let user = try NativeChatMessageRecord(
            id: branchUUID(namespace: 0x76, value: 1),
            role: .user,
            content: "Compacted prompt",
            createdAt: date(1)
        )
        let assistant = try NativeChatMessageRecord(
            id: branchUUID(namespace: 0x77, value: 1),
            role: .assistant,
            content: "Compacted answer",
            createdAt: date(2)
        )
        let running = try runningExecution(
            id: "compacted-matrix",
            userMessageID: user.id,
            startedAt: date(1)
        )
        let changedRunning = try NativeChatExecutionRecord(
            executionID: running.executionID,
            userMessageID: user.id,
            startedAtMilliseconds: running.startedAtMilliseconds,
            providerKind: running.providerKind,
            providerID: running.providerID,
            modelID: "changed-model",
            status: .running
        )
        let completed = try running.transitioning(
            status: .complete,
            assistantMessageID: assistant.id,
            completedAtMilliseconds: NativeChatMessageRecord.milliseconds(date(2)),
            finishReason: "stop",
            tokenUsage: NativeChatTokenUsage(inputTokens: 12, outputTokens: 7, totalTokens: 19)
        )
        let changedComplete = try running.transitioning(
            status: .complete,
            assistantMessageID: assistant.id,
            completedAtMilliseconds: NativeChatMessageRecord.milliseconds(date(2)),
            finishReason: "length",
            tokenUsage: NativeChatTokenUsage(inputTokens: 12, outputTokens: 7, totalTokens: 19)
        )
        let failed = try running.transitioning(
            status: .error,
            completedAtMilliseconds: NativeChatMessageRecord.milliseconds(date(3)),
            failureCode: .providerFailure
        )
        let changedFailure = try running.transitioning(
            status: .error,
            completedAtMilliseconds: NativeChatMessageRecord.milliseconds(date(3)),
            failureCode: .timeout
        )
        let interrupted = try running.transitioning(
            status: .interrupted,
            completedAtMilliseconds: NativeChatMessageRecord.milliseconds(date(3)),
            failureCode: .appRestart
        )
        let changedInterrupt = try running.transitioning(
            status: .interrupted,
            completedAtMilliseconds: NativeChatMessageRecord.milliseconds(date(4)),
            failureCode: .appRestart
        )
        func thread(
            messages: [NativeChatMessageRecord],
            executions: [NativeChatExecutionRecord]
        ) throws -> NativeChatThreadRecord {
            try NativeChatThreadRecord(
                id: threadID,
                revision: 20,
                title: "Evolved compacted result",
                titleIsUserDefined: true,
                createdAt: date(0),
                updatedAt: date(10),
                messages: messages,
                executions: executions
            )
        }
        let runningThread = try thread(messages: [user], executions: [running])
        let missingExecutionThread = try thread(messages: [user], executions: [])
        let completeThread = try thread(messages: [user, assistant], executions: [completed])
        let changedCompleteThread = try thread(messages: [user, assistant], executions: [changedComplete])
        let failedThread = try thread(messages: [user], executions: [failed])
        let changedFailureThread = try thread(messages: [user], executions: [changedFailure])
        let interruptedThread = try thread(messages: [user], executions: [interrupted])
        let changedInterruptThread = try thread(messages: [user], executions: [changedInterrupt])
        let failedWithAssistantThread = try thread(messages: [user, assistant], executions: [failed])
        let expectedRevision: UInt64 = 5
        let expectedGeneration: UInt64 = 4

        let begin = NativeChatStorageMutation.beginExecution(
            threadID: threadID,
            expectedThreadRevision: expectedRevision,
            userMessage: user,
            execution: running,
            updatedAt: date(1),
            expectedGeneration: expectedGeneration
        )
        try await assertCompactedReplay(begin, owner: owner, threads: [runningThread])
        try await assertCompactedExpired(
            .beginExecution(
                threadID: threadID,
                expectedThreadRevision: expectedRevision,
                userMessage: user,
                execution: changedRunning,
                updatedAt: date(1),
                expectedGeneration: expectedGeneration
            ),
            owner: owner,
            threads: [runningThread]
        )
        try await assertCompactedExpired(begin, owner: owner, threads: [missingExecutionThread])
        try await assertCompactedExpired(
            .beginExecution(
                threadID: threadID,
                expectedThreadRevision: expectedRevision,
                userMessage: assistant,
                execution: running,
                updatedAt: date(1),
                expectedGeneration: expectedGeneration
            ),
            owner: owner,
            threads: [runningThread]
        )

        let start = NativeChatStorageMutation.startExecution(
            threadID: threadID,
            expectedThreadRevision: expectedRevision,
            execution: running,
            updatedAt: date(1),
            expectedGeneration: expectedGeneration
        )
        try await assertCompactedReplay(start, owner: owner, threads: [runningThread])
        try await assertCompactedExpired(
            .startExecution(
                threadID: threadID,
                expectedThreadRevision: expectedRevision,
                execution: changedRunning,
                updatedAt: date(1),
                expectedGeneration: expectedGeneration
            ),
            owner: owner,
            threads: [runningThread]
        )
        try await assertCompactedExpired(start, owner: owner, threads: [missingExecutionThread])
        try await assertCompactedExpired(
            .startExecution(
                threadID: threadID,
                expectedThreadRevision: expectedRevision,
                execution: completed,
                updatedAt: date(2),
                expectedGeneration: expectedGeneration
            ),
            owner: owner,
            threads: [completeThread]
        )

        let complete = NativeChatStorageMutation.completeExecution(
            threadID: threadID,
            expectedThreadRevision: expectedRevision,
            expectedRunning: running,
            assistantMessage: assistant,
            completedExecution: completed,
            updatedAt: date(2),
            expectedGeneration: expectedGeneration
        )
        try await assertCompactedReplay(complete, owner: owner, threads: [completeThread])
        try await assertCompactedExpired(
            .completeExecution(
                threadID: threadID,
                expectedThreadRevision: expectedRevision,
                expectedRunning: changedRunning,
                assistantMessage: assistant,
                completedExecution: completed,
                updatedAt: date(2),
                expectedGeneration: expectedGeneration
            ),
            owner: owner,
            threads: [completeThread]
        )
        try await assertCompactedExpired(
            .completeExecution(
                threadID: threadID,
                expectedThreadRevision: expectedRevision,
                expectedRunning: running,
                assistantMessage: assistant,
                completedExecution: changedComplete,
                updatedAt: date(2),
                expectedGeneration: expectedGeneration
            ),
            owner: owner,
            threads: [completeThread]
        )
        try await assertCompactedExpired(complete, owner: owner, threads: [runningThread])
        try await assertCompactedExpired(complete, owner: owner, threads: [changedCompleteThread])
        try await assertCompactedExpired(
            .completeExecution(
                threadID: threadID,
                expectedThreadRevision: expectedRevision,
                expectedRunning: running,
                assistantMessage: assistant,
                completedExecution: failed,
                updatedAt: date(3),
                expectedGeneration: expectedGeneration
            ),
            owner: owner,
            threads: [failedWithAssistantThread]
        )

        let terminal = NativeChatStorageMutation.terminalExecution(
            threadID: threadID,
            expectedThreadRevision: expectedRevision,
            expectedRunning: running,
            terminalExecution: failed,
            updatedAt: date(3),
            expectedGeneration: expectedGeneration
        )
        try await assertCompactedReplay(terminal, owner: owner, threads: [failedThread])
        try await assertCompactedExpired(
            .terminalExecution(
                threadID: threadID,
                expectedThreadRevision: expectedRevision,
                expectedRunning: changedRunning,
                terminalExecution: failed,
                updatedAt: date(3),
                expectedGeneration: expectedGeneration
            ),
            owner: owner,
            threads: [failedThread]
        )
        try await assertCompactedExpired(
            .terminalExecution(
                threadID: threadID,
                expectedThreadRevision: expectedRevision,
                expectedRunning: running,
                terminalExecution: changedFailure,
                updatedAt: date(3),
                expectedGeneration: expectedGeneration
            ),
            owner: owner,
            threads: [failedThread]
        )
        try await assertCompactedExpired(terminal, owner: owner, threads: [runningThread])
        try await assertCompactedExpired(terminal, owner: owner, threads: [changedFailureThread])
        try await assertCompactedExpired(
            .terminalExecution(
                threadID: threadID,
                expectedThreadRevision: expectedRevision,
                expectedRunning: running,
                terminalExecution: interrupted,
                updatedAt: date(3),
                expectedGeneration: expectedGeneration
            ),
            owner: owner,
            threads: [interruptedThread]
        )

        let interrupt = NativeChatStorageMutation.interruptExecution(
            threadID: threadID,
            expectedThreadRevision: expectedRevision,
            expectedRunning: running,
            interruptedExecution: interrupted,
            updatedAt: date(3),
            expectedGeneration: expectedGeneration
        )
        try await assertCompactedReplay(interrupt, owner: owner, threads: [interruptedThread])
        try await assertCompactedExpired(
            .interruptExecution(
                threadID: threadID,
                expectedThreadRevision: expectedRevision,
                expectedRunning: changedRunning,
                interruptedExecution: interrupted,
                updatedAt: date(3),
                expectedGeneration: expectedGeneration
            ),
            owner: owner,
            threads: [interruptedThread]
        )
        try await assertCompactedExpired(
            .interruptExecution(
                threadID: threadID,
                expectedThreadRevision: expectedRevision,
                expectedRunning: running,
                interruptedExecution: changedInterrupt,
                updatedAt: date(4),
                expectedGeneration: expectedGeneration
            ),
            owner: owner,
            threads: [interruptedThread]
        )
        try await assertCompactedExpired(interrupt, owner: owner, threads: [runningThread])
        try await assertCompactedExpired(interrupt, owner: owner, threads: [changedInterruptThread])
        try await assertCompactedExpired(
            .interruptExecution(
                threadID: threadID,
                expectedThreadRevision: expectedRevision,
                expectedRunning: running,
                interruptedExecution: failed,
                updatedAt: date(3),
                expectedGeneration: expectedGeneration
            ),
            owner: owner,
            threads: [failedThread]
        )
    }

    func testBranchClonesConversationContentWithoutExecutionClaims() async throws {
        let owner = LocalProfileID()
        let base = try makeBranchSource([
            (.user, "first"), (.assistant, "answer"), (.user, "branch here"),
        ])
        let completed = try NativeChatExecutionRecord(
            executionID: "parent-only-run",
            userMessageID: base.messages[0].id,
            assistantMessageID: base.messages[1].id,
            startedAtMilliseconds: base.messages[0].createdAtMilliseconds,
            completedAtMilliseconds: base.messages[1].createdAtMilliseconds,
            providerKind: "local",
            providerID: "provider",
            modelID: "model",
            status: .complete,
            finishReason: "stop",
            tokenUsage: NativeChatTokenUsage(totalTokens: 2)
        )
        let source = try NativeChatThreadRecord(
            id: base.id,
            revision: base.revision,
            title: base.title,
            titleIsUserDefined: base.titleIsUserDefined,
            createdAtMilliseconds: base.createdAtMilliseconds,
            updatedAtMilliseconds: base.updatedAtMilliseconds,
            messages: base.messages,
            executions: [completed]
        )
        let document = try NativeChatLibraryDocument(ownerID: owner, generation: 4, threads: [source])
        let store = NativeChatThreadMemoryStorage(document: document)
        let intent = try makeBranchIntent(
            source: source,
            targetIndex: 2,
            kind: .retry,
            submittedContent: "branch here",
            expectedGeneration: 4,
            sequence: 5
        )
        let result = try await store.mutate(
            ownerID: owner, mutationID: intent.mutationID, mutation: .branch(intent: intent)
        )
        XCTAssertEqual(result.document.threads.first(where: { $0.id == source.id })?.executions, [completed])
        XCTAssertTrue(try XCTUnwrap(result.document.threads.first(where: { $0.id == intent.branchID })).executions.isEmpty)
    }

    func testReceiptCompactionContinuesAndRecentReplayIsExactWhileExpiredReplayFails() async throws {
        let owner = LocalProfileID(), store = NativeChatThreadMemoryStorage(), thread = try makeThread()
        var result = try await store.mutate(
            ownerID: owner, mutationID: try mutationID(1),
            mutation: .create(thread: thread, expectedGeneration: 0)
        )
        var oldRename: NativeChatStorageMutation?
        var recentRename: NativeChatStorageMutation?
        for index in 1...300 {
            let current = try XCTUnwrap(result.document.threads.first)
            let rename = NativeChatStorageMutation.rename(
                threadID: thread.id, expectedThreadRevision: current.revision,
                title: "Title \(index)", updatedAt: date(index + 1),
                expectedGeneration: result.document.generation
            )
            if index == 1 { oldRename = rename }
            if index == 300 { recentRename = rename }
            result = try await store.mutate(
                ownerID: owner, mutationID: try mutationID(UInt64(index + 1)), mutation: rename
            )
        }
        XCTAssertEqual(result.document.mutationReceipts.count, 256)
        XCTAssertEqual(result.document.mutationReceiptFloor, 45)

        let replay = try await store.mutate(
            ownerID: owner, mutationID: try mutationID(301), mutation: try XCTUnwrap(recentRename)
        )
        XCTAssertTrue(replay.replayed)
        XCTAssertEqual(replay.receipt, result.receipt)

        let beforeCycle = try XCTUnwrap(result.document.threads.first)
        result = try await store.mutate(
            ownerID: owner, mutationID: try mutationID(302),
            mutation: .rename(threadID: thread.id, expectedThreadRevision: beforeCycle.revision,
                              title: "Title 1", updatedAt: date(350),
                              expectedGeneration: result.document.generation)
        )
        do {
            _ = try await store.mutate(
                ownerID: owner, mutationID: try mutationID(2), mutation: try XCTUnwrap(oldRename)
            )
            XCTFail("Compacted mutation was accepted as fresh")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .expiredIdempotency) }

        let latest = try XCTUnwrap(result.document.threads.first)
        let message = try NativeChatMessageRecord(role: .user, content: "Still writable", createdAt: date(400))
        result = try await store.mutate(
            ownerID: owner, mutationID: try mutationID(303),
            mutation: .append(threadID: thread.id, expectedThreadRevision: latest.revision,
                              message: message, updatedAt: date(400), expectedGeneration: result.document.generation)
        )
        _ = try await store.mutate(
            ownerID: owner, mutationID: try mutationID(304),
            mutation: .delete(threadID: thread.id,
                              expectedThreadRevision: try XCTUnwrap(result.document.threads.first).revision,
                              updatedAt: date(401),
                              expectedGeneration: result.document.generation)
        )
    }

    func testMutationIdentityBindsAllPreconditionsTimestampsAndPayload() async throws {
        let owner = LocalProfileID(), thread = try makeThread(), store = NativeChatThreadMemoryStorage()
        let createID = try mutationID(1)
        let created = try await store.mutate(
            ownerID: owner, mutationID: createID,
            mutation: .create(thread: thread, expectedGeneration: 0)
        )
        for variant in [
            NativeChatStorageMutation.create(thread: thread, expectedGeneration: 1),
            .create(
                thread: try NativeChatThreadRecord(
                    id: thread.id, title: "Different create payload", createdAt: date(0)
                ),
                expectedGeneration: 0
            ),
        ] {
            do {
                _ = try await store.mutate(ownerID: owner, mutationID: createID, mutation: variant)
                XCTFail("Create identity accepted altered semantics")
            } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
        }

        let messageID = UUID()
        let message = try NativeChatMessageRecord(
            id: messageID, role: .user, content: "bound", createdAt: date(1)
        )
        let appendID = try mutationID(2)
        let original = NativeChatStorageMutation.append(
            threadID: thread.id, expectedThreadRevision: 1, message: message,
            updatedAt: date(1), expectedGeneration: created.document.generation
        )
        let appended = try await store.mutate(ownerID: owner, mutationID: appendID, mutation: original)
        let alteredMessage = try NativeChatMessageRecord(
            id: messageID, role: .user, content: "altered", createdAt: date(1)
        )
        let variants: [NativeChatStorageMutation] = [
            .append(threadID: thread.id, expectedThreadRevision: 2, message: message,
                    updatedAt: date(1), expectedGeneration: 1),
            .append(threadID: thread.id, expectedThreadRevision: 1, message: message,
                    updatedAt: date(2), expectedGeneration: 1),
            .append(threadID: thread.id, expectedThreadRevision: 1, message: message,
                    updatedAt: date(1), expectedGeneration: 2),
            .append(threadID: thread.id, expectedThreadRevision: 1, message: alteredMessage,
                    updatedAt: date(1), expectedGeneration: 1),
        ]
        for variant in variants {
            do {
                _ = try await store.mutate(ownerID: owner, mutationID: appendID, mutation: variant)
                XCTFail("Same mutation identity accepted altered semantics")
            } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
        }

        let renameID = try mutationID(3)
        let rename = NativeChatStorageMutation.rename(
            threadID: thread.id,
            expectedThreadRevision: try XCTUnwrap(appended.document.threads.first).revision,
            title: "Bound rename", updatedAt: date(3),
            expectedGeneration: appended.document.generation
        )
        let renamed = try await store.mutate(ownerID: owner, mutationID: renameID, mutation: rename)
        let renameVariants: [NativeChatStorageMutation] = [
            .rename(threadID: thread.id, expectedThreadRevision: 3, title: "Bound rename",
                    updatedAt: date(3), expectedGeneration: 2),
            .rename(threadID: thread.id, expectedThreadRevision: 2, title: "Different rename",
                    updatedAt: date(3), expectedGeneration: 2),
            .rename(threadID: thread.id, expectedThreadRevision: 2, title: "Bound rename",
                    updatedAt: date(4), expectedGeneration: 2),
            .rename(threadID: thread.id, expectedThreadRevision: 2, title: "Bound rename",
                    updatedAt: date(3), expectedGeneration: 3),
        ]
        for variant in renameVariants {
            do {
                _ = try await store.mutate(ownerID: owner, mutationID: renameID, mutation: variant)
                XCTFail("Rename identity accepted altered semantics")
            } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
        }

        let deleteID = try mutationID(4)
        let delete = NativeChatStorageMutation.delete(
            threadID: thread.id,
            expectedThreadRevision: try XCTUnwrap(renamed.document.threads.first).revision,
            updatedAt: date(5),
            expectedGeneration: renamed.document.generation
        )
        _ = try await store.mutate(ownerID: owner, mutationID: deleteID, mutation: delete)
        for variant in [
            NativeChatStorageMutation.delete(
                threadID: thread.id, expectedThreadRevision: 4,
                updatedAt: date(5), expectedGeneration: 3
            ),
            .delete(threadID: thread.id, expectedThreadRevision: 3,
                    updatedAt: date(6), expectedGeneration: 3),
            .delete(threadID: thread.id, expectedThreadRevision: 3,
                    updatedAt: date(5), expectedGeneration: 4),
        ] {
            do {
                _ = try await store.mutate(ownerID: owner, mutationID: deleteID, mutation: variant)
                XCTFail("Delete identity accepted altered semantics")
            } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }
        }
    }

    func testAtomicRetryAndMiddleEditBuildExactIndependentBranchesAndPreserveSource() async throws {
        let owner = LocalProfileID()
        let source = try makeBranchSource([
            (.user, "First prompt"),
            (.assistant, "First answer"),
            (.user, "Retry this prompt"),
            (.assistant, "Retry this answer"),
        ])
        let original = try NativeChatLibraryDocument(ownerID: owner, generation: 5, threads: [source])
        let store = NativeChatThreadMemoryStorage(document: original)
        let retry = try makeBranchIntent(
            source: source,
            targetIndex: 2,
            kind: .retry,
            submittedContent: "Retry this prompt",
            expectedGeneration: 5,
            sequence: 6,
            baseMilliseconds: 2_100_000_000_000
        )

        let retried = try await store.mutate(
            ownerID: owner,
            mutationID: retry.mutationID,
            mutation: .branch(intent: retry)
        )
        XCTAssertEqual(retried.receipt.kind, .branchThread)
        XCTAssertEqual(retried.receipt.messageID, retry.submittedMessageID)
        XCTAssertEqual(retried.receipt.resultingThreadRevision, 1)
        XCTAssertEqual(retried.receipt.digestSchemaVersion, .currentV3)
        XCTAssertEqual(retried.document.threads.first(where: { $0.id == source.id }), source)
        let retryBranch = try XCTUnwrap(retried.document.threads.first(where: { $0.id == retry.branchID }))
        XCTAssertEqual(retryBranch.revision, 1)
        XCTAssertEqual(retryBranch.title, NativeChatThreadRecord.derivedTitle(from: retry.submittedContent))
        XCTAssertFalse(retryBranch.titleIsUserDefined)
        XCTAssertEqual(retryBranch.lineage, NativeChatThreadLineage(
            kind: .retry,
            parentThreadID: source.id,
            parentMessageID: source.messages[2].id
        ))
        XCTAssertEqual(retryBranch.messages.map(\.id),
                       retry.clonedMessages.map(\.clonedMessageID) + [retry.submittedMessageID])
        XCTAssertEqual(retryBranch.messages.map(\.role), [.user, .assistant, .user])
        XCTAssertEqual(retryBranch.messages.map(\.content),
                       ["First prompt", "First answer", "Retry this prompt"])
        XCTAssertEqual(retryBranch.messages.map(\.createdAtMilliseconds),
                       [2_100_000_000_000, 2_100_000_000_001, 2_100_000_000_002])
        XCTAssertTrue(Set(retryBranch.messages.map(\.id)).isDisjoint(with: Set(source.messages.map(\.id))))
        let exactReplay = try await store.mutate(
            ownerID: owner,
            mutationID: retry.mutationID,
            mutation: .branch(intent: retry)
        )
        XCTAssertTrue(exactReplay.replayed)
        XCTAssertEqual(exactReplay.receipt.digestSchemaVersion, .currentV3)
        let changedSameIdentity = try copiedBranchIntent(
            retry,
            expectedGeneration: retry.expectedGeneration + 1
        )
        do {
            _ = try await store.mutate(
                ownerID: owner,
                mutationID: retry.mutationID,
                mutation: .branch(intent: changedSameIdentity)
            )
            XCTFail("A retained branch receipt accepted a changed intent")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .staleThread) }

        let edit = try makeBranchIntent(
            source: source,
            targetIndex: 0,
            kind: .edit,
            submittedContent: "Edited opening prompt",
            expectedGeneration: retried.document.generation,
            sequence: 7,
            baseMilliseconds: 2_100_000_001_000
        )
        let edited = try await store.mutate(
            ownerID: owner,
            mutationID: edit.mutationID,
            mutation: .branch(intent: edit)
        )
        XCTAssertEqual(edited.document.threads.first(where: { $0.id == source.id }), source)
        let editBranch = try XCTUnwrap(edited.document.threads.first(where: { $0.id == edit.branchID }))
        XCTAssertEqual(editBranch.messages.map(\.content), ["Edited opening prompt"])
        XCTAssertEqual(editBranch.messages.map(\.id), [edit.submittedMessageID])
        XCTAssertEqual(editBranch.lineage?.kind, .edit)
        XCTAssertEqual(editBranch.createdAtMilliseconds, 2_100_000_001_000)
        XCTAssertEqual(editBranch.updatedAtMilliseconds, 2_100_000_001_000)
    }

    func testBranchDigestIsFrozenAndBindsEveryIndependentPremintedField() throws {
        let source = try makeBranchSource([
            (.user, "First prompt"),
            (.assistant, "First answer"),
            (.user, "Target prompt"),
        ])
        let base = try makeBranchIntent(
            source: source,
            targetIndex: 2,
            kind: .edit,
            submittedContent: "Target prompt",
            expectedGeneration: 7,
            sequence: 41,
            baseMilliseconds: 2_400_000_000_000
        )
        let firstClone = base.clonedMessages[0]
        let secondClone = base.clonedMessages[1]
        let retimedClones = try base.clonedMessages.enumerated().map { index, clone in
            try NativeChatBranchMessageClone(
                sourceMessageID: clone.sourceMessageID,
                sourceRole: clone.sourceRole,
                sourceContent: clone.sourceContent,
                sourceCreatedAtMilliseconds: clone.sourceCreatedAtMilliseconds,
                clonedMessageID: clone.clonedMessageID,
                clonedCreatedAtMilliseconds: base.branchCreatedAtMilliseconds + 100 + Int64(index)
            )
        }
        let variants = try [
            copiedBranchIntent(base, mutationID: mutationID(42)),
            copiedBranchIntent(base, expectedGeneration: 8),
            copiedBranchIntent(base, branchID: branchUUID(namespace: 0xB1, value: 41)),
            copiedBranchIntent(base, kind: .retry),
            copiedBranchIntent(base, sourceThreadID: branchUUID(namespace: 0x91, value: 1)),
            copiedBranchIntent(base, sourceThreadRevision: base.sourceThreadRevision + 1),
            copiedBranchIntent(base, targetMessageID: branchUUID(namespace: 0x92, value: 1)),
            copiedBranchIntent(base, targetMessageContent: "Changed target snapshot"),
            copiedBranchIntent(
                base,
                targetMessageCreatedAtMilliseconds: base.targetMessageCreatedAtMilliseconds + 1
            ),
            copiedBranchIntent(base, clonedMessages: [
                try NativeChatBranchMessageClone(
                    sourceMessageID: branchUUID(namespace: 0x93, value: 1),
                    sourceRole: firstClone.sourceRole,
                    sourceContent: firstClone.sourceContent,
                    sourceCreatedAtMilliseconds: firstClone.sourceCreatedAtMilliseconds,
                    clonedMessageID: firstClone.clonedMessageID,
                    clonedCreatedAtMilliseconds: firstClone.clonedCreatedAtMilliseconds
                ),
                secondClone,
            ]),
            copiedBranchIntent(base, clonedMessages: [
                try NativeChatBranchMessageClone(
                    sourceMessageID: firstClone.sourceMessageID,
                    sourceRole: .assistant,
                    sourceContent: firstClone.sourceContent,
                    sourceCreatedAtMilliseconds: firstClone.sourceCreatedAtMilliseconds,
                    clonedMessageID: firstClone.clonedMessageID,
                    clonedCreatedAtMilliseconds: firstClone.clonedCreatedAtMilliseconds
                ),
                secondClone,
            ]),
            copiedBranchIntent(base, clonedMessages: [
                try NativeChatBranchMessageClone(
                    sourceMessageID: firstClone.sourceMessageID,
                    sourceRole: firstClone.sourceRole,
                    sourceContent: "Changed clone snapshot",
                    sourceCreatedAtMilliseconds: firstClone.sourceCreatedAtMilliseconds,
                    clonedMessageID: firstClone.clonedMessageID,
                    clonedCreatedAtMilliseconds: firstClone.clonedCreatedAtMilliseconds
                ),
                secondClone,
            ]),
            copiedBranchIntent(base, clonedMessages: [
                try NativeChatBranchMessageClone(
                    sourceMessageID: firstClone.sourceMessageID,
                    sourceRole: firstClone.sourceRole,
                    sourceContent: firstClone.sourceContent,
                    sourceCreatedAtMilliseconds: firstClone.sourceCreatedAtMilliseconds + 1,
                    clonedMessageID: firstClone.clonedMessageID,
                    clonedCreatedAtMilliseconds: firstClone.clonedCreatedAtMilliseconds
                ),
                secondClone,
            ]),
            copiedBranchIntent(base, clonedMessages: [
                try NativeChatBranchMessageClone(
                    sourceMessageID: firstClone.sourceMessageID,
                    sourceRole: firstClone.sourceRole,
                    sourceContent: firstClone.sourceContent,
                    sourceCreatedAtMilliseconds: firstClone.sourceCreatedAtMilliseconds,
                    clonedMessageID: branchUUID(namespace: 0x94, value: 1),
                    clonedCreatedAtMilliseconds: firstClone.clonedCreatedAtMilliseconds
                ),
                secondClone,
            ]),
            copiedBranchIntent(base, submittedMessageID: branchUUID(namespace: 0x95, value: 1)),
            copiedBranchIntent(base, submittedContent: "Changed submitted prompt"),
            copiedBranchIntent(
                base,
                clonedMessages: retimedClones,
                branchCreatedAtMilliseconds: base.branchCreatedAtMilliseconds + 100,
                submittedMessageCreatedAtMilliseconds: base.submittedMessageCreatedAtMilliseconds + 100
            ),
        ]
        let baseDigest = try NativeChatStorageMutation.branch(intent: base).payloadDigest(
            digestSchemaVersion: .currentV2
        )
        let variantDigests = try variants.map {
            try NativeChatStorageMutation.branch(intent: $0).payloadDigest(
                digestSchemaVersion: .currentV2
            )
        }
        XCTAssertEqual(Set([baseDigest] + variantDigests).count, variants.count + 1)
        XCTAssertEqual(
            baseDigest.base64EncodedString(),
            "72+c3XJM2C+WDdCiD8LAYBKi/pEjOyxOqBWtvF/czpE="
        )
    }

    func testSchemaThreeLifecycleAndBranchDigestsAreFrozen() throws {
        let threadID = branchUUID(namespace: 0x31, value: 1)
        let user = try NativeChatMessageRecord(
            id: branchUUID(namespace: 0x32, value: 1),
            role: .user,
            content: "Golden prompt",
            createdAt: date(1)
        )
        let running = try NativeChatExecutionRecord(
            executionID: "golden-run_1",
            userMessageID: user.id,
            startedAtMilliseconds: NativeChatMessageRecord.milliseconds(date(1)),
            providerKind: "openai-compatible",
            providerID: "golden-provider",
            modelID: "golden/model-v1",
            status: .running
        )
        let assistant = try NativeChatMessageRecord(
            id: branchUUID(namespace: 0x33, value: 1),
            role: .assistant,
            content: "Golden answer",
            createdAt: date(2)
        )
        let completed = try running.transitioning(
            status: .complete,
            assistantMessageID: assistant.id,
            completedAtMilliseconds: NativeChatMessageRecord.milliseconds(date(2)),
            finishReason: "stop",
            tokenUsage: NativeChatTokenUsage(inputTokens: 12, outputTokens: 7, totalTokens: 42)
        )
        let failed = try running.transitioning(
            status: .error,
            completedAtMilliseconds: NativeChatMessageRecord.milliseconds(date(3)),
            failureCode: .providerFailure
        )
        let interrupted = try running.transitioning(
            status: .interrupted,
            completedAtMilliseconds: NativeChatMessageRecord.milliseconds(date(3)),
            failureCode: .appRestart
        )
        let source = try makeBranchSource([
            (.user, "Golden source"), (.assistant, "Golden prior answer"), (.user, "Golden target"),
        ])
        let branch = try makeBranchIntent(
            source: source,
            targetIndex: 2,
            kind: .edit,
            submittedContent: "Golden edited target",
            expectedGeneration: 7,
            sequence: 46,
            baseMilliseconds: 2_400_000_000_000
        )
        let mutations: [(String, NativeChatStorageMutation)] = [
            ("branch", .branch(intent: branch)),
            ("begin", .beginExecution(
                threadID: threadID,
                expectedThreadRevision: 4,
                userMessage: user,
                execution: running,
                updatedAt: date(1),
                expectedGeneration: 7
            )),
            ("start", .startExecution(
                threadID: threadID,
                expectedThreadRevision: 4,
                execution: running,
                updatedAt: date(1),
                expectedGeneration: 7
            )),
            ("complete", .completeExecution(
                threadID: threadID,
                expectedThreadRevision: 5,
                expectedRunning: running,
                assistantMessage: assistant,
                completedExecution: completed,
                updatedAt: date(2),
                expectedGeneration: 8
            )),
            ("terminal", .terminalExecution(
                threadID: threadID,
                expectedThreadRevision: 5,
                expectedRunning: running,
                terminalExecution: failed,
                updatedAt: date(3),
                expectedGeneration: 8
            )),
            ("interrupt", .interruptExecution(
                threadID: threadID,
                expectedThreadRevision: 5,
                expectedRunning: running,
                interruptedExecution: interrupted,
                updatedAt: date(3),
                expectedGeneration: 8
            )),
        ]
        let actual = try Dictionary(uniqueKeysWithValues: mutations.map { name, mutation in
            (
                name,
                try mutation.payloadDigest(digestSchemaVersion: .currentV3).base64EncodedString()
            )
        })
        XCTAssertEqual(actual, [
            "branch": "2nveQ/K76l5AzWfy+tfCEcGByY/5qb1+t1SWm9xNUaM=",
            "begin": "bMD1/Jd9brlw8RGIQk4/A4SQXsuKQ6/FpiPCJk/uhn8=",
            "start": "hs3kELFRYg6hW2VjBZDAbdr/fRuaC1wltL3t/sn4ccU=",
            "complete": "qf4vbpA4z17w8f6ys4LDcCJ7jV5ZeXdu3AMOk8PukLY=",
            "terminal": "dBbJzVBgowbF5gGwfeEvfdt0sENtsNcFfz2cASzXDzE=",
            "interrupt": "c0jYLvMl9bn5QfKcj2cH8ykaXGLInIRIvgfhSnEFjWU=",
        ])
    }

    func testBranchFreshValidationRejectsStaleDeletedWrongRoleContentGenerationAndDuplicateIDs() async throws {
        let owner = LocalProfileID()
        let source = try makeBranchSource([
            (.user, "Target"),
            (.assistant, "Existing answer"),
            (.user, "Later prompt"),
            (.assistant, "Later answer"),
        ])
        let document = try NativeChatLibraryDocument(ownerID: owner, generation: 8, threads: [source])

        let cases: [(NativeChatBranchIntent, NativeChatLibraryError)] = [
            (try makeBranchIntent(source: source, targetIndex: 0, kind: .edit,
                                  submittedContent: "Edit", expectedGeneration: 8, sequence: 9,
                                  sourceRevision: source.revision + 1), .staleThread),
            (try makeBranchIntent(source: source, targetIndex: 1, kind: .edit,
                                  submittedContent: "Edit", expectedGeneration: 8, sequence: 10), .staleThread),
            (try makeBranchIntent(source: source, targetIndex: 0, kind: .edit,
                                  submittedContent: "Edit", expectedGeneration: 8, sequence: 11,
                                  targetContent: "Changed confirmation"), .staleThread),
            (try makeBranchIntent(source: source, targetIndex: 0, kind: .edit,
                                  submittedContent: "Edit", expectedGeneration: 9, sequence: 12), .staleThread),
            (try makeBranchIntent(source: source, targetIndex: 0, kind: .edit,
                                  submittedContent: "Edit", expectedGeneration: 8, sequence: 13,
                                  submittedMessageID: source.messages[2].id), .duplicateMessageID),
        ]
        for (intent, expectedError) in cases {
            let store = NativeChatThreadMemoryStorage(document: document)
            do {
                _ = try await store.mutate(
                    ownerID: owner,
                    mutationID: intent.mutationID,
                    mutation: .branch(intent: intent)
                )
                XCTFail("Invalid branch intent committed")
            } catch { XCTAssertEqual(error as? NativeChatLibraryError, expectedError) }
            let unchanged = try await store.load(ownerID: owner)
            XCTAssertEqual(unchanged, document)
        }

        let cloneBase = try makeBranchIntent(
            source: source,
            targetIndex: 2,
            kind: .edit,
            submittedContent: "Edited later prompt",
            expectedGeneration: 8,
            sequence: 15
        )
        let firstClone = cloneBase.clonedMessages[0]
        let wrongSnapshot = try copiedBranchIntent(cloneBase, clonedMessages: [
            try NativeChatBranchMessageClone(
                sourceMessageID: firstClone.sourceMessageID,
                sourceRole: firstClone.sourceRole,
                sourceContent: "Changed clone snapshot",
                sourceCreatedAtMilliseconds: firstClone.sourceCreatedAtMilliseconds,
                clonedMessageID: firstClone.clonedMessageID,
                clonedCreatedAtMilliseconds: firstClone.clonedCreatedAtMilliseconds
            ),
            cloneBase.clonedMessages[1],
        ])
        let collidingClone = try copiedBranchIntent(cloneBase, clonedMessages: [
            try NativeChatBranchMessageClone(
                sourceMessageID: firstClone.sourceMessageID,
                sourceRole: firstClone.sourceRole,
                sourceContent: firstClone.sourceContent,
                sourceCreatedAtMilliseconds: firstClone.sourceCreatedAtMilliseconds,
                clonedMessageID: source.messages[3].id,
                clonedCreatedAtMilliseconds: firstClone.clonedCreatedAtMilliseconds
            ),
            cloneBase.clonedMessages[1],
        ])
        for (intent, expectedError) in [
            (wrongSnapshot, NativeChatLibraryError.staleThread),
            (collidingClone, NativeChatLibraryError.duplicateMessageID),
        ] {
            let store = NativeChatThreadMemoryStorage(document: document)
            do {
                _ = try await store.mutate(
                    ownerID: owner,
                    mutationID: intent.mutationID,
                    mutation: .branch(intent: intent)
                )
                XCTFail("Invalid cloned prefix committed")
            } catch { XCTAssertEqual(error as? NativeChatLibraryError, expectedError) }
            let unchanged = try await store.load(ownerID: owner)
            XCTAssertEqual(unchanged, document)
        }

        let deletedIntent = try makeBranchIntent(
            source: source, targetIndex: 0, kind: .retry, submittedContent: "Target",
            expectedGeneration: 8, sequence: 14
        )
        let deletedDocument = try NativeChatLibraryDocument(ownerID: owner, generation: 8)
        let deletedStore = NativeChatThreadMemoryStorage(document: deletedDocument)
        do {
            _ = try await deletedStore.mutate(
                ownerID: owner,
                mutationID: deletedIntent.mutationID,
                mutation: .branch(intent: deletedIntent)
            )
            XCTFail("Deleted source produced a branch")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .threadNotFound) }
        let unchangedDeleted = try await deletedStore.load(ownerID: owner)
        XCTAssertEqual(unchangedDeleted, deletedDocument)
    }

    func testCompactedBranchReplayRequiresExactImmutableResultProjection() async throws {
        let owner = LocalProfileID()
        let source = try makeBranchSource([(.user, "First"), (.assistant, "Answer"), (.user, "Target")])
        let intent = try makeBranchIntent(
            source: source, targetIndex: 2, kind: .edit, submittedContent: "Edited target",
            expectedGeneration: 0, sequence: 1
        )
        let committed = try await NativeChatThreadMemoryStorage(
            document: NativeChatLibraryDocument(ownerID: owner, threads: [source])
        ).mutate(ownerID: owner, mutationID: intent.mutationID, mutation: .branch(intent: intent))
        let branch = try XCTUnwrap(committed.document.threads.first(where: { $0.id == intent.branchID }))
        let renameDate = Date(
            timeIntervalSince1970: Double(branch.updatedAtMilliseconds + 1) / 1_000
        )
        let appendDate = Date(
            timeIntervalSince1970: Double(branch.updatedAtMilliseconds + 2) / 1_000
        )
        let renamed = try branch.renamed(to: "User title", updatedAt: renameDate)
        let evolved = try renamed.appending(
            NativeChatMessageRecord(
                id: branchUUID(namespace: 0xA0, value: 1),
                role: .assistant,
                content: "Later durable answer",
                createdAt: appendDate
            ),
            updatedAt: appendDate
        )
        let compacted = try NativeChatLibraryDocument(
            ownerID: owner,
            generation: 300,
            mutationReceiptFloor: intent.mutationID.sequence,
            threads: [evolved]
        )
        let replay = try await NativeChatThreadMemoryStorage(document: compacted).mutate(
            ownerID: owner,
            mutationID: intent.mutationID,
            mutation: .branch(intent: intent)
        )
        XCTAssertTrue(replay.replayed)
        XCTAssertEqual(replay.document, compacted)
        XCTAssertEqual(replay.receipt.resultingThreadRevision, 1)

        let wrongCreatedAt = try NativeChatThreadRecord(
            id: branch.id,
            revision: branch.revision,
            title: branch.title,
            titleIsUserDefined: branch.titleIsUserDefined,
            createdAtMilliseconds: branch.createdAtMilliseconds - 1,
            updatedAtMilliseconds: branch.updatedAtMilliseconds,
            messages: branch.messages,
            lineage: branch.lineage
        )
        let impossibleRename = try NativeChatThreadRecord(
            id: branch.id,
            revision: 1,
            title: "Impossible without a rename mutation",
            titleIsUserDefined: true,
            createdAtMilliseconds: branch.createdAtMilliseconds,
            updatedAtMilliseconds: branch.updatedAtMilliseconds,
            messages: branch.messages,
            lineage: branch.lineage
        )
        for badThreads in [[wrongCreatedAt], [impossibleRename], []] {
            let bad = try NativeChatLibraryDocument(
                ownerID: owner,
                generation: 300,
                mutationReceiptFloor: intent.mutationID.sequence,
                threads: badThreads
            )
            let store = NativeChatThreadMemoryStorage(document: bad)
            do {
                _ = try await store.mutate(
                    ownerID: owner,
                    mutationID: intent.mutationID,
                    mutation: .branch(intent: intent)
                )
                XCTFail("Unproven compacted branch replayed")
            } catch { XCTAssertEqual(error as? NativeChatLibraryError, .expiredIdempotency) }
            let unchanged = try await store.load(ownerID: owner)
            XCTAssertEqual(unchanged, bad)
        }
    }

    func testBranchAssistantSlotReservationsAtThreadAndGlobalBoundsAreAtomic() async throws {
        let owner = LocalProfileID()
        let source = try makeSizedBranchSource(ordinal: 1, messageCount: 100)
        let supportingThreads = try (2...9).map {
            try makeSizedBranchSource(ordinal: UInt64($0), messageCount: 100)
        }
        let exactDocument = try NativeChatLibraryDocument(
            ownerID: owner,
            threads: [source] + supportingThreads
        )
        XCTAssertEqual(exactDocument.threads.reduce(0) { $0 + $1.messages.count }, 900)
        let exactIntent = try makeBranchIntent(
            source: source,
            targetIndex: 98,
            kind: .retry,
            submittedContent: source.messages[98].content,
            expectedGeneration: exactDocument.generation,
            sequence: 1
        )
        XCTAssertEqual(exactIntent.clonedMessages.count + 1, 99)

        let exactStore = NativeChatThreadMemoryStorage(document: exactDocument)
        let accepted = try await exactStore.mutate(
            ownerID: owner,
            mutationID: exactIntent.mutationID,
            mutation: .branch(intent: exactIntent)
        )
        let acceptedBranch = try XCTUnwrap(
            accepted.document.threads.first(where: { $0.id == exactIntent.branchID })
        )
        XCTAssertEqual(acceptedBranch.messages.count, 99)
        XCTAssertEqual(accepted.document.threads.reduce(0) { $0 + $1.messages.count }, 999)

        let extra = try makeSizedBranchSource(ordinal: 10, messageCount: 1)
        let overDocument = try NativeChatLibraryDocument(
            ownerID: owner,
            threads: exactDocument.threads + [extra]
        )
        let overIntent = try makeBranchIntent(
            source: source,
            targetIndex: 98,
            kind: .retry,
            submittedContent: source.messages[98].content,
            expectedGeneration: overDocument.generation,
            sequence: 2
        )
        let memory = NativeChatThreadMemoryStorage(document: overDocument)
        try await assertRejected(
            .branch(intent: overIntent),
            owner: owner,
            document: overDocument,
            memory: memory,
            error: .messageLimit,
            mutationID: overIntent.mutationID
        )
    }

    func testBranchThreadBoundariesPreserveCommittedState() async throws {
        let owner = LocalProfileID()
        let source = try makeSizedBranchSource(ordinal: 1, messageCount: 1)
        let exactThreadDocument = try NativeChatLibraryDocument(
            ownerID: owner,
            threads: [source] + (2...255).map {
                try makeSizedBranchSource(ordinal: UInt64($0), messageCount: 0)
            }
        )
        let exactThreadIntent = try makeBranchIntent(
            source: source,
            targetIndex: 0,
            kind: .retry,
            submittedContent: source.messages[0].content,
            expectedGeneration: 0,
            sequence: 1
        )
        let exactThreadResult = try await NativeChatThreadMemoryStorage(
            document: exactThreadDocument
        ).mutate(
            ownerID: owner,
            mutationID: exactThreadIntent.mutationID,
            mutation: .branch(intent: exactThreadIntent)
        )
        XCTAssertEqual(exactThreadResult.document.threads.count, 256)

        let fullThreadDocument = try NativeChatLibraryDocument(
            ownerID: owner,
            threads: [source] + (2...256).map {
                try makeSizedBranchSource(ordinal: UInt64($0), messageCount: 0)
            }
        )
        let fullThreadIntent = try makeBranchIntent(
            source: source,
            targetIndex: 0,
            kind: .retry,
            submittedContent: source.messages[0].content,
            expectedGeneration: 0,
            sequence: 2
        )
        try await assertRejected(
            .branch(intent: fullThreadIntent),
            owner: owner,
            document: fullThreadDocument,
            memory: NativeChatThreadMemoryStorage(document: fullThreadDocument),
            error: .threadLimit,
            mutationID: fullThreadIntent.mutationID
        )


    }

    func testBranchReceiptAtFullWindowCompactsExactlyAndRemainsReplayable() async throws {
        let owner = LocalProfileID()
        let source = try makeSizedBranchSource(ordinal: 1, messageCount: 1)
        let receipts = try (1...NativeChatLibraryLimits.maximumMutationReceipts).map { index in
            try NativeChatMutationReceipt(
                mutationID: mutationID(UInt64(index)),
                kind: .createThread,
                threadID: branchUUID(namespace: 0xE0, value: UInt64(index)),
                resultingThreadRevision: 1,
                messageID: nil,
                payloadDigest: Data(repeating: UInt8(index % 251), count: 32),
                committedGeneration: UInt64(index)
            )
        }
        let document = try NativeChatLibraryDocument(
            ownerID: owner,
            generation: UInt64(receipts.count),
            mutationReceipts: receipts,
            threads: [source]
        )
        let intent = try makeBranchIntent(
            source: source,
            targetIndex: 0,
            kind: .retry,
            submittedContent: source.messages[0].content,
            expectedGeneration: document.generation,
            sequence: 257
        )
        let store = NativeChatThreadMemoryStorage(document: document)
        let committed = try await store.mutate(
            ownerID: owner,
            mutationID: intent.mutationID,
            mutation: .branch(intent: intent)
        )
        XCTAssertEqual(committed.document.mutationReceipts.count, 256)
        XCTAssertEqual(committed.document.mutationReceiptFloor, 1)
        XCTAssertEqual(committed.document.mutationReceipts.last?.kind, .branchThread)
        let replay = try await store.mutate(
            ownerID: owner,
            mutationID: intent.mutationID,
            mutation: .branch(intent: intent)
        )
        XCTAssertTrue(replay.replayed)
        XCTAssertEqual(replay.document, committed.document)
    }

    func testBehavioralThreadAndMessageLimitRefusalsLeaveCommittedStateExact() async throws {
        let owner = LocalProfileID(), store = NativeChatThreadMemoryStorage()
        var last: NativeChatStorageMutationResult?
        for sequence in 1...NativeChatLibraryLimits.maximumThreads {
            last = try await store.mutate(
                ownerID: owner, mutationID: try mutationID(UInt64(sequence)),
                mutation: .create(thread: try makeThread(title: "Thread \(sequence)"),
                                  expectedGeneration: last?.document.generation ?? 0)
            )
        }
        let full = try XCTUnwrap(last?.document)
        do {
            _ = try await store.mutate(
                ownerID: owner, mutationID: try mutationID(257),
                mutation: .create(thread: try makeThread(title: "Too many"), expectedGeneration: full.generation)
            )
            XCTFail("Thread limit was not enforced")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .threadLimit) }
        let threadReload = try await store.load(ownerID: owner)
        XCTAssertEqual(threadReload, full)

        let messageStore = NativeChatThreadMemoryStorage(), thread = try makeThread()
        var messageResult = try await messageStore.mutate(
            ownerID: owner, mutationID: try mutationID(1),
            mutation: .create(thread: thread, expectedGeneration: 0)
        )
        for index in 1...NativeChatLibraryLimits.maximumMessagesPerThread {
            let current = try XCTUnwrap(messageResult.document.threads.first)
            let message = try NativeChatMessageRecord(
                role: index.isMultiple(of: 2) ? .assistant : .user,
                content: "Message \(index)", createdAt: date(index)
            )
            messageResult = try await messageStore.mutate(
                ownerID: owner, mutationID: try mutationID(UInt64(index + 1)),
                mutation: .append(threadID: thread.id, expectedThreadRevision: current.revision,
                                  message: message, updatedAt: date(index),
                                  expectedGeneration: messageResult.document.generation)
            )
        }
        let messageFull = messageResult.document
        do {
            _ = try await messageStore.mutate(
                ownerID: owner, mutationID: try mutationID(102),
                mutation: .append(
                    threadID: thread.id,
                    expectedThreadRevision: try XCTUnwrap(messageFull.threads.first).revision,
                    message: try NativeChatMessageRecord(role: .user, content: "Too many", createdAt: date(101)),
                    updatedAt: date(101), expectedGeneration: messageFull.generation
                )
            )
            XCTFail("Message limit was not enforced")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, .messageLimit) }
        let messageReload = try await messageStore.load(ownerID: owner)
        XCTAssertEqual(messageReload, messageFull)
    }

    private func assertCompactedReplay(
        _ mutation: NativeChatStorageMutation,
        owner: LocalProfileID,
        threads: [NativeChatThreadRecord],
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let document = try NativeChatLibraryDocument(
            ownerID: owner,
            generation: 100,
            mutationReceiptFloor: 100,
            threads: threads
        )
        let result = try await NativeChatThreadMemoryStorage(document: document).mutate(
            ownerID: owner,
            mutationID: mutationID(1),
            mutation: mutation
        )
        XCTAssertTrue(result.replayed, file: file, line: line)
        XCTAssertEqual(result.document, document, file: file, line: line)
        XCTAssertEqual(result.receipt.digestSchemaVersion, .currentV3, file: file, line: line)
    }

    private func assertCompactedExpired(
        _ mutation: NativeChatStorageMutation,
        owner: LocalProfileID,
        threads: [NativeChatThreadRecord],
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let document = try NativeChatLibraryDocument(
            ownerID: owner,
            generation: 100,
            mutationReceiptFloor: 100,
            threads: threads
        )
        let store = NativeChatThreadMemoryStorage(document: document)
        do {
            _ = try await store.mutate(
                ownerID: owner,
                mutationID: mutationID(1),
                mutation: mutation
            )
            XCTFail("Compacted mutation accepted a non-equivalent result", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? NativeChatLibraryError, .expiredIdempotency, file: file, line: line)
        }
        let after = try await store.load(ownerID: owner)
        XCTAssertEqual(after, document, file: file, line: line)
    }

    private func makeThread(title: String = "New Chat") throws -> NativeChatThreadRecord {
        try NativeChatThreadRecord(id: UUID(), title: title, createdAt: date(0))
    }

    private func makeBranchSource(
        _ contents: [(NativeChatMessageRole, String)]
    ) throws -> NativeChatThreadRecord {
        let messages = try contents.enumerated().map { index, value in
            try NativeChatMessageRecord(
                id: branchUUID(namespace: 0x20, value: UInt64(index + 1)),
                role: value.0,
                content: value.1,
                createdAt: date(index + 1)
            )
        }
        return try NativeChatThreadRecord(
            id: branchUUID(namespace: 0x10, value: 1),
            revision: UInt64(messages.count + 1),
            title: "Source",
            titleIsUserDefined: true,
            createdAt: date(0),
            updatedAt: messages.last?.createdAt ?? date(0),
            messages: messages
        )
    }

    private func makeSizedBranchSource(
        ordinal: UInt64,
        messageCount: Int
    ) throws -> NativeChatThreadRecord {
        let messages = try (0..<messageCount).map { index in
            try NativeChatMessageRecord(
                id: UUID(uuidString: String(
                    format: "6%07llX-0000-0000-0000-%012llX",
                    ordinal,
                    UInt64(index + 1)
                ))!,
                role: index.isMultiple(of: 2) ? .user : .assistant,
                content: "message \(ordinal)-\(index)",
                createdAt: date(index + 1)
            )
        }
        return try NativeChatThreadRecord(
            id: UUID(uuidString: String(
                format: "5%07llX-0000-0000-0000-%012llX",
                ordinal,
                ordinal
            ))!,
            revision: UInt64(messageCount + 1),
            title: "Sized source \(ordinal)",
            titleIsUserDefined: true,
            createdAt: date(0),
            updatedAt: messages.last?.createdAt ?? date(0),
            messages: messages
        )
    }

    private func makeBranchIntent(
        source: NativeChatThreadRecord,
        targetIndex: Int,
        kind: NativeChatThreadLineageKind,
        submittedContent: String,
        expectedGeneration: UInt64,
        sequence: UInt64,
        baseMilliseconds: Int64 = 2_100_000_000_000,
        sourceRevision: UInt64? = nil,
        targetContent: String? = nil,
        submittedMessageID: UUID? = nil
    ) throws -> NativeChatBranchIntent {
        let target = source.messages[targetIndex]
        let clones = try source.messages[..<targetIndex].enumerated().map { index, message in
            try NativeChatBranchMessageClone(
                sourceMessageID: message.id,
                sourceRole: message.role,
                sourceContent: message.content,
                sourceCreatedAtMilliseconds: message.createdAtMilliseconds,
                clonedMessageID: branchUUID(namespace: 0xC0, value: sequence * 1_000 + UInt64(index)),
                clonedCreatedAtMilliseconds: baseMilliseconds + Int64(index)
            )
        }
        return try NativeChatBranchIntent(
            mutationID: mutationID(sequence),
            expectedGeneration: expectedGeneration,
            branchID: branchUUID(namespace: 0xB0, value: sequence),
            kind: kind,
            sourceThreadID: source.id,
            sourceThreadRevision: sourceRevision ?? source.revision,
            targetMessageID: target.id,
            targetMessageContent: targetContent ?? target.content,
            targetMessageCreatedAtMilliseconds: target.createdAtMilliseconds,
            clonedMessages: clones,
            submittedMessageID: submittedMessageID ?? branchUUID(namespace: 0xD0, value: sequence),
            submittedContent: submittedContent,
            branchCreatedAtMilliseconds: baseMilliseconds,
            submittedMessageCreatedAtMilliseconds: baseMilliseconds + Int64(clones.count)
        )
    }

    private func copiedBranchIntent(
        _ intent: NativeChatBranchIntent,
        mutationID: NativeChatMutationID? = nil,
        expectedGeneration: UInt64? = nil,
        branchID: UUID? = nil,
        kind: NativeChatThreadLineageKind? = nil,
        sourceThreadID: UUID? = nil,
        sourceThreadRevision: UInt64? = nil,
        targetMessageID: UUID? = nil,
        targetMessageContent: String? = nil,
        targetMessageCreatedAtMilliseconds: Int64? = nil,
        clonedMessages: [NativeChatBranchMessageClone]? = nil,
        submittedMessageID: UUID? = nil,
        submittedContent: String? = nil,
        branchCreatedAtMilliseconds: Int64? = nil,
        submittedMessageCreatedAtMilliseconds: Int64? = nil
    ) throws -> NativeChatBranchIntent {
        try NativeChatBranchIntent(
            mutationID: mutationID ?? intent.mutationID,
            expectedGeneration: expectedGeneration ?? intent.expectedGeneration,
            branchID: branchID ?? intent.branchID,
            kind: kind ?? intent.kind,
            sourceThreadID: sourceThreadID ?? intent.sourceThreadID,
            sourceThreadRevision: sourceThreadRevision ?? intent.sourceThreadRevision,
            targetMessageID: targetMessageID ?? intent.targetMessageID,
            targetMessageContent: targetMessageContent ?? intent.targetMessageContent,
            targetMessageCreatedAtMilliseconds: targetMessageCreatedAtMilliseconds
                ?? intent.targetMessageCreatedAtMilliseconds,
            clonedMessages: clonedMessages ?? intent.clonedMessages,
            submittedMessageID: submittedMessageID ?? intent.submittedMessageID,
            submittedContent: submittedContent ?? intent.submittedContent,
            branchCreatedAtMilliseconds: branchCreatedAtMilliseconds
                ?? intent.branchCreatedAtMilliseconds,
            submittedMessageCreatedAtMilliseconds: submittedMessageCreatedAtMilliseconds
                ?? intent.submittedMessageCreatedAtMilliseconds
        )
    }

    private func branchUUID(namespace: UInt8, value: UInt64) -> UUID {
        UUID(uuidString: String(
            format: "%02X000000-0000-0000-0000-%012llX",
            namespace,
            value
        ))!
    }

    private func mutationID(_ sequence: UInt64) throws -> NativeChatMutationID {
        try NativeChatMutationID(
            sequence: sequence,
            nonce: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012llu", sequence))!
        )
    }

    private func date(_ offset: Int) -> Date {
        Date(timeIntervalSince1970: 1_900_000_000 + Double(offset))
    }

    private func runningExecution(
        id: String,
        userMessageID: UUID,
        startedAt: Date
    ) throws -> NativeChatExecutionRecord {
        try NativeChatExecutionRecord(
            executionID: id,
            userMessageID: userMessageID,
            startedAtMilliseconds: NativeChatMessageRecord.milliseconds(startedAt),
            providerKind: "local",
            providerID: "test-provider",
            modelID: "test-model",
            status: .running
        )
    }

    private func assertRejected(
        _ mutation: NativeChatStorageMutation,
        owner: LocalProfileID,
        document: NativeChatLibraryDocument,
        memory: NativeChatThreadMemoryStorage,
        error expected: NativeChatLibraryError,
        mutationID suppliedMutationID: NativeChatMutationID? = nil
    ) async throws {
        let identity = try suppliedMutationID ?? mutationID(1)
        do {
            _ = try await memory.mutate(
                ownerID: owner, mutationID: identity, mutation: mutation
            )
            XCTFail("In-memory storage accepted a +1 limit mutation")
        } catch { XCTAssertEqual(error as? NativeChatLibraryError, expected) }
        let loadedMemory = try await memory.load(ownerID: owner)
        XCTAssertEqual(loadedMemory, document)

    }

}
