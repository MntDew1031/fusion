import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeChatContextSelectionTests: XCTestCase {
    func testLegacyReviewedCheckpointIsRejectedWithoutLosingOriginalReviewState() throws {
        let thread = try ReviewContextFixture.thread(disposition: .cancelled)
        let legacy = try checkpoint(thread, summary: "The command was cancelled before review",
                                    digest: ReviewContextFixture.legacyV1Digest(thread))
        let original = legacy
        let result = try NativeChatContextSelection.select(thread: thread, candidates: [legacy], prompt: "Recall")
        XCTAssertEqual(result.rejected, [.init(checkpointID: legacy.id, reason: .staleCheckpointDigest)])
        XCTAssertNil(result.plan.checkpoint)
        XCTAssertEqual(result.plan.retainedSourceMessageIDs, thread.messages.map(\.id))
        XCTAssertTrue(result.plan.omittedSourceMessageIDs.isEmpty)
        XCTAssertTrue(result.plan.history[0].content.contains("\"reviewDisposition\":\"cancelled\""))
        XCTAssertFalse(result.plan.history.contains { $0.content.contains(legacy.summary) })
        XCTAssertTrue(NativeChatContextBudgetPolicy.fits(history: result.plan.history, prompt: "Recall", budget: result.plan.budget))
        XCTAssertEqual(legacy, original)

        let oversized = try ReviewContextFixture.thread(disposition: .cancelled,
            prompt: String(repeating: "x", count: NativeRuntimeProtocolV1.maximumPromptCharacters))
        let oversizedLegacy = try checkpoint(oversized, summary: "Small old summary",
            digest: ReviewContextFixture.legacyV1Digest(oversized))
        XCTAssertThrowsError(try NativeChatContextSelection.select(thread: oversized,
            candidates: [oversizedLegacy], prompt: "Recall")) {
            XCTAssertEqual($0 as? NativeChatContextPlanningError, .contextTooLarge)
        }
        XCTAssertEqual(legacy, original)

        let fresh = try checkpoint(thread, summary: "Lossy summary omits review phase")
        let updated = try NativeChatContextSelection.select(thread: thread, candidates: [legacy, fresh], prompt: "Recall")
        XCTAssertEqual(updated.plan.checkpoint, fresh)
        XCTAssertTrue(updated.rejected.isEmpty)
        let witness = try XCTUnwrap(updated.plan.criticalStateExpectation)
        XCTAssertEqual(witness.receiptCount, 1)
        let critical = updated.plan.history[witness.historyIndex].content
        XCTAssertTrue(critical.contains("\"reviewDisposition\":\"cancelled\""))
        XCTAssertEqual(updated.plan.history.filter { $0.content == critical }.count, 1)
        XCTAssertFalse(updated.plan.grantsToolAuthority)
        let fixedBudget = try NativeChatContextBudget(maximumHistoryMessages: 4,
            maximumUTF8Bytes: critical.utf8.count - 1, maximumUTF16Units: 65_536,
            maximumEstimatedInputTokens: 16_384)
        XCTAssertThrowsError(try NativeChatContextPlanner().plan(thread: thread, prompt: "Recall",
            checkpoint: fresh, retrievedContext: [], budget: fixedBudget)) {
            XCTAssertEqual($0 as? NativeChatContextPlanningError, .contextTooLarge)
        }
    }

    func testNewestInsertionWinsEvenWithOlderTimestamp() throws {
        let thread = try fixture()
        let old = try checkpoint(thread, summary: "first", timestamp: 900)
        let new = try checkpoint(thread, summary: "second", timestamp: 1)
        let result = try NativeChatContextSelection.select(thread: thread, candidates: [old, new], prompt: "next")
        XCTAssertEqual(result.plan.checkpoint?.id, new.id)
        XCTAssertTrue(result.rejected.isEmpty)
    }

    func testStaleNewestFallsBackToVerifiedOlderPrefix() throws {
        let thread = try fixture()
        let valid = try checkpoint(thread, summary: "verified")
        let stale = try checkpoint(thread, summary: "stale", digest: Data(repeating: 0, count: 32))
        let result = try NativeChatContextSelection.select(thread: thread, candidates: [valid, stale], prompt: "next")
        XCTAssertEqual(result.plan.checkpoint?.id, valid.id)
        XCTAssertEqual(result.rejected, [.init(checkpointID: stale.id, reason: .staleCheckpointDigest)])
    }

    func testAllStaleUsesUnmodifiedNoMemoryProjection() throws {
        let thread = try fixture()
        let stale = try checkpoint(thread, summary: "stale", digest: Data(repeating: 0, count: 32))
        let selected = try NativeChatContextSelection.select(thread: thread, candidates: [stale], prompt: "next")
        let plain = try NativeChatContextPlanner().plan(thread: thread, prompt: "next")
        XCTAssertEqual(selected.plan, plain)
        XCTAssertEqual(selected.rejected, [.init(checkpointID: stale.id, reason: .staleCheckpointDigest)])
    }

    func testOversizedFixedMemoryCannotWeakenBudgetDuringFallback() throws {
        let thread = try fixture()
        let large = try checkpoint(thread, summary: String(repeating: "s", count: 1024))
        let budget = try NativeChatContextBudget(maximumHistoryMessages: 4,
            maximumUTF8Bytes: 100, maximumUTF16Units: 100, maximumEstimatedInputTokens: 25)
        let selected = try NativeChatContextSelection.select(thread: thread, candidates: [large], prompt: "next", budget: budget)
        XCTAssertNil(selected.plan.checkpoint)
        XCTAssertEqual(selected.plan.budget, budget)
        XCTAssertLessThanOrEqual(selected.plan.measurements.exactUTF8Bytes, 100)
        XCTAssertEqual(selected.rejected, [.init(checkpointID: large.id, reason: .contextTooLarge)])
    }

    func testWrongThreadCandidateCannotReplaceLocalHistory() throws {
        let thread = try fixture()
        let other = try fixture()
        let foreign = try checkpoint(other, summary: "foreign")
        let selected = try NativeChatContextSelection.select(thread: thread, candidates: [foreign], prompt: "next")
        XCTAssertNil(selected.plan.checkpoint)
        XCTAssertEqual(selected.rejected, [.init(checkpointID: foreign.id, reason: .staleCheckpointBoundary)])
    }

    func testExcludedPromptCannotBeConsumedByCheckpoint() throws {
        let original = try fixture()
        let submitted = try NativeChatMessageRecord(
            id: UUID(), role: .user, content: "replacement", createdAtMilliseconds: 3)
        let thread = try NativeChatThreadRecord(
            id: original.id, revision: 4, title: original.title, titleIsUserDefined: true,
            createdAtMilliseconds: 0, updatedAtMilliseconds: 3,
            messages: original.messages + [submitted])
        let summary = try checkpoint(thread, summary: "cannot consume submitted prompt")
        let promptID = submitted.id
        let selected = try NativeChatContextSelection.select(thread: thread, candidates: [summary],
            excludingPromptMessageID: promptID, prompt: "replacement")
        let plain = try NativeChatContextPlanner().plan(
            thread: thread, excludingPromptMessageID: promptID, prompt: "replacement")
        XCTAssertEqual(selected.plan, plain)
        XCTAssertEqual(selected.rejected, [.init(checkpointID: summary.id, reason: .staleCheckpointBoundary)])
    }

    private struct RefusingPlanner: NativeChatContextPlanning {
        let error: NativeChatContextPlanningError
        func plan(thread: NativeChatThreadRecord, excludingPromptMessageID: UUID?, prompt: String,
                  checkpoint: NativeChatContextCheckpoint?, retrievedContext: [NativeChatRetrievedContext],
                  budget: NativeChatContextBudget) throws -> NativeChatContextPlan { throw error }
    }

    func testConfigurationAndProjectionFailuresPropagateUnchanged() throws {
        let thread = try fixture()
        let candidate = try checkpoint(thread, summary: "memory")
        for error in [NativeChatContextPlanningError.invalidBudget, .projectionMismatch, .invalidRetrievedContext] {
            XCTAssertThrowsError(try NativeChatContextSelection.select(thread: thread,
                candidates: [candidate], prompt: "next", planner: RefusingPlanner(error: error))) {
                XCTAssertEqual($0 as? NativeChatContextPlanningError, error)
            }
        }
    }

    private func fixture() throws -> NativeChatThreadRecord {
        let messages = try [NativeChatMessageRecord(id: UUID(), role: .user, content: "question", createdAtMilliseconds: 1),
                            NativeChatMessageRecord(id: UUID(), role: .assistant, content: "answer", createdAtMilliseconds: 2)]
        return try NativeChatThreadRecord(id: UUID(), revision: 3, title: "Selection", titleIsUserDefined: true,
            createdAtMilliseconds: 0, updatedAtMilliseconds: 2, messages: messages)
    }

    private func checkpoint(_ thread: NativeChatThreadRecord, summary: String, timestamp: Int64 = 1,
                            digest: Data? = nil) throws -> NativeChatContextCheckpoint {
        let boundary = try XCTUnwrap(thread.messages.last?.id)
        return try NativeChatContextCheckpoint(threadID: thread.id, sourceThreadRevision: thread.revision,
            throughMessageID: boundary,
            sourceDigest: try digest ?? NativeChatContextCheckpoint.digest(thread: thread, throughMessageID: boundary),
            summary: summary, createdAtMilliseconds: timestamp)
    }
}
