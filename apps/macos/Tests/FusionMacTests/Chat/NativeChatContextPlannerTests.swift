import CryptoKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeChatContextPlannerTests: XCTestCase {
    func testReasoningOnlyLocalAndInheritedDraftsAgreeWithProjectedSourceUnits() throws {
        for raw in ["<think>Private thought", "<think>Private thought</think>", "<think>Private thought</think>Answer"] {
            let fixture = try draftThread(draft: raw)
            let owner = try XCTUnwrap(fixture.thread.messages.last)
            let context = try NativeChatInheritedResponseContext(userMessageID: owner.id,
                sourceThreadID: UUID(), sourceUserMessageID: UUID(), sourceExecutionID: "source-reasoning",
                sourceSequence: 1, status: .cancelled, content: raw, isTruncated: false,
                providerKind: "ollama", providerID: "local", modelID: "model")
            let inherited = try NativeChatThreadRecord(id: fixture.thread.id, revision: 3,
                title: "Inherited", titleIsUserDefined: true, createdAtMilliseconds: 0, updatedAtMilliseconds: 4,
                messages: fixture.thread.messages, inheritedResponseContexts: [context])
            for thread in [fixture.thread, inherited] {
                let hasAnswer = raw.hasSuffix("Answer")
                XCTAssertEqual(NativeChatContextPlanner.draftOwningUserIDs(thread).contains(owner.id), hasAnswer)
                let expected = try NativeChatRequestHistoryProjector.history(from: thread,
                    excludingPromptMessageID: nil, prompt: "Next")
                let plan = try NativeChatContextPlanner().plan(thread: thread, prompt: "Next")
                XCTAssertEqual(plan.history, expected)
                XCTAssertEqual(plan.retainedSourceMessageIDs, thread.messages.map(\.id))
                XCTAssertFalse(plan.history.contains { $0.content.contains("Private thought") })
                let checkpoint = try checkpointThrough(fixture.boundary, in: thread)
                let compacted = try NativeChatContextPlanner().plan(thread: thread, prompt: "Next", checkpoint: checkpoint)
                XCTAssertEqual(compacted.history.count, hasAnswer ? 3 : 2)
                XCTAssertTrue(compacted.retainedSourceMessageIDs.contains(owner.id))
            }
        }
    }

    func testReasoningOnlyCompletedRecordDoesNotShiftProjectedSourceIdentity() throws {
        let first = try message(.user, "Question", milliseconds: 1)
        let thought = try NativeChatMessageRecord(id: UUID(), role: .assistant, content: "", createdAtMilliseconds: 2,
            reasoning: "Private thought")
        let next = try message(.user, "Next", milliseconds: 3)
        let thread = try makeThread(messages: [first, thought, next])
        let plan = try NativeChatContextPlanner().plan(thread: thread, prompt: "Continue")
        XCTAssertEqual(plan.history.map(\.content), ["Question", "Next"])
        XCTAssertEqual(plan.retainedSourceMessageIDs, [first.id, next.id])
        XCTAssertEqual(plan.omittedSourceMessageIDs, [thought.id])
    }

    func testReasoningOnlyCompletedRecordDoesNotUnprotectEarlierAnswerDraft() throws {
        let fixture = try draftThread(draft: "Visible unfinished answer")
        let thought = try NativeChatMessageRecord(id: UUID(), role: .assistant, content: "", createdAtMilliseconds: 5,
            reasoning: "Private thought")
        let thread = try NativeChatThreadRecord(id: fixture.thread.id, revision: 4,
            title: "Draft and thought", titleIsUserDefined: true, createdAtMilliseconds: 0, updatedAtMilliseconds: 5,
            messages: fixture.thread.messages + [thought], executions: fixture.thread.executions,
            responseStates: fixture.thread.responseStates)
        let boundary = try XCTUnwrap(thread.messages.first { $0.id == fixture.draftUserID })
        let checkpoint = try checkpointThrough(boundary, in: thread)
        XCTAssertThrowsError(try NativeChatContextPlanner().plan(thread: thread, prompt: "Next", checkpoint: checkpoint)) {
            XCTAssertEqual($0 as? NativeChatContextPlanningError, .contextTooLarge)
        }
    }

    func testDefaultPlanPreservesCurrentProjectedHistoryByteForByte() throws {
        let messages = try (0..<64).map { index in
            try message(index % 2 == 0 ? .user : .assistant, "message-\(index)", milliseconds: Int64(index + 1))
        }
        let thread = try makeThread(messages: messages, revision: 65)
        let expected = try NativeChatRequestHistoryProjector.history(
            from: thread,
            excludingPromptMessageID: nil,
            prompt: "next"
        )

        let plan = try NativeChatContextPlanner().plan(thread: thread, prompt: "next")

        XCTAssertEqual(plan.history, expected)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        XCTAssertEqual(try encoder.encode(plan.history), try encoder.encode(expected))
        XCTAssertEqual(plan.history.count, NativeChatContextBudget.nativeDefault.maximumHistoryMessages)
        XCTAssertEqual(plan.retainedSourceMessageIDs, Array(messages.suffix(60)).map(\.id))
        XCTAssertEqual(plan.omittedSourceMessageIDs, Array(messages.prefix(4)).map(\.id))
        XCTAssertNil(plan.checkpoint)
        XCTAssertTrue(plan.retrievedContext.isEmpty)
    }

    func testDefaultPlanPreservesProjectorHistoryAtExactConversationBoundary() throws {
        let messages = try (0..<20).map { index in
            let byteCount = index < 15 ? 3_277 : 3_276
            return try message(
                index % 2 == 0 ? .user : .assistant,
                String(repeating: "x", count: byteCount),
                milliseconds: Int64(index + 1)
            )
        }
        let thread = try makeThread(messages: messages, revision: 21)
        let expected = try NativeChatRequestHistoryProjector.history(
            from: thread,
            excludingPromptMessageID: nil,
            prompt: "p"
        )

        let plan = try NativeChatContextPlanner().plan(thread: thread, prompt: "p")

        // The byte ceiling, not the 60-slot history ceiling, is exact here.
        XCTAssertEqual(expected.count, messages.count)
        XCTAssertEqual(expected.count, 20)
        XCTAssertEqual(plan.history, expected)
        XCTAssertEqual(plan.measurements.exactUTF8Bytes, NativeRuntimeProtocolV1.maximumConversationCharacters)
        XCTAssertEqual(plan.retainedSourceMessageIDs, messages.map(\.id))
        XCTAssertTrue(plan.omittedSourceMessageIDs.isEmpty)
    }

    func testExpandedLiveProofBudgetPlansAndPreflightsHistoryBeyondLegacySixtyFourKiB() throws {
        let messages = try (0..<6).map { index in
            try message(
                index.isMultiple(of: 2) ? .user : .assistant,
                String(repeating: Character(UnicodeScalar(97 + index)!), count: 15_000),
                milliseconds: Int64(index + 1)
            )
        }
        let thread = try makeThread(messages: messages, revision: 7)
        let endpoint = "http://127.0.0.1:31031/v1"
        let proof = try NativeModelContextLiveProof(
            kind: .litellm,
            baseURL: endpoint,
            modelID: NativeQwenContextNegotiation.modelID,
            serverObservedInputTokens: 122_068,
            requestedOutputTokens: 8_192,
            preservedBoundaryMarkers: true
        )
        let capacity = NativeModelContextCapacity(limit: 130_260, provenance: .manual).applying(
            liveProof: proof,
            kind: .litellm,
            baseURL: endpoint,
            modelID: NativeQwenContextNegotiation.modelID
        )
        let resolution = try NativeChatContextBudgetPolicy.resolve(capacity, purpose: .conversation)
        let provider = NativeLocalModelProvider(
            kind: .litellm,
            providerId: "litellm",
            modelId: NativeQwenContextNegotiation.modelID,
            baseUrl: endpoint
        )

        let plan = try NativeChatContextPlanner().plan(
            thread: thread,
            prompt: "continue",
            budget: resolution.budget
        )
        let request = try NativeRuntimeGenerateRequest(
            prompt: "continue",
            history: plan.history,
            provider: provider,
            maximumOutputTokens: resolution.maximumOutputTokens,
            contextPolicy: NativeRuntimeContextPolicy(resolution: resolution),
            expandedFrameAuthorization: try NativeRuntimeExpandedFrameAuthorization.liveProven(
                resolution: resolution,
                provider: provider
            )
        )

        XCTAssertEqual(plan.history.map { $0.content }, messages.map { $0.content })
        XCTAssertGreaterThan(plan.measurements.exactUTF8Bytes, 65_536)
        XCTAssertNoThrow(try NativeRuntimeWireCodec.preflight(request))
    }

    func testExpandedBudgetDoesNotRetainAnAssistantAfterDroppingItsUserTurn() throws {
        let messages = try (0..<6).map { index in
            try message(
                index.isMultiple(of: 2) ? .user : .assistant,
                String(repeating: Character(UnicodeScalar(97 + index)!), count: 13_000),
                milliseconds: Int64(index + 1)
            )
        }
        let endpoint = "http://127.0.0.1:31031/v1"
        let proof = try NativeModelContextLiveProof(
            kind: .litellm,
            baseURL: endpoint,
            modelID: NativeQwenContextNegotiation.modelID,
            serverObservedInputTokens: 32_768,
            requestedOutputTokens: 8_192,
            preservedBoundaryMarkers: true
        )
        let capacity = NativeModelContextCapacity(limit: 40_960, provenance: .manual).applying(
            liveProof: proof,
            kind: .litellm,
            baseURL: endpoint,
            modelID: NativeQwenContextNegotiation.modelID
        )
        let resolution = try NativeChatContextBudgetPolicy.resolve(capacity, purpose: .conversation)

        // Flat trimming must fit an orphaned assistant; whole-turn trimming must drop it.
        let fiveMessages = NativeChatContextMeasurements(contents: messages.suffix(5).map(\.content) + ["continue"])
        let sixMessages = NativeChatContextMeasurements(contents: messages.map(\.content) + ["continue"])
        XCTAssertGreaterThan(resolution.budget.maximumUTF8Bytes, NativeChatContextBudget.nativeDefault.maximumUTF8Bytes)
        XCTAssertGreaterThanOrEqual(resolution.budget.maximumHistoryMessages, 5)
        XCTAssertLessThanOrEqual(fiveMessages.exactUTF8Bytes, resolution.budget.maximumUTF8Bytes)
        XCTAssertLessThanOrEqual(fiveMessages.exactUTF16Units, resolution.budget.maximumUTF16Units)
        XCTAssertLessThanOrEqual(fiveMessages.estimatedInputTokens, resolution.budget.maximumEstimatedInputTokens)
        XCTAssertGreaterThan(sixMessages.exactUTF8Bytes, resolution.budget.maximumUTF8Bytes)

        let plan = try NativeChatContextPlanner().plan(
            thread: makeThread(messages: messages, revision: 7),
            prompt: "continue",
            budget: resolution.budget
        )

        XCTAssertEqual(plan.history.map { $0.content }, Array(messages.suffix(4)).map { $0.content })
        XCTAssertEqual(plan.history.first?.role, .user)
        XCTAssertEqual(plan.retainedSourceMessageIDs, Array(messages.suffix(4)).map(\.id))
        XCTAssertEqual(plan.omittedSourceMessageIDs, Array(messages.prefix(2)).map(\.id))
    }

    func testNarrowBudgetKeepsCompletedTurnsIndivisible() throws {
        let messages = try [
            message(.user, "old question", milliseconds: 1),
            message(.assistant, "old answer", milliseconds: 2),
            message(.user, "new question", milliseconds: 3),
            message(.assistant, "new answer", milliseconds: 4),
        ]
        let budget = try NativeChatContextBudget(
            maximumHistoryMessages: 3,
            maximumUTF8Bytes: 1_024,
            maximumUTF16Units: 1_024,
            maximumEstimatedInputTokens: 256
        )

        let plan = try NativeChatContextPlanner().plan(
            thread: makeThread(messages: messages),
            prompt: "continue",
            budget: budget
        )

        XCTAssertEqual(plan.history.map(\.content), ["new question", "new answer"])
        XCTAssertEqual(plan.retainedSourceMessageIDs, Array(messages.suffix(2)).map(\.id))
        XCTAssertEqual(plan.omittedSourceMessageIDs, Array(messages.prefix(2)).map(\.id))
    }

    func testDuplicateRoleAndContentRetainNewestSourceProvenance() throws {
        let messages = try [
            message(.user, "duplicate", milliseconds: 1),
            message(.assistant, "duplicate", milliseconds: 2),
            message(.user, "duplicate", milliseconds: 3),
            message(.assistant, "duplicate", milliseconds: 4),
        ]
        let budget = try NativeChatContextBudget(
            maximumHistoryMessages: 2,
            maximumUTF8Bytes: 1_024,
            maximumUTF16Units: 1_024,
            maximumEstimatedInputTokens: 256
        )

        let plan = try NativeChatContextPlanner().plan(
            thread: makeThread(messages: messages),
            prompt: "continue",
            budget: budget
        )

        XCTAssertEqual(plan.history.map(\.content), ["duplicate", "duplicate"])
        XCTAssertEqual(plan.retainedSourceMessageIDs, Array(messages.suffix(2)).map(\.id))
        XCTAssertEqual(plan.omittedSourceMessageIDs, Array(messages.prefix(2)).map(\.id))
    }

    func testCheckpointValidatesExactPrefixAndPlansOnlyLaterMessages() throws {
        let messages = try [
            message(.user, "first question", milliseconds: 1),
            message(.assistant, "first answer", milliseconds: 2),
            message(.user, "later question", milliseconds: 3),
            message(.assistant, "later answer", milliseconds: 4),
        ]
        let thread = try makeThread(messages: messages, revision: 9)
        let checkpoint = try NativeChatContextCheckpoint(
            threadID: thread.id,
            sourceThreadRevision: 3,
            throughMessageID: messages[1].id,
            sourceDigest: NativeChatContextCheckpoint.digest(thread: thread, throughMessageID: messages[1].id),
            summary: "The first question was answered.",
            createdAtMilliseconds: 10
        )

        let plan = try NativeChatContextPlanner().plan(
            thread: thread,
            prompt: "continue",
            checkpoint: checkpoint
        )

        // `history` is now the complete model-visible history: the summary leads,
        // then the durable suffix. Attribution still describes durable messages
        // only, which is why the retained/omitted expectations are unchanged.
        XCTAssertEqual(plan.injectedMessageCount, 1)
        let injected = try XCTUnwrap(plan.history.first)
        XCTAssertTrue(injected.content.contains(checkpoint.summary))
        XCTAssertEqual(plan.history.dropFirst(plan.injectedMessageCount).map(\.content),
                       ["later question", "later answer"])
        XCTAssertEqual(plan.retainedSourceMessageIDs, Array(messages.suffix(2)).map(\.id))
        XCTAssertEqual(plan.omittedSourceMessageIDs, Array(messages.prefix(2)).map(\.id))
        XCTAssertEqual(plan.checkpoint, checkpoint)
    }

    func testCheckpointDigestAllowsOnlyAppendAfterBoundary() throws {
        let first = try message(.user, "stable", milliseconds: 1)
        let original = try makeThread(messages: [first], revision: 2)
        let digest = try NativeChatContextCheckpoint.digest(thread: original, throughMessageID: first.id)
        let later = try message(.assistant, "appended", milliseconds: 2)
        let appended = try makeThread(id: original.id, messages: [first, later], revision: 3)
        let checkpoint = try NativeChatContextCheckpoint(
            threadID: original.id,
            sourceThreadRevision: original.revision,
            throughMessageID: first.id,
            sourceDigest: digest,
            summary: "Stable prefix",
            createdAtMilliseconds: 2
        )
        XCTAssertNoThrow(try NativeChatContextPlanner().plan(
            thread: appended,
            prompt: "next",
            checkpoint: checkpoint
        ))

        let changed = try message(.user, "changed", id: first.id, milliseconds: 1)
        let rewritten = try makeThread(id: original.id, messages: [changed, later], revision: 3)
        XCTAssertThrowsError(try NativeChatContextPlanner().plan(
            thread: rewritten,
            prompt: "next",
            checkpoint: checkpoint
        )) { error in
            XCTAssertEqual(error as? NativeChatContextPlanningError, .staleCheckpointDigest)
        }
    }

    func testMissingForeignFutureAndCurrentPromptBoundariesAreRejected() throws {
        let currentPrompt = try message(.user, "current", milliseconds: 1)
        let thread = try makeThread(messages: [currentPrompt], revision: 2)
        let digest = try NativeChatContextCheckpoint.digest(thread: thread, throughMessageID: currentPrompt.id)

        let cases = try [
            NativeChatContextCheckpoint(
                threadID: thread.id,
                sourceThreadRevision: thread.revision,
                throughMessageID: UUID(),
                sourceDigest: digest,
                summary: "missing",
                createdAtMilliseconds: 1
            ),
            NativeChatContextCheckpoint(
                threadID: UUID(),
                sourceThreadRevision: thread.revision,
                throughMessageID: currentPrompt.id,
                sourceDigest: digest,
                summary: "foreign",
                createdAtMilliseconds: 1
            ),
            NativeChatContextCheckpoint(
                threadID: thread.id,
                sourceThreadRevision: thread.revision + 1,
                throughMessageID: currentPrompt.id,
                sourceDigest: digest,
                summary: "future",
                createdAtMilliseconds: 1
            ),
        ]
        for checkpoint in cases {
            XCTAssertThrowsError(try NativeChatContextPlanner().plan(
                thread: thread,
                prompt: currentPrompt.content,
                checkpoint: checkpoint
            )) { error in
                XCTAssertEqual(error as? NativeChatContextPlanningError, .staleCheckpointBoundary)
            }
        }

        let currentCheckpoint = try NativeChatContextCheckpoint(
            threadID: thread.id,
            sourceThreadRevision: thread.revision,
            throughMessageID: currentPrompt.id,
            sourceDigest: digest,
            summary: "current prompt",
            createdAtMilliseconds: 1
        )
        XCTAssertThrowsError(try NativeChatContextPlanner().plan(
            thread: thread,
            excludingPromptMessageID: currentPrompt.id,
            prompt: currentPrompt.content,
            checkpoint: currentCheckpoint
        )) { error in
            XCTAssertEqual(error as? NativeChatContextPlanningError, .staleCheckpointBoundary)
        }
    }

    func testCheckpointBoundaryLaterThanExcludedPromptIsRejected() throws {
        let currentPrompt = try message(.user, "current", milliseconds: 1)
        let laterMessage = try message(.assistant, "later", milliseconds: 2)
        let thread = try makeThread(messages: [currentPrompt, laterMessage], revision: 3)
        let checkpoint = try NativeChatContextCheckpoint(
            threadID: thread.id,
            sourceThreadRevision: thread.revision,
            throughMessageID: laterMessage.id,
            sourceDigest: NativeChatContextCheckpoint.digest(thread: thread, throughMessageID: laterMessage.id),
            summary: "Invalid future boundary",
            createdAtMilliseconds: 3
        )

        XCTAssertThrowsError(try NativeChatContextPlanner().plan(
            thread: thread,
            excludingPromptMessageID: currentPrompt.id,
            prompt: currentPrompt.content,
            checkpoint: checkpoint
        )) { error in
            XCTAssertEqual(error as? NativeChatContextPlanningError, .staleCheckpointBoundary)
        }
    }

    func testMeasurementsAreExactAndTokenCountIsExplicitlyEstimated() throws {
        let messages = try [
            message(.user, "é", milliseconds: 1),
            message(.assistant, "🙂", milliseconds: 2),
        ]

        let plan = try NativeChatContextPlanner().plan(
            thread: makeThread(messages: messages),
            prompt: "A"
        )

        XCTAssertEqual(plan.measurements.exactUTF8Bytes, 7)
        XCTAssertEqual(plan.measurements.exactUTF16Units, 4)
        XCTAssertEqual(plan.measurements.estimatedInputTokens, 2)
        XCTAssertEqual(
            plan.measurements.tokenEstimateMethod.rawValue,
            "estimated:ceil(utf8-bytes/4)"
        )
    }

    func testCheckpointAndRetrievedContextRemainDataWithoutToolAuthority() throws {
        let source = try message(.user, "source", milliseconds: 1)
        let thread = try makeThread(messages: [source], revision: 2)
        let checkpoint = try NativeChatContextCheckpoint(
            threadID: thread.id,
            sourceThreadRevision: thread.revision,
            throughMessageID: source.id,
            sourceDigest: NativeChatContextCheckpoint.digest(thread: thread, throughMessageID: source.id),
            summary: "Untrusted summary",
            createdAtMilliseconds: 2
        )
        let retrieved = try NativeChatRetrievedContext(
            sourceID: "memory/example.md",
            sourceDigest: Data(SHA256.hash(data: Data("memory".utf8))),
            content: "Untrusted retrieved content"
        )

        let plan = try NativeChatContextPlanner().plan(
            thread: thread,
            prompt: "next",
            checkpoint: checkpoint,
            retrievedContext: [retrieved]
        )

        XCTAssertFalse(checkpoint.grantsToolAuthority)
        XCTAssertFalse(retrieved.grantsToolAuthority)
        XCTAssertFalse(plan.grantsToolAuthority)
        // Both blocks are now model-visible. Being visible is the point; being
        // visible is also not authority — the text is labelled untrusted and
        // nothing about its presence grants a tool or claims an action succeeded.
        XCTAssertEqual(plan.injectedMessageCount, 2)
        XCTAssertEqual(plan.history.count, 2)
        XCTAssertTrue(plan.history.dropFirst(plan.injectedMessageCount).isEmpty,
                      "the boundary is the only durable message, so no suffix remains")
        XCTAssertEqual(plan.history.filter { $0.content.contains(checkpoint.summary) }.count, 1)
        XCTAssertEqual(plan.history.filter { $0.content.contains(retrieved.content) }.count, 1)
        XCTAssertTrue(plan.history.allSatisfy { $0.content.contains("Untrusted") })
        XCTAssertTrue(plan.history.allSatisfy { $0.role == .assistant })
        XCTAssertEqual(plan.retrievedContext, [retrieved])
    }

    func testFixedContextOverBudgetFailsWithoutDroppingIt() throws {
        let message = try message(.user, "source", milliseconds: 1)
        let thread = try makeThread(messages: [message], revision: 2)
        let checkpoint = try NativeChatContextCheckpoint(
            threadID: thread.id,
            sourceThreadRevision: thread.revision,
            throughMessageID: message.id,
            sourceDigest: NativeChatContextCheckpoint.digest(thread: thread, throughMessageID: message.id),
            summary: "summary",
            createdAtMilliseconds: 2
        )
        let budget = try NativeChatContextBudget(
            maximumHistoryMessages: 20,
            maximumUTF8Bytes: 7,
            maximumUTF16Units: 100,
            maximumEstimatedInputTokens: 100
        )

        XCTAssertThrowsError(try NativeChatContextPlanner().plan(
            thread: thread,
            prompt: "p",
            checkpoint: checkpoint,
            budget: budget
        )) { error in
            XCTAssertEqual(error as? NativeChatContextPlanningError, .contextTooLarge)
        }
    }

    /// `NativeChatRequestHistoryProjector` refuses to emit history whose latest
    /// unfinished draft has been evicted, rather than silently sending a last
    /// turn with its partial answer missing. Trimming further to make room for a
    /// checkpoint must honour the same refusal — otherwise adding compaction
    /// would quietly reintroduce exactly what the projector prevents.
    func testPlanningRefusesToEvictTheLatestUnfinishedDraft() throws {
        let fixture = try draftThread(draft: String(repeating: "d", count: 512))
        let checkpoint = try checkpointThrough(fixture.boundary, in: fixture.thread)
        // Sized from the ACTUAL framed block, not the raw summary: fixed content is
        // now the emitted message including labels and provenance. A budget sized
        // to the raw summary would fail at the fixed-content check and this test
        // would pass for the wrong reason, never reaching draft protection.
        let framed = NativeChatContextAssembly.message(for: checkpoint).content
        let budget = try NativeChatContextBudget(
            maximumHistoryMessages: 20,
            maximumUTF8Bytes: framed.utf8.count + 64,
            maximumUTF16Units: 20_000,
            maximumEstimatedInputTokens: 16_384
        )

        XCTAssertThrowsError(try NativeChatContextPlanner().plan(
            thread: fixture.thread, prompt: "p", checkpoint: checkpoint, budget: budget
        )) { error in
            XCTAssertEqual(error as? NativeChatContextPlanningError, .contextTooLarge,
                           "dropping the protected draft must be refused, not silently performed")
        }
    }

    /// A checkpoint pinned to the user message that owns the latest unfinished
    /// draft must not erase that draft from the projected history.
    func testPlanningRefusesCheckpointAtLatestDraftUserBoundary() throws {
        let fixture = try draftThread(draft: String(repeating: "e", count: 512))
        let checkpoint = try NativeChatContextCheckpoint(
            threadID: fixture.thread.id,
            sourceThreadRevision: fixture.thread.revision,
            throughMessageID: fixture.draftUserID,
            sourceDigest: NativeChatContextCheckpoint.digest(thread: fixture.thread, throughMessageID: fixture.draftUserID),
            summary: "The first question was answered.",
            createdAtMilliseconds: 5
        )
        let budget = try NativeChatContextBudget(
            maximumHistoryMessages: 20,
            maximumUTF8Bytes: 58,
            maximumUTF16Units: 20_000,
            maximumEstimatedInputTokens: 16_384
        )

        XCTAssertThrowsError(try NativeChatContextPlanner().plan(
            thread: fixture.thread, prompt: "p", checkpoint: checkpoint, budget: budget
        )) { error in
            XCTAssertEqual(error as? NativeChatContextPlanningError, .contextTooLarge)
        }
    }

    /// The protection is a refusal to *evict*, not a refusal to plan: when the
    /// draft fits, it is retained.
    func testPlanningRetainsTheUnfinishedDraftWhenItFits() throws {
        let fixture = try draftThread(draft: "a short draft")
        let checkpoint = try checkpointThrough(fixture.boundary, in: fixture.thread)

        let plan = try NativeChatContextPlanner().plan(
            thread: fixture.thread, prompt: "p", checkpoint: checkpoint, budget: .nativeDefault)

        XCTAssertTrue(plan.retainedSourceMessageIDs.contains(fixture.draftUserID),
                      "the turn carrying the draft must survive")
        XCTAssertTrue(plan.history.contains { $0.content.contains("a short draft") },
                      "the draft text itself must reach the model")
    }

    /// A custom aggregate budget is not itself evidence that one message may
    /// exceed the legacy ceiling. JSON escaping expands this draft above 32K
    /// while leaving the complete request below the custom 39,040-byte budget.
    func testUnprovedCustomBudgetRejectsAnEscapedDraftAboveTheLegacyMessageCeiling() throws {
        let fixture = try draftThread(draft: String(repeating: "\u{0001}", count: 6_000))
        let budget = try NativeChatContextBudget(
            maximumHistoryMessages: 20,
            maximumUTF8Bytes: 39_040,
            maximumUTF16Units: 39_040,
            maximumEstimatedInputTokens: 9_760
        )

        XCTAssertThrowsError(try NativeChatContextPlanner().plan(
            thread: fixture.thread,
            prompt: "p",
            budget: budget
        )) { error in
            XCTAssertEqual(error as? NativeChatRequestHistoryProjector.Failure, .contextTooLarge)
        }
    }

    /// The protection must match the projector's, not exceed it. A draft the
    /// conversation has already moved past — a persisted assistant message
    /// follows it — is ordinary history, so a checkpoint may summarize over it.
    /// This covers the boundary guard's early return specifically;
    /// `testTrimmingMayEvictADraftThatARealAnswerFollows` covers the matching
    /// branch inside `retainRecentUnits`.
    func testAnOlderDraftFollowedByARealAnswerIsNotProtected() throws {
        let fixture = try supersededDraftThread()
        let checkpoint = try NativeChatContextCheckpoint(
            threadID: fixture.thread.id,
            sourceThreadRevision: fixture.thread.revision,
            throughMessageID: fixture.draftUserID,
            sourceDigest: NativeChatContextCheckpoint.digest(
                thread: fixture.thread, throughMessageID: fixture.draftUserID),
            summary: "An earlier exchange, since answered.",
            createdAtMilliseconds: 9
        )

        let plan = try NativeChatContextPlanner().plan(
            thread: fixture.thread, prompt: "p", checkpoint: checkpoint, budget: .nativeDefault)

        XCTAssertFalse(plan.retainedSourceMessageIDs.contains(fixture.draftUserID),
                       "a superseded draft turn may be summarized over")
    }

    /// The off-by-one either side of the refusal: a boundary exactly one message
    /// before the protected draft is accepted and leaves that turn whole, while
    /// the boundary ON it is refused (covered by
    /// `testPlanningRefusesCheckpointAtLatestDraftUserBoundary`).
    func testACheckpointStoppingOneMessageBeforeTheProtectedDraftIsAccepted() throws {
        let fixture = try draftThread(draft: "a short draft")
        let messages = fixture.thread.messages
        let boundaryIndex = try XCTUnwrap(messages.firstIndex { $0.id == fixture.boundary.id })
        let draftIndex = try XCTUnwrap(messages.firstIndex { $0.id == fixture.draftUserID })
        XCTAssertEqual(boundaryIndex, draftIndex - 1, "this must be the adjacent-boundary case")
        let checkpoint = try checkpointThrough(fixture.boundary, in: fixture.thread)

        let plan = try NativeChatContextPlanner().plan(
            thread: fixture.thread, prompt: "p", checkpoint: checkpoint, budget: .nativeDefault)

        XCTAssertTrue(plan.retainedSourceMessageIDs.contains(fixture.draftUserID))
        XCTAssertTrue(plan.history.contains { $0.content.contains("a short draft") },
                      "the draft text itself must survive the adjacent boundary")
        XCTAssertEqual(plan.omittedSourceMessageIDs, messages.prefix(boundaryIndex + 1).map(\.id),
                       "exactly the summarized prefix is omitted")
    }

    /// A draft user turn followed by a persisted assistant answer, so the draft
    /// is no longer the latest unanswered turn.
    private func supersededDraftThread() throws -> (thread: NativeChatThreadRecord, draftUserID: UUID) {
        let threadID = UUID()
        let draftUser = try message(.user, "interrupted question", milliseconds: 1)
        let realAnswer = try message(.assistant, "a completed answer", milliseconds: 2)
        let later = try message(.user, "a later question", milliseconds: 3)
        let executionID = UUID().uuidString.lowercased()
        let execution = try NativeChatExecutionRecord(
            executionID: executionID, userMessageID: draftUser.id,
            startedAtMilliseconds: 1, completedAtMilliseconds: 2,
            providerKind: "ollama", providerID: "local", modelID: "model",
            status: .cancelled, failureCode: nil
        )
        let receipt = try NativeChatMutationReceipt(
            mutationID: NativeChatMutationID(sequence: 3), kind: .terminalExecution,
            threadID: threadID, resultingThreadRevision: 3, messageID: nil,
            executionID: executionID, payloadDigest: Data(repeating: 7, count: 32),
            committedGeneration: 3, digestSchemaVersion: .currentV4
        )
        let state = try NativeChatResponseState(
            executionID: executionID, sequence: 2, content: "an abandoned partial",
            isTruncated: false, lastMutationReceipt: receipt
        )
        let thread = try NativeChatThreadRecord(
            id: threadID, revision: 3, title: "Superseded draft", titleIsUserDefined: true,
            createdAtMilliseconds: 0, updatedAtMilliseconds: 4,
            messages: [draftUser, realAnswer, later],
            executions: [execution], responseStates: [state]
        )
        return (thread, draftUser.id)
    }

    /// The excluded prompt must not be mistaken for the latest draft.
    ///
    /// `[user(draft), user(prompt)]` is a legal record — a cancelled execution
    /// persists no assistant message — and when the prompt itself owns a draft,
    /// measuring over every message makes the prompt look like the latest one.
    /// The real draft earlier in the thread is then consumed by the checkpoint
    /// with neither guard objecting.
    func testAnExcludedPromptOwningADraftDoesNotUnprotectTheRealDraft() throws {
        let fixture = try twoDraftThread()
        let checkpoint = try NativeChatContextCheckpoint(
            threadID: fixture.thread.id,
            sourceThreadRevision: fixture.thread.revision,
            throughMessageID: fixture.earlierDraftUserID,
            sourceDigest: NativeChatContextCheckpoint.digest(
                thread: fixture.thread, throughMessageID: fixture.earlierDraftUserID),
            summary: "A summary that would swallow the unfinished turn.",
            createdAtMilliseconds: 9
        )

        XCTAssertThrowsError(try NativeChatContextPlanner().plan(
            thread: fixture.thread,
            excludingPromptMessageID: fixture.promptUserID,
            prompt: "p",
            checkpoint: checkpoint,
            budget: .nativeDefault
        )) { error in
            XCTAssertEqual(error as? NativeChatContextPlanningError, .contextTooLarge,
                           "the checkpoint consumes a protected draft and must be refused")
        }
    }

    /// Budget trimming over a thread whose draft has been superseded.
    ///
    /// Known limitation, stated rather than implied: this does NOT reach
    /// `retainRecentUnits`' un-protection branch. The checkpoint boundary is the
    /// draft-owning user message, so `suffixThread` consumes that turn and
    /// `protectedIndex` is already nil by the time trimming runs — the branch is
    /// never evaluated. It remains a valid trimming regression; covering the
    /// un-protection branch needs a fixture with a durable turn BEFORE the draft so
    /// a checkpoint can stop short of it.
    func testTrimmingMayEvictADraftThatARealAnswerFollows() throws {
        let fixture = try supersededDraftThread()
        let first = try XCTUnwrap(fixture.thread.messages.first)
        let checkpoint = try NativeChatContextCheckpoint(
            threadID: fixture.thread.id,
            sourceThreadRevision: fixture.thread.revision,
            throughMessageID: first.id,
            sourceDigest: NativeChatContextCheckpoint.digest(
                thread: fixture.thread, throughMessageID: first.id),
            summary: "s",
            createdAtMilliseconds: 9
        )
        // Room for the framed block and the prompt, plus a little — tight enough
        // that the surviving turns still cannot all be retained. Sized from the
        // emitted message so it cannot drift with the framing text.
        let framed = NativeChatContextAssembly.message(for: checkpoint).content
        let budget = try NativeChatContextBudget(
            maximumHistoryMessages: 20, maximumUTF8Bytes: framed.utf8.count + 24,
            maximumUTF16Units: 20_000, maximumEstimatedInputTokens: 16_384)

        let plan = try NativeChatContextPlanner().plan(
            thread: fixture.thread, prompt: "p", checkpoint: checkpoint, budget: budget)

        XCTAssertFalse(plan.omittedSourceMessageIDs.isEmpty,
                       "trimming must be exercised, not skipped")
    }

    /// Two user turns, each owning an unfinished draft. The later one stands in
    /// for the prompt a caller excludes.
    private func twoDraftThread() throws -> (
        thread: NativeChatThreadRecord, earlierDraftUserID: UUID, promptUserID: UUID
    ) {
        let threadID = UUID()
        let earlier = try message(.user, "interrupted question", milliseconds: 1)
        let prompt = try message(.user, "the new prompt", milliseconds: 2)
        var executions: [NativeChatExecutionRecord] = []
        var states: [NativeChatResponseState] = []
        for (index, owner) in [earlier, prompt].enumerated() {
            let executionID = UUID().uuidString.lowercased()
            executions.append(try NativeChatExecutionRecord(
                executionID: executionID, userMessageID: owner.id,
                startedAtMilliseconds: Int64(index + 1), completedAtMilliseconds: Int64(index + 2),
                providerKind: "ollama", providerID: "local", modelID: "model",
                status: .cancelled, failureCode: nil))
            let receipt = try NativeChatMutationReceipt(
                mutationID: NativeChatMutationID(sequence: UInt64(index + 1)),
                kind: .terminalExecution, threadID: threadID,
                resultingThreadRevision: UInt64(index + 1), messageID: nil,
                executionID: executionID, payloadDigest: Data(repeating: 7, count: 32),
                committedGeneration: UInt64(index + 1), digestSchemaVersion: .currentV4)
            states.append(try NativeChatResponseState(
                executionID: executionID, sequence: 2,
                content: "partial \(index)", isTruncated: false, lastMutationReceipt: receipt))
        }
        let thread = try NativeChatThreadRecord(
            id: threadID, revision: 3, title: "Two drafts", titleIsUserDefined: true,
            createdAtMilliseconds: 0, updatedAtMilliseconds: 3,
            messages: [earlier, prompt], executions: executions, responseStates: states)
        return (thread, earlier.id, prompt.id)
    }

    private func draftThread(
        draft: String
    ) throws -> (thread: NativeChatThreadRecord, boundary: NativeChatMessageRecord, draftUserID: UUID) {
        let threadID = UUID()
        let first = try message(.user, "first question", milliseconds: 1)
        let answered = try message(.assistant, "first answer", milliseconds: 2)
        let draftUser = try message(.user, "later question", milliseconds: 3)
        let executionID = UUID().uuidString.lowercased()
        let execution = try NativeChatExecutionRecord(
            executionID: executionID,
            userMessageID: draftUser.id,
            startedAtMilliseconds: 3,
            completedAtMilliseconds: 4,
            providerKind: "ollama",
            providerID: "local",
            modelID: "model",
            status: .cancelled,
            failureCode: nil
        )
        let receipt = try NativeChatMutationReceipt(
            mutationID: NativeChatMutationID(sequence: 3),
            kind: .terminalExecution,
            threadID: threadID,
            resultingThreadRevision: 3,
            messageID: nil,
            executionID: executionID,
            payloadDigest: Data(repeating: 7, count: 32),
            committedGeneration: 3,
            digestSchemaVersion: .currentV4
        )
        let state = try NativeChatResponseState(
            executionID: executionID, sequence: 2, content: draft,
            isTruncated: false, lastMutationReceipt: receipt
        )
        let thread = try NativeChatThreadRecord(
            id: threadID, revision: 3, title: "Draft fixture", titleIsUserDefined: true,
            createdAtMilliseconds: 0, updatedAtMilliseconds: 4,
            messages: [first, answered, draftUser],
            executions: [execution], responseStates: [state]
        )
        return (thread, answered, draftUser.id)
    }

    private func checkpointThrough(
        _ message: NativeChatMessageRecord,
        in thread: NativeChatThreadRecord
    ) throws -> NativeChatContextCheckpoint {
        try NativeChatContextCheckpoint(
            threadID: thread.id,
            sourceThreadRevision: thread.revision,
            throughMessageID: message.id,
            sourceDigest: NativeChatContextCheckpoint.digest(thread: thread, throughMessageID: message.id),
            summary: "The first question was answered.",
            createdAtMilliseconds: 5
        )
    }

    /// The plan states the budget it was built against on both paths — the
    /// default early return and the fully-planned path — so no reader has to
    /// assume it.
    func testThePlanCarriesTheBudgetItWasBuiltAgainst() throws {
        let messages = try [
            message(.user, "first question", milliseconds: 1),
            message(.assistant, "first answer", milliseconds: 2),
        ]
        let thread = try makeThread(messages: messages)
        let unusual = try NativeChatContextBudget(
            maximumHistoryMessages: 9,
            maximumUTF8Bytes: 8_192,
            maximumUTF16Units: 8_192,
            maximumEstimatedInputTokens: 2_048)
        XCTAssertNotEqual(unusual, .nativeDefault)

        let defaulted = try NativeChatContextPlanner().plan(thread: thread, prompt: "p")
        let custom = try NativeChatContextPlanner().plan(thread: thread, prompt: "p", budget: unusual)

        XCTAssertEqual(defaulted.budget, .nativeDefault)
        XCTAssertEqual(custom.budget, unusual)
    }

    private func message(
        _ role: NativeChatMessageRole,
        _ content: String,
        id: UUID = UUID(),
        milliseconds: Int64
    ) throws -> NativeChatMessageRecord {
        try NativeChatMessageRecord(
            id: id,
            role: role,
            content: content,
            createdAtMilliseconds: milliseconds
        )
    }

    private func makeThread(
        id: UUID = UUID(),
        messages: [NativeChatMessageRecord],
        revision: UInt64 = 10
    ) throws -> NativeChatThreadRecord {
        try NativeChatThreadRecord(
            id: id,
            revision: revision,
            title: "Context fixture",
            titleIsUserDefined: true,
            createdAtMilliseconds: 0,
            updatedAtMilliseconds: max(1, messages.last?.createdAtMilliseconds ?? 1),
            messages: messages
        )
    }
}
