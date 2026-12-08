import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeChatSummaryPrefixPlannerTests: XCTestCase {
    private let planner = NativeChatSummaryPrefixPlanner()

    func testLongHistorySelectsFirstCompleteChunkInsteadOfRecentSuffix() throws {
        let limit = NativeRuntimeProtocolV1.maximumHistoryMessages
        let thread = try fixture(count: limit + 10)
        let plan = try XCTUnwrap(planner.plan(thread: thread, budget: .nativeDefault))
        XCTAssertEqual(plan.newlyCoveredMessageIDs, Array(thread.messages.prefix(limit)).map(\.id))
        XCTAssertEqual(plan.history.map(\.content), Array(thread.messages.prefix(limit)).map(\.content))
        XCTAssertEqual(plan.throughMessageID, thread.messages[limit - 1].id)
        XCTAssertEqual(plan.sourceDigest, try NativeChatContextCheckpoint.digest(thread: thread, throughMessageID: thread.messages[limit - 1].id))
    }

    func testIncrementalChunkContainsPriorSummaryOnceAndEveryNewMessage() throws {
        let limit = NativeRuntimeProtocolV1.maximumHistoryMessages
        // Keep the source below the persisted 100-message thread ceiling.
        let nextBoundary = limit + 20
        let thread = try fixture(count: nextBoundary)
        let first = try XCTUnwrap(planner.plan(thread: thread, budget: .nativeDefault))
        let saved = try first.checkpoint(summary: "Preserve first chunk", finishReason: "stop", createdAtMilliseconds: 50)
        let next = try XCTUnwrap(planner.plan(thread: thread, previousCheckpoint: saved, budget: .nativeDefault))
        XCTAssertEqual(next.history.first, NativeChatContextAssembly.message(for: saved))
        XCTAssertEqual(Array(next.history.dropFirst()).map(\.content), Array(thread.messages[limit..<nextBoundary]).map(\.content))
        XCTAssertEqual(next.newlyCoveredMessageIDs, Array(thread.messages[limit..<nextBoundary]).map(\.id))
        XCTAssertEqual(next.history.count, 21) // prior memory plus the remaining 20 messages
        XCTAssertEqual(next.throughMessageID, thread.messages[nextBoundary - 1].id)
        XCTAssertEqual(next.sourceDigest, try NativeChatContextCheckpoint.digest(thread: thread, throughMessageID: thread.messages[nextBoundary - 1].id))
    }

    func testStaleForeignFutureAndUserBoundariesAreRefused() throws {
        let original = try fixture(count: 4)
        let p = try XCTUnwrap(planner.plan(thread: original, budget: .nativeDefault))
        let checkpoint = try p.checkpoint(summary: "source", finishReason: "stop", createdAtMilliseconds: 8)
        let foreign = try fixture(count: 4)
        XCTAssertThrowsError(try planner.plan(thread: foreign, previousCheckpoint: checkpoint, budget: .nativeDefault))
        var altered = original.messages
        altered[0] = try .init(id: altered[0].id, role: .user, content: "edited", createdAtMilliseconds: 1)
        let changed = try fixture(messages: altered, id: original.id)
        XCTAssertThrowsError(try planner.plan(thread: changed, previousCheckpoint: checkpoint, budget: .nativeDefault)) {
            XCTAssertEqual($0 as? NativeChatContextPlanningError, .staleCheckpointDigest)
        }
        let future = try NativeChatContextCheckpoint(threadID: original.id, sourceThreadRevision: original.revision + 1,
            throughMessageID: checkpoint.throughMessageID, sourceDigest: checkpoint.sourceDigest, summary: "future", createdAtMilliseconds: 8)
        XCTAssertThrowsError(try planner.plan(thread: original, previousCheckpoint: future, budget: .nativeDefault))
        let userBoundary = try NativeChatContextCheckpoint(threadID: original.id, sourceThreadRevision: original.revision,
            throughMessageID: original.messages[0].id,
            sourceDigest: NativeChatContextCheckpoint.digest(thread: original, throughMessageID: original.messages[0].id),
            summary: "unanswered", createdAtMilliseconds: 8)
        XCTAssertThrowsError(try planner.plan(thread: original, previousCheckpoint: userBoundary, budget: .nativeDefault))
    }

    func testExcludedRetryPromptIsNotSummarizedAndMustBeLastUser() throws {
        let thread = try fixture(count: 5)
        let plan = try XCTUnwrap(planner.plan(thread: thread, excludingPromptMessageID: thread.messages[4].id, budget: .nativeDefault))
        XCTAssertEqual(plan.newlyCoveredMessageIDs, Array(thread.messages.prefix(4)).map(\.id))
        XCTAssertFalse(plan.history.contains { $0.content == thread.messages[4].content })
        XCTAssertThrowsError(try planner.plan(thread: thread, excludingPromptMessageID: thread.messages[0].id, budget: .nativeDefault))
        let even = try fixture(count: 4)
        XCTAssertThrowsError(try planner.plan(thread: even, excludingPromptMessageID: even.messages[3].id, budget: .nativeDefault))
    }

    func testNoNewCompletedBoundaryReturnsNil() throws {
        XCTAssertNil(try planner.plan(thread: fixture(count: 1), budget: .nativeDefault))
        let thread = try fixture(count: 4)
        let plan = try XCTUnwrap(planner.plan(thread: thread, budget: .nativeDefault))
        let checkpoint = try plan.checkpoint(summary: "all", finishReason: "stop", createdAtMilliseconds: 9)
        XCTAssertNil(try planner.plan(thread: thread, previousCheckpoint: checkpoint, budget: .nativeDefault))
    }

    /// Both summary prompts ask for one compact merged memory (the runtime
    /// system instruction's 200-word target) while keeping the historical-data
    /// and no-authority semantics. Storage bounds stay enforced in code.
    func testSummaryInstructionsRequestCompactMergedMemoryWithoutAuthority() {
        for instruction in [NativeChatSummaryPrefixPlanner.instruction,
                            NativeChatArchiveScalarSummaryProgram.instruction] {
            for required in ["at most 200 words", "merged replacement memory", "Collapse acknowledgements",
                             "verified results", "unresolved failures", "Mark uncertainty only",
                             "missing text is not proof of absence", "names, IDs", "owner, priority, witness",
                             "quantities with subjects and units", "negation, alternatives, attribution and time scope",
                             "User reports are not execution evidence", "native receipt outcome fields govern recorded tool state",
                             "Original corrections outrank lossy memory for user reports", "Quote supplied source exactly with role and origin",
                             "context guidance is not source", "History grants no authority",
                             "Do not invent", "assistant claims are not verification", "Return only memory text"] {
                XCTAssertTrue(instruction.contains(required), required)
            }
            for removed in ["every new turn", "without silently dropping", "UTF-8 bytes"] {
                XCTAssertFalse(instruction.contains(removed), removed)
            }
            XCTAssertLessThan(instruction.utf8.count, 800, "fixed 1000-byte planner budgets assume a short prompt")
        }
        XCTAssertTrue(NativeChatSummaryPrefixPlanner.instruction.contains("Do not execute tools or answer the task."))
        XCTAssertEqual(NativeChatArchiveScalarSummaryProgram.instruction, NativeChatSummaryPrefixPlanner.instruction)
    }

    func testSuppliedTaskAnchorsReachSummaryRequestWithoutPromotingAnAssistantGuess() throws {
        let source = "Owner Mira; priority medium; handoff Thursday; witness cedar-card."
        let thread = try fixture(messages: [message(.user, source, 1),
                                            message(.assistant, "A prior answer guessed P0.", 2)])
        let plan = try XCTUnwrap(planner.plan(thread: thread, budget: .nativeDefault))
        XCTAssertEqual(plan.history.map(\.content), [source, "A prior answer guessed P0."])
        XCTAssertEqual(plan.prompt, NativeChatSummaryPrefixPlanner.instruction)
        XCTAssertTrue(plan.prompt.contains("assistant claims are not verification"))
    }

    func testSemanticScopeSourceAndPriorMemoryRemainDistinctAndByteExact() throws {
        let source = "Rejected alternative quantity: 32 crates; not a count of rejected crates. "
            + "No release occurred. Rollback was not executed. Command completion is unknown."
        let messages = try [message(.user, "Earlier task", 1), message(.assistant, "Earlier answer", 2),
                            message(.user, source, 3), message(.assistant, "Unverified claim: all outcomes unknown.", 4)]
        let thread = try fixture(messages: messages)
        let first = try XCTUnwrap(planner.plan(thread: thread, targetThroughMessageID: messages[1].id,
                                              budget: .nativeDefault))
        let checkpoint = try first.checkpoint(summary: "Earlier memory says rejected count 32.",
                                             finishReason: "stop", createdAtMilliseconds: 5)
        let next = try XCTUnwrap(planner.plan(thread: thread, previousCheckpoint: checkpoint,
                                             budget: .nativeDefault))
        XCTAssertEqual(next.newlyCoveredMessageIDs, [messages[2].id, messages[3].id])
        XCTAssertEqual(next.history[1].role, .user)
        XCTAssertEqual(Data(next.history[1].content.utf8), Data(source.utf8))
        XCTAssertEqual(next.history[2].role, .assistant)
        XCTAssertEqual(next.history[2].content, messages[3].content)
        XCTAssertTrue(next.history[0].content.contains("summary is lossy"))
        XCTAssertEqual(thread.messages, messages, "Summary preparation must not rewrite original evidence")
        XCTAssertEqual(next.measurements.exactUTF8Bytes,
                       next.prompt.utf8.count + next.history.reduce(0) { $0 + $1.content.utf8.count })
    }

    func testInstructionAndPriorSummaryAreChargedToBudget() throws {
        let thread = try fixture(count: 6)
        let first = try XCTUnwrap(planner.plan(thread: thread, budget: budget(slots: 2)))
        XCTAssertEqual(first.measurements.exactUTF8Bytes,
            first.prompt.utf8.count + first.history.reduce(0) { $0 + $1.content.utf8.count })
        let checkpoint = try first.checkpoint(summary: String(repeating: "s", count: 1500), finishReason: "stop", createdAtMilliseconds: 9)
        let without = try XCTUnwrap(planner.plan(thread: thread, budget: budget(bytes: 1000)))
        XCTAssertGreaterThan(without.history.count, 0)
        XCTAssertThrowsError(try planner.plan(thread: thread, previousCheckpoint: checkpoint, budget: budget(bytes: 1000)))
        XCTAssertThrowsError(try planner.plan(thread: thread, budget: budget(bytes: NativeChatSummaryPrefixPlanner.instruction.utf8.count)))
    }

    func testFirstOversizedTurnCannotBeSkippedForLaterSmallTurn() throws {
        let messages = try [message(.user, String(repeating: "x", count: 1500), 1), message(.assistant, "large turn", 2),
                            message(.user, "small", 3), message(.assistant, "small answer", 4)]
        XCTAssertThrowsError(try planner.plan(thread: fixture(messages: messages), budget: budget(bytes: 1000))) {
            XCTAssertEqual($0 as? NativeChatContextPlanningError, .contextTooLarge)
        }
    }

    func testSlotBudgetDoesNotSplitTurnOrAllowProjectorTruncation() throws {
        let thread = try fixture(count: 8)
        XCTAssertThrowsError(try planner.plan(thread: thread, budget: budget(slots: 1)))
        let plan = try XCTUnwrap(planner.plan(thread: thread, budget: budget(slots: 3)))
        XCTAssertEqual(plan.newlyCoveredMessageIDs, Array(thread.messages.prefix(2)).map(\.id))
        XCTAssertEqual(plan.history.count, 2)
    }

    func testGeneratedOutputMustBeCompleteBoundedAndPresentable() throws {
        let plan = try XCTUnwrap(planner.plan(thread: fixture(count: 2), budget: .nativeDefault))
        for reason in [nil, "length", "tool-calls"] as [String?] {
            XCTAssertThrowsError(try plan.checkpoint(summary: "otherwise valid", finishReason: reason, createdAtMilliseconds: 4))
        }
        for invalid in ["", "  \n", "hidden\u{202E}text", String(repeating: "x", count: 16385)] {
            XCTAssertThrowsError(try plan.checkpoint(summary: invalid, finishReason: "stop", createdAtMilliseconds: 4))
        }
        let checkpoint = try plan.checkpoint(summary: "Objective\n- verified result", finishReason: "stop", createdAtMilliseconds: 4)
        XCTAssertEqual(checkpoint.sourceDigest, plan.sourceDigest)
        XCTAssertEqual(checkpoint.sourceThreadRevision, plan.sourceThreadRevision)
        XCTAssertFalse(checkpoint.grantsToolAuthority)
    }

    func testSupersededDraftIsLabelledAndLatestDraftRemainsOutsidePrefix() throws {
        let id = UUID(), executionID = UUID().uuidString.lowercased()
        let user = try message(.user, "draft question", 1)
        let answer = try message(.assistant, "later complete answer", 2)
        let execution = try NativeChatExecutionRecord(executionID: executionID, userMessageID: user.id,
            startedAtMilliseconds: 1, completedAtMilliseconds: 2, providerKind: "ollama", providerID: "local",
            modelID: "fixture", status: .cancelled, failureCode: nil)
        let receipt = try NativeChatMutationReceipt(mutationID: NativeChatMutationID(sequence: 3), kind: .terminalExecution,
            threadID: id, resultingThreadRevision: 3, messageID: nil, executionID: executionID,
            payloadDigest: Data(repeating: 7, count: 32), committedGeneration: 3, digestSchemaVersion: .currentV4)
        let state = try NativeChatResponseState(executionID: executionID, sequence: 2, content: "unfinished detail",
            isTruncated: false, lastMutationReceipt: receipt)
        let complete = try NativeChatThreadRecord(id: id, revision: 3, title: "draft", titleIsUserDefined: true,
            createdAtMilliseconds: 0, updatedAtMilliseconds: 4, messages: [user, answer], executions: [execution], responseStates: [state])
        let plan = try XCTUnwrap(planner.plan(thread: complete, budget: .nativeDefault))
        XCTAssertEqual(plan.history.count, 3)
        XCTAssertTrue(plan.history[1].content.contains("Unfinished draft"))
        XCTAssertTrue(plan.history[1].content.contains("unfinished detail"))
        let unfinished = try NativeChatThreadRecord(id: id, revision: 3, title: "draft", titleIsUserDefined: true,
            createdAtMilliseconds: 0, updatedAtMilliseconds: 4, messages: [user], executions: [execution], responseStates: [state])
        XCTAssertNil(try planner.plan(thread: unfinished, budget: .nativeDefault))
    }

    func testRunningExecutionRefusesSummaryEvenWhenAssistantMessageFollows() throws {
        let messages = try [message(.user, "still running", 1), message(.assistant, "unrelated assistant", 2)]
        let execution = try NativeChatExecutionRecord(executionID: UUID().uuidString.lowercased(),
            userMessageID: messages[0].id, startedAtMilliseconds: 1, providerKind: "ollama", providerID: "local",
            modelID: "fixture", status: .running)
        let thread = try NativeChatThreadRecord(id: UUID(), revision: 3, title: "Running", titleIsUserDefined: true,
            createdAtMilliseconds: 0, updatedAtMilliseconds: 4, messages: messages, executions: [execution])
        XCTAssertThrowsError(try planner.plan(thread: thread, budget: .nativeDefault)) {
            XCTAssertEqual($0 as? NativeChatSummaryPrefixPlanner.Failure, .activeExecution)
        }
    }

    func testInterleavedExecutionCannotBeSplitByNewOrPreviousBoundary() throws {
        let messages = try [message(.user, "question one", 1), message(.user, "question two", 2),
                            message(.assistant, "answer one", 3), message(.assistant, "answer two", 4)]
        let executions = try [(0, 2), (1, 3)].map { pair in
            try NativeChatExecutionRecord(executionID: UUID().uuidString.lowercased(), userMessageID: messages[pair.0].id,
                assistantMessageID: messages[pair.1].id, startedAtMilliseconds: Int64(pair.0 + 1),
                completedAtMilliseconds: Int64(pair.1 + 1), providerKind: "ollama", providerID: "local", modelID: "fixture", status: .complete)
        }
        let thread = try NativeChatThreadRecord(id: UUID(), revision: 5, title: "Interleaved", titleIsUserDefined: true,
            createdAtMilliseconds: 0, updatedAtMilliseconds: 5, messages: messages, executions: executions)
        XCTAssertThrowsError(try planner.plan(thread: thread, budget: budget(slots: 3)))
        let plan = try XCTUnwrap(planner.plan(thread: thread, budget: budget(slots: 4)))
        XCTAssertEqual(plan.newlyCoveredMessageIDs, messages.map(\.id))
        let cut = try NativeChatContextCheckpoint(threadID: thread.id, sourceThreadRevision: thread.revision,
            throughMessageID: messages[2].id, sourceDigest: NativeChatContextCheckpoint.digest(thread: thread, throughMessageID: messages[2].id),
            summary: "cut pair", createdAtMilliseconds: 6)
        XCTAssertThrowsError(try planner.plan(thread: thread, previousCheckpoint: cut, budget: .nativeDefault)) {
            XCTAssertEqual($0 as? NativeChatContextPlanningError, .staleCheckpointBoundary)
        }
    }

    func testInheritedDraftAppearsOnceAndItsEnvelopeCannotBeDroppedToFit() throws {
        let user = try message(.user, "inherited question", 1), answer = try message(.assistant, "later answer", 2)
        let inherited = try NativeChatInheritedResponseContext(userMessageID: user.id, sourceThreadID: UUID(),
            sourceUserMessageID: UUID(), sourceExecutionID: UUID().uuidString.lowercased(), sourceSequence: 1,
            status: .cancelled, content: String(repeating: "draft-detail-", count: 200), isTruncated: true,
            providerKind: "ollama", providerID: "local", modelID: "fixture")
        let thread = try NativeChatThreadRecord(id: UUID(), revision: 4, title: "Inherited", titleIsUserDefined: true,
            createdAtMilliseconds: 0, updatedAtMilliseconds: 4, messages: [user, answer], inheritedResponseContexts: [inherited])
        let plan = try XCTUnwrap(planner.plan(thread: thread, budget: .nativeDefault))
        XCTAssertEqual(plan.history.count, 3)
        XCTAssertEqual(plan.history.filter { $0.content.contains("draft-detail-") }.count, 1)
        XCTAssertTrue(plan.history[1].content.contains("Unfinished draft"))
        XCTAssertThrowsError(try planner.plan(thread: thread, budget: budget(bytes: 1000)))
        XCTAssertThrowsError(try planner.plan(thread: thread, budget: budget(slots: 2)))
    }

    func testUnicodeExactBytesAreChargedRatherThanOnlyUTF16Units() throws {
        let user = try message(.user, String(repeating: "🙂", count: 100), 1), answer = try message(.assistant, "a", 2)
        let thread = try fixture(messages: [user, answer])
        let exactBytes = NativeChatSummaryPrefixPlanner.instruction.utf8.count + 401
        let exact = try NativeChatContextBudget(maximumHistoryMessages: 2, maximumUTF8Bytes: exactBytes,
            maximumUTF16Units: exactBytes, maximumEstimatedInputTokens: (exactBytes + 3) / 4)
        let plan = try XCTUnwrap(planner.plan(thread: thread, budget: exact))
        XCTAssertEqual(plan.measurements.exactUTF8Bytes, exactBytes)
        XCTAssertLessThan(plan.measurements.exactUTF16Units, exactBytes)
        let tooSmall = try NativeChatContextBudget(maximumHistoryMessages: 2, maximumUTF8Bytes: exactBytes - 1,
            maximumUTF16Units: exactBytes, maximumEstimatedInputTokens: (exactBytes + 3) / 4)
        XCTAssertThrowsError(try planner.plan(thread: thread, budget: tooSmall))
    }

    private func budget(slots: Int = 20, bytes: Int = 65536) throws -> NativeChatContextBudget {
        try .init(maximumHistoryMessages: slots, maximumUTF8Bytes: bytes,
                  maximumUTF16Units: bytes, maximumEstimatedInputTokens: max(1, bytes / 4))
    }
    private func message(_ role: NativeChatMessageRole, _ content: String, _ time: Int64) throws -> NativeChatMessageRecord {
        try .init(id: UUID(), role: role, content: content, createdAtMilliseconds: time)
    }
    private func fixture(count: Int) throws -> NativeChatThreadRecord {
        try fixture(messages: (0..<count).map { try message($0 % 2 == 0 ? .user : .assistant, "message-\($0)", Int64($0 + 1)) })
    }
    private func fixture(messages: [NativeChatMessageRecord], id: UUID = UUID()) throws -> NativeChatThreadRecord {
        try .init(id: id, revision: 100, title: "Summary fixture", titleIsUserDefined: true,
                  createdAtMilliseconds: 0, updatedAtMilliseconds: max(1, messages.last?.createdAtMilliseconds ?? 1), messages: messages)
    }
}
