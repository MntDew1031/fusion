import CryptoKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeChatContextCoverageTests: XCTestCase {
    private let planner = NativeChatContextPlanner()

    // MARK: - 1. No-Memory Omissions

    func testNoMemoryPlanAttributesAllOmissionsAsUncovered() throws {
        // Thread with 6 messages: 3 completed turns
        let messages = try (0..<6).map { index in
            try message(index % 2 == 0 ? .user : .assistant, "content-\(index)", milliseconds: Int64(index + 1))
        }
        let thread = try makeThread(messages: messages)

        // Budget allowing only 2 history messages (1 turn), no checkpoint
        let budget = try NativeChatContextBudget(
            maximumHistoryMessages: 2,
            maximumUTF8Bytes: 65_536,
            maximumUTF16Units: 65_536,
            maximumEstimatedInputTokens: 16_384
        )

        let plan = try planner.plan(
            thread: thread,
            prompt: "continue",
            budget: budget
        )

        XCTAssertEqual(plan.retainedSourceMessageIDs, Array(messages.suffix(2)).map(\.id))
        XCTAssertEqual(plan.omittedSourceMessageIDs, Array(messages.prefix(4)).map(\.id))
        XCTAssertNil(plan.checkpoint)

        let coverage = try NativeChatContextCoverage.evaluate(plan: plan, thread: thread)

        XCTAssertTrue(coverage.checkpointCoveredMessageIDs.isEmpty)
        XCTAssertEqual(coverage.uncoveredMessageIDs, Array(messages.prefix(4)).map(\.id))
        XCTAssertTrue(coverage.hasUncoveredOmissions)
        XCTAssertFalse(coverage.isFullyCovered)
        XCTAssertEqual(coverage.totalOmittedMessageCount, 4)
        XCTAssertFalse(coverage.grantsToolAuthority)
    }

    // MARK: - 2. All Omitted Already Checkpoint-Covered Gives Empty Uncovered

    func testAllOmittedMessagesCoveredByCheckpointYieldsEmptyUncovered() throws {
        // Thread with 4 messages: m0, m1, m2, m3
        let messages = try [
            message(.user, "first question", milliseconds: 1),
            message(.assistant, "first answer", milliseconds: 2),
            message(.user, "second question", milliseconds: 3),
            message(.assistant, "second answer", milliseconds: 4),
        ]
        let thread = try makeThread(messages: messages, revision: 10)

        // Checkpoint covers m0 and m1
        let checkpoint = try makeCheckpoint(thread: thread, throughMessageID: messages[1].id)

        // Budget allowing 2 history messages (+ injected checkpoint)
        let budget = try NativeChatContextBudget(
            maximumHistoryMessages: 3, // 1 injected + 2 retained
            maximumUTF8Bytes: 65_536,
            maximumUTF16Units: 65_536,
            maximumEstimatedInputTokens: 16_384
        )

        let plan = try planner.plan(
            thread: thread,
            prompt: "continue",
            checkpoint: checkpoint,
            budget: budget
        )

        XCTAssertEqual(plan.retainedSourceMessageIDs, [messages[2].id, messages[3].id])
        XCTAssertEqual(plan.omittedSourceMessageIDs, [messages[0].id, messages[1].id])

        let coverage = try NativeChatContextCoverage(plan: plan, thread: thread)

        XCTAssertEqual(coverage.checkpointCoveredMessageIDs, [messages[0].id, messages[1].id])
        XCTAssertEqual(coverage.uncoveredMessageIDs, [])
        XCTAssertFalse(coverage.hasUncoveredOmissions)
        XCTAssertTrue(coverage.isFullyCovered)
        XCTAssertEqual(coverage.totalOmittedMessageCount, 2)
    }

    // MARK: - 3. Old Checkpoint With Additional Omitted Suffix Identifies Exact Gap

    func testOldCheckpointWithAdditionalOmittedSuffixIdentifiesExactGap() throws {
        // Thread with 6 messages: m0, m1, m2, m3, m4, m5
        let messages = try (0..<6).map { index in
            try message(index % 2 == 0 ? .user : .assistant, "content-\(index)", milliseconds: Int64(index + 1))
        }
        let thread = try makeThread(messages: messages, revision: 15)

        // Older checkpoint covers only m0, m1
        let checkpoint = try makeCheckpoint(thread: thread, throughMessageID: messages[1].id, revision: 8)

        // Narrow budget retains only m4, m5; omits m0, m1, m2, m3
        let budget = try NativeChatContextBudget(
            maximumHistoryMessages: 3, // 1 injected + 2 retained
            maximumUTF8Bytes: 65_536,
            maximumUTF16Units: 65_536,
            maximumEstimatedInputTokens: 16_384
        )

        let plan = try planner.plan(
            thread: thread,
            prompt: "continue",
            checkpoint: checkpoint,
            budget: budget
        )

        XCTAssertEqual(plan.retainedSourceMessageIDs, [messages[4].id, messages[5].id])
        XCTAssertEqual(plan.omittedSourceMessageIDs, [messages[0].id, messages[1].id, messages[2].id, messages[3].id])

        let coverage = try NativeChatContextCoverage(plan: plan, thread: thread)

        XCTAssertEqual(coverage.checkpointCoveredMessageIDs, [messages[0].id, messages[1].id])
        XCTAssertEqual(coverage.uncoveredMessageIDs, [messages[2].id, messages[3].id])
        XCTAssertTrue(coverage.hasUncoveredOmissions)
        XCTAssertFalse(coverage.isFullyCovered)
        XCTAssertEqual(coverage.totalOmittedMessageCount, 4)
    }

    // MARK: - 4. Retained Suffix Order

    func testRetainedSuffixOrderValidated() throws {
        let messages = try (0..<4).map { index in
            try message(index % 2 == 0 ? .user : .assistant, "content-\(index)", milliseconds: Int64(index + 1))
        }
        let thread = try makeThread(messages: messages)

        let budget = try NativeChatContextBudget(
            maximumHistoryMessages: 2,
            maximumUTF8Bytes: 65_536,
            maximumUTF16Units: 65_536,
            maximumEstimatedInputTokens: 16_384
        )

        let validPlan = try planner.plan(thread: thread, prompt: "p", budget: budget)
        XCTAssertNoThrow(try NativeChatContextCoverage(plan: validPlan, thread: thread))

        // Corrupted plan with reversed retained IDs
        let corruptedRetainedPlan = NativeChatContextPlan(
            checkpoint: nil,
            retrievedContext: [],
            history: validPlan.history,
            retainedSourceMessageIDs: Array(validPlan.retainedSourceMessageIDs.reversed()),
            omittedSourceMessageIDs: validPlan.omittedSourceMessageIDs,
            measurements: validPlan.measurements,
            injectedMessageCount: 0,
            budget: budget
        )

        XCTAssertThrowsError(try NativeChatContextCoverage(plan: corruptedRetainedPlan, thread: thread)) { error in
            XCTAssertEqual(error as? NativeChatContextPlanningError, .projectionMismatch)
        }

        // Corrupted plan with reversed omitted IDs
        let corruptedOmittedPlan = NativeChatContextPlan(
            checkpoint: nil,
            retrievedContext: [],
            history: validPlan.history,
            retainedSourceMessageIDs: validPlan.retainedSourceMessageIDs,
            omittedSourceMessageIDs: Array(validPlan.omittedSourceMessageIDs.reversed()),
            measurements: validPlan.measurements,
            injectedMessageCount: 0,
            budget: budget
        )

        XCTAssertThrowsError(try NativeChatContextCoverage(plan: corruptedOmittedPlan, thread: thread)) { error in
            XCTAssertEqual(error as? NativeChatContextPlanningError, .projectionMismatch)
        }
    }

    // MARK: - 5. Stale / Foreign / Future Checkpoint

    func testForeignCheckpointRejected() throws {
        let messages = try (0..<4).map { index in
            try message(index % 2 == 0 ? .user : .assistant, "content-\(index)", milliseconds: Int64(index + 1))
        }
        let thread = try makeThread(messages: messages)
        let foreignThread = try makeThread(messages: messages)

        let foreignCheckpoint = try makeCheckpoint(thread: foreignThread, throughMessageID: messages[1].id)

        let plan = NativeChatContextPlan(
            checkpoint: foreignCheckpoint,
            retrievedContext: [],
            history: [],
            retainedSourceMessageIDs: [messages[2].id, messages[3].id],
            omittedSourceMessageIDs: [messages[0].id, messages[1].id],
            measurements: .init(contents: []),
            injectedMessageCount: 1,
            budget: .nativeDefault
        )

        XCTAssertThrowsError(try NativeChatContextCoverage(plan: plan, thread: thread)) { error in
            XCTAssertEqual(error as? NativeChatContextPlanningError, .staleCheckpointBoundary)
        }
    }

    func testFutureCheckpointRevisionRejected() throws {
        let messages = try (0..<4).map { index in
            try message(index % 2 == 0 ? .user : .assistant, "content-\(index)", milliseconds: Int64(index + 1))
        }
        let thread = try makeThread(messages: messages, revision: 10)

        let futureCheckpoint = try makeCheckpoint(
            thread: thread,
            throughMessageID: messages[1].id,
            revision: 11
        )

        let plan = NativeChatContextPlan(
            checkpoint: futureCheckpoint,
            retrievedContext: [],
            history: [],
            retainedSourceMessageIDs: [messages[2].id, messages[3].id],
            omittedSourceMessageIDs: [messages[0].id, messages[1].id],
            measurements: .init(contents: []),
            injectedMessageCount: 1,
            budget: .nativeDefault
        )

        XCTAssertThrowsError(try NativeChatContextCoverage(plan: plan, thread: thread)) { error in
            XCTAssertEqual(error as? NativeChatContextPlanningError, .staleCheckpointBoundary)
        }
    }

    func testStaleCheckpointBoundaryMissingInThreadRejected() throws {
        let messages = try (0..<4).map { index in
            try message(index % 2 == 0 ? .user : .assistant, "content-\(index)", milliseconds: Int64(index + 1))
        }
        let thread = try makeThread(messages: messages)

        let missingMessageID = UUID()
        let staleCheckpoint = try NativeChatContextCheckpoint(
            threadID: thread.id,
            sourceThreadRevision: thread.revision,
            throughMessageID: missingMessageID,
            sourceDigest: Data(repeating: 0xaa, count: 32),
            summary: "Stale checkpoint",
            createdAtMilliseconds: 10
        )

        let plan = NativeChatContextPlan(
            checkpoint: staleCheckpoint,
            retrievedContext: [],
            history: [],
            retainedSourceMessageIDs: [messages[2].id, messages[3].id],
            omittedSourceMessageIDs: [messages[0].id, messages[1].id],
            measurements: .init(contents: []),
            injectedMessageCount: 1,
            budget: .nativeDefault
        )

        XCTAssertThrowsError(try NativeChatContextCoverage(plan: plan, thread: thread)) { error in
            XCTAssertEqual(error as? NativeChatContextPlanningError, .staleCheckpointBoundary)
        }
    }

    func testStaleCheckpointDigestRejected() throws {
        let messages = try (0..<4).map { index in
            try message(index % 2 == 0 ? .user : .assistant, "content-\(index)", milliseconds: Int64(index + 1))
        }
        let thread = try makeThread(messages: messages)

        // Checkpoint with tampered digest
        let corruptedDigestCheckpoint = try NativeChatContextCheckpoint(
            threadID: thread.id,
            sourceThreadRevision: thread.revision,
            throughMessageID: messages[1].id,
            sourceDigest: Data(repeating: 0xee, count: 32),
            summary: "Tampered digest summary",
            createdAtMilliseconds: 10
        )

        let plan = NativeChatContextPlan(
            checkpoint: corruptedDigestCheckpoint,
            retrievedContext: [],
            history: [],
            retainedSourceMessageIDs: [messages[2].id, messages[3].id],
            omittedSourceMessageIDs: [messages[0].id, messages[1].id],
            measurements: .init(contents: []),
            injectedMessageCount: 1,
            budget: .nativeDefault
        )

        XCTAssertThrowsError(try NativeChatContextCoverage(plan: plan, thread: thread)) { error in
            XCTAssertEqual(error as? NativeChatContextPlanningError, .staleCheckpointDigest)
        }
    }

    func testCheckpointBoundaryAtOrAfterExcludedPromptRejected() throws {
        let m0 = try message(.user, "m0", milliseconds: 1)
        let m1 = try message(.assistant, "m1", milliseconds: 2)
        let prompt = try message(.user, "retry prompt", milliseconds: 3)
        let thread = try makeThread(messages: [m0, m1, prompt])

        // Checkpoint boundary at the excluded prompt itself
        let checkpointAtPrompt = try NativeChatContextCheckpoint(
            threadID: thread.id,
            sourceThreadRevision: thread.revision,
            throughMessageID: prompt.id,
            sourceDigest: try NativeChatContextCheckpoint.digest(thread: thread, throughMessageID: prompt.id),
            summary: "Boundary at prompt",
            createdAtMilliseconds: 10
        )

        let plan = NativeChatContextPlan(
            checkpoint: checkpointAtPrompt,
            retrievedContext: [],
            history: [],
            retainedSourceMessageIDs: [],
            omittedSourceMessageIDs: [m0.id, m1.id],
            measurements: .init(contents: []),
            injectedMessageCount: 1,
            budget: .nativeDefault
        )

        XCTAssertThrowsError(try NativeChatContextCoverage(plan: plan, thread: thread, excludingPromptMessageID: prompt.id)) { error in
            XCTAssertEqual(error as? NativeChatContextPlanningError, .staleCheckpointBoundary)
        }
    }

    // MARK: - 6. Invalid Exclusion and Inconsistent Attribution Refused

    func testInvalidExcludedPromptRejected() throws {
        let m0 = try message(.user, "m0", milliseconds: 1)
        let m1 = try message(.assistant, "m1", milliseconds: 2)
        let thread = try makeThread(messages: [m0, m1])

        let plan = try planner.plan(thread: thread, prompt: "p")

        // Nonexistent excluded prompt ID
        let unknownID = UUID()
        XCTAssertThrowsError(try NativeChatContextCoverage(plan: plan, thread: thread, excludingPromptMessageID: unknownID)) { error in
            XCTAssertEqual(error as? NativeChatContextPlanningError, .projectionMismatch)
        }

        // Excluded prompt ID is not the last message (it is m0)
        XCTAssertThrowsError(try NativeChatContextCoverage(plan: plan, thread: thread, excludingPromptMessageID: m0.id)) { error in
            XCTAssertEqual(error as? NativeChatContextPlanningError, .projectionMismatch)
        }

        // Excluded prompt ID is the last message but has assistant role (m1)
        XCTAssertThrowsError(try NativeChatContextCoverage(plan: plan, thread: thread, excludingPromptMessageID: m1.id)) { error in
            XCTAssertEqual(error as? NativeChatContextPlanningError, .projectionMismatch)
        }
    }

    func testInconsistentDuplicateAttributionRejected() throws {
        let messages = try (0..<4).map { index in
            try message(index % 2 == 0 ? .user : .assistant, "content-\(index)", milliseconds: Int64(index + 1))
        }
        let thread = try makeThread(messages: messages)

        // Duplicate retained ID
        let duplicateRetainedPlan = NativeChatContextPlan(
            checkpoint: nil,
            retrievedContext: [],
            history: [],
            retainedSourceMessageIDs: [messages[2].id, messages[2].id, messages[3].id],
            omittedSourceMessageIDs: [messages[0].id, messages[1].id],
            measurements: .init(contents: []),
            injectedMessageCount: 0,
            budget: .nativeDefault
        )
        XCTAssertThrowsError(try NativeChatContextCoverage(plan: duplicateRetainedPlan, thread: thread)) { error in
            XCTAssertEqual(error as? NativeChatContextPlanningError, .projectionMismatch)
        }

        // Duplicate omitted ID
        let duplicateOmittedPlan = NativeChatContextPlan(
            checkpoint: nil,
            retrievedContext: [],
            history: [],
            retainedSourceMessageIDs: [messages[2].id, messages[3].id],
            omittedSourceMessageIDs: [messages[0].id, messages[0].id, messages[1].id],
            measurements: .init(contents: []),
            injectedMessageCount: 0,
            budget: .nativeDefault
        )
        XCTAssertThrowsError(try NativeChatContextCoverage(plan: duplicateOmittedPlan, thread: thread)) { error in
            XCTAssertEqual(error as? NativeChatContextPlanningError, .projectionMismatch)
        }
    }

    func testInconsistentUnknownMessageIDInPlanRejected() throws {
        let messages = try (0..<4).map { index in
            try message(index % 2 == 0 ? .user : .assistant, "content-\(index)", milliseconds: Int64(index + 1))
        }
        let thread = try makeThread(messages: messages)
        let unknownUUID = UUID()

        // Unknown ID in retained
        let unknownRetainedPlan = NativeChatContextPlan(
            checkpoint: nil,
            retrievedContext: [],
            history: [],
            retainedSourceMessageIDs: [messages[2].id, unknownUUID],
            omittedSourceMessageIDs: [messages[0].id, messages[1].id],
            measurements: .init(contents: []),
            injectedMessageCount: 0,
            budget: .nativeDefault
        )
        XCTAssertThrowsError(try NativeChatContextCoverage(plan: unknownRetainedPlan, thread: thread)) { error in
            XCTAssertEqual(error as? NativeChatContextPlanningError, .projectionMismatch)
        }

        // Unknown ID in omitted
        let unknownOmittedPlan = NativeChatContextPlan(
            checkpoint: nil,
            retrievedContext: [],
            history: [],
            retainedSourceMessageIDs: [messages[2].id, messages[3].id],
            omittedSourceMessageIDs: [messages[0].id, unknownUUID],
            measurements: .init(contents: []),
            injectedMessageCount: 0,
            budget: .nativeDefault
        )
        XCTAssertThrowsError(try NativeChatContextCoverage(plan: unknownOmittedPlan, thread: thread)) { error in
            XCTAssertEqual(error as? NativeChatContextPlanningError, .projectionMismatch)
        }
    }

    func testInconsistentMissingOrOverlappingAttributionRejected() throws {
        let messages = try (0..<4).map { index in
            try message(index % 2 == 0 ? .user : .assistant, "content-\(index)", milliseconds: Int64(index + 1))
        }
        let thread = try makeThread(messages: messages)

        // Missing message: m1 is omitted from both retained and omitted
        let missingPlan = NativeChatContextPlan(
            checkpoint: nil,
            retrievedContext: [],
            history: [],
            retainedSourceMessageIDs: [messages[2].id, messages[3].id],
            omittedSourceMessageIDs: [messages[0].id],
            measurements: .init(contents: []),
            injectedMessageCount: 0,
            budget: .nativeDefault
        )
        XCTAssertThrowsError(try NativeChatContextCoverage(plan: missingPlan, thread: thread)) { error in
            XCTAssertEqual(error as? NativeChatContextPlanningError, .projectionMismatch)
        }

        // Overlapping message: m2 is in both retained and omitted
        let overlappingPlan = NativeChatContextPlan(
            checkpoint: nil,
            retrievedContext: [],
            history: [],
            retainedSourceMessageIDs: [messages[2].id, messages[3].id],
            omittedSourceMessageIDs: [messages[0].id, messages[1].id, messages[2].id],
            measurements: .init(contents: []),
            injectedMessageCount: 0,
            budget: .nativeDefault
        )
        XCTAssertThrowsError(try NativeChatContextCoverage(plan: overlappingPlan, thread: thread)) { error in
            XCTAssertEqual(error as? NativeChatContextPlanningError, .projectionMismatch)
        }

        // Checkpoint-covered message retained instead of omitted
        let checkpoint = try makeCheckpoint(thread: thread, throughMessageID: messages[1].id)
        let coveredRetainedPlan = NativeChatContextPlan(
            checkpoint: checkpoint,
            retrievedContext: [],
            history: [],
            retainedSourceMessageIDs: [messages[1].id, messages[2].id, messages[3].id],
            omittedSourceMessageIDs: [messages[0].id],
            measurements: .init(contents: []),
            injectedMessageCount: 1,
            budget: .nativeDefault
        )
        XCTAssertThrowsError(try NativeChatContextCoverage(plan: coveredRetainedPlan, thread: thread)) { error in
            XCTAssertEqual(error as? NativeChatContextPlanningError, .projectionMismatch)
        }
    }

    // MARK: - 7. Excluded Retry Prompt Integration

    func testValidExcludedRetryPromptPreservesCoverageExcludingPrompt() throws {
        let m0 = try message(.user, "m0", milliseconds: 1)
        let m1 = try message(.assistant, "m1", milliseconds: 2)
        let m2 = try message(.user, "m2", milliseconds: 3)
        let m3 = try message(.assistant, "m3", milliseconds: 4)
        let retryPrompt = try message(.user, "retry prompt", milliseconds: 5)
        let thread = try makeThread(messages: [m0, m1, m2, m3, retryPrompt], revision: 12)

        let checkpoint = try makeCheckpoint(thread: thread, throughMessageID: m1.id)

        let budget = try NativeChatContextBudget(
            maximumHistoryMessages: 3, // 1 injected + 2 retained
            maximumUTF8Bytes: 65_536,
            maximumUTF16Units: 65_536,
            maximumEstimatedInputTokens: 16_384
        )

        let plan = try planner.plan(
            thread: thread,
            excludingPromptMessageID: retryPrompt.id,
            prompt: retryPrompt.content,
            checkpoint: checkpoint,
            budget: budget
        )

        XCTAssertEqual(plan.retainedSourceMessageIDs, [m2.id, m3.id])
        XCTAssertEqual(plan.omittedSourceMessageIDs, [m0.id, m1.id])
        XCTAssertFalse(plan.retainedSourceMessageIDs.contains(retryPrompt.id))
        XCTAssertFalse(plan.omittedSourceMessageIDs.contains(retryPrompt.id))

        let coverage = try NativeChatContextCoverage(
            plan: plan,
            thread: thread,
            excludingPromptMessageID: retryPrompt.id
        )

        XCTAssertEqual(coverage.checkpointCoveredMessageIDs, [m0.id, m1.id])
        XCTAssertEqual(coverage.uncoveredMessageIDs, [])
        XCTAssertFalse(coverage.hasUncoveredOmissions)
        XCTAssertTrue(coverage.isFullyCovered)

        // Including retryPrompt in retained should fail validation
        let corruptedPlan = NativeChatContextPlan(
            checkpoint: checkpoint,
            retrievedContext: [],
            history: plan.history,
            retainedSourceMessageIDs: [m2.id, m3.id, retryPrompt.id],
            omittedSourceMessageIDs: [m0.id, m1.id],
            measurements: plan.measurements,
            injectedMessageCount: plan.injectedMessageCount,
            budget: budget
        )
        XCTAssertThrowsError(try NativeChatContextCoverage(plan: corruptedPlan, thread: thread, excludingPromptMessageID: retryPrompt.id)) { error in
            XCTAssertEqual(error as? NativeChatContextPlanningError, .projectionMismatch)
        }
    }

    // MARK: - 8. Zero Omissions Plan

    func testZeroOmissionsPlanYieldsEmptyCoveredAndEmptyUncovered() throws {
        let messages = try [
            message(.user, "short query", milliseconds: 1),
            message(.assistant, "short response", milliseconds: 2),
        ]
        let thread = try makeThread(messages: messages)

        let plan = try planner.plan(thread: thread, prompt: "continue")
        XCTAssertEqual(plan.retainedSourceMessageIDs, [messages[0].id, messages[1].id])
        XCTAssertTrue(plan.omittedSourceMessageIDs.isEmpty)

        let coverage = try NativeChatContextCoverage(plan: plan, thread: thread)

        XCTAssertTrue(coverage.checkpointCoveredMessageIDs.isEmpty)
        XCTAssertTrue(coverage.uncoveredMessageIDs.isEmpty)
        XCTAssertFalse(coverage.hasUncoveredOmissions)
        XCTAssertTrue(coverage.isFullyCovered)
        XCTAssertEqual(coverage.totalOmittedMessageCount, 0)
    }

    // MARK: - 9. Determinism

    func testDeterministicCoverageOutput() throws {
        let messages = try (0..<6).map { index in
            try message(index % 2 == 0 ? .user : .assistant, "content-\(index)", milliseconds: Int64(index + 1))
        }
        let thread = try makeThread(messages: messages)
        let checkpoint = try makeCheckpoint(thread: thread, throughMessageID: messages[1].id)

        let budget = try NativeChatContextBudget(
            maximumHistoryMessages: 3,
            maximumUTF8Bytes: 65_536,
            maximumUTF16Units: 65_536,
            maximumEstimatedInputTokens: 16_384
        )

        let plan = try planner.plan(thread: thread, prompt: "p", checkpoint: checkpoint, budget: budget)

        let coverage1 = try NativeChatContextCoverage(plan: plan, thread: thread)
        let coverage2 = try NativeChatContextCoverage.evaluate(plan: plan, thread: thread)

        XCTAssertEqual(coverage1, coverage2)
        XCTAssertEqual(coverage1.checkpointCoveredMessageIDs, coverage2.checkpointCoveredMessageIDs)
        XCTAssertEqual(coverage1.uncoveredMessageIDs, coverage2.uncoveredMessageIDs)
        XCTAssertEqual(coverage1.hasUncoveredOmissions, coverage2.hasUncoveredOmissions)
        XCTAssertEqual(coverage1.isFullyCovered, coverage2.isFullyCovered)
    }

    // MARK: - Fixture Helpers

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
            title: "Coverage test thread",
            titleIsUserDefined: true,
            createdAtMilliseconds: 0,
            updatedAtMilliseconds: max(1, messages.last?.createdAtMilliseconds ?? 1),
            messages: messages
        )
    }

    private func makeCheckpoint(
        thread: NativeChatThreadRecord,
        throughMessageID: UUID,
        revision: UInt64? = nil,
        summary: String = "Test summary",
        createdAtMilliseconds: Int64 = 10
    ) throws -> NativeChatContextCheckpoint {
        try NativeChatContextCheckpoint(
            threadID: thread.id,
            sourceThreadRevision: revision ?? thread.revision,
            throughMessageID: throughMessageID,
            sourceDigest: try NativeChatContextCheckpoint.digest(thread: thread, throughMessageID: throughMessageID),
            summary: summary,
            createdAtMilliseconds: createdAtMilliseconds
        )
    }
}
