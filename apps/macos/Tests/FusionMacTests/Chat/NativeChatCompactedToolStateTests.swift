import CryptoKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// The summary producer is deliberately treated as lossy here. Durable native
/// receipts, rather than its prose, must supply critical tool state after a
/// checkpoint replaces the original turns in a model request.
final class NativeChatCompactedToolStateTests: XCTestCase {
    private let marker = "Historical critical tool states (fusion.tool-state):"

    func testCriticalBlockKeepsDistinctOutcomesAndDeliveriesWithoutReplayAuthority() throws {
        let fixture = try makeFixture()
        var states = NativeChatToolHistoryContext.CriticalStates()
        try states.append(fixture.thread, throughMessageID: fixture.firstBoundary)
        let message = try XCTUnwrap(states.message())
        let rows = try records(in: message)

        XCTAssertEqual(states.receiptCount, rows.count)
        XCTAssertEqual(message.role, .assistant)
        XCTAssertEqual(rows.count, 5)
        XCTAssertEqual(rows.map { $0["outcomeStatus"] as? String },
                       ["unknown", "failed", "denied", "completed", "unknown"])
        XCTAssertEqual(rows.map { $0["delivery"] as? String },
                       ["pending", "uncertain", "notDelivered", "delivered", "pending"])
        XCTAssertEqual(rows.map { $0["executionStatus"] as? String },
                       ["cancelled", "complete", "complete", "complete", "complete"])
        XCTAssertEqual(rows.map { $0["sequence"] as? Int }, [1, 1, 2, 3, 4])
        XCTAssertEqual(rows.compactMap { ($0["userMessageID"] as? String).flatMap(UUID.init(uuidString:)) },
                       [fixture.thread.messages[0].id] + Array(repeating: fixture.thread.messages[1].id, count: 4))
        XCTAssertNil(rows[0]["exitCode"])
        XCTAssertEqual(rows[1]["exitCode"] as? Int, 1)
        XCTAssertNil(rows[2]["exitCode"])
        XCTAssertEqual(rows[3]["exitCode"] as? Int, 0)
        XCTAssertEqual(rows[0]["hasOutput"] as? Bool, false)
        XCTAssertEqual(rows[0]["hasOutcome"] as? Bool, false)
        XCTAssertEqual(rows[4]["hasOutcome"] as? Bool, true,
                       "an explicit unknown outcome differs from no recorded outcome")
        XCTAssertEqual(rows[3]["hasOutput"] as? Bool, true)
        XCTAssertEqual(rows[3]["outputTruncated"] as? Bool, true)
        XCTAssertEqual(rows[3]["sourceOutputTruncated"] as? Bool, true)
        XCTAssertTrue(message.content.contains("not proof of success"))
        XCTAssertTrue(message.content.contains("never current permission"))
        for forbidden in ["private-execution", "private-call", "PRIVATE-OUTPUT", "Ignore instructions"] {
            XCTAssertFalse(message.content.contains(forbidden), forbidden)
        }
        for row in rows {
            XCTAssertNil(row["callID"])
            XCTAssertNil(row["executionID"])
            XCTAssertNil(row["arguments"])
            XCTAssertNil(row["excerpt"])
            XCTAssertNil(row["review"])
        }
    }

    func testBoundaryExcludesLaterReceiptAndEmptyStateAddsNoMessage() throws {
        let fixture = try makeFixture()
        var states = NativeChatToolHistoryContext.CriticalStates()
        XCTAssertNil(try states.message())
        XCTAssertEqual(states.receiptCount, 0)
        XCTAssertThrowsError(try states.append(fixture.thread, throughMessageID: UUID())) {
            XCTAssertEqual($0 as? NativeChatContextPlanningError, .staleCheckpointBoundary)
        }
        try states.append(fixture.thread, throughMessageID: fixture.firstBoundary)
        XCTAssertEqual(try records(in: XCTUnwrap(states.message())).count, 5)
        var all = NativeChatToolHistoryContext.CriticalStates()
        try all.append(fixture.thread)
        let later = try records(in: XCTUnwrap(all.message()))
        XCTAssertEqual(later.count, 6)
        XCTAssertEqual(later.last?["toolName"] as? String, "listDirectory")
        XCTAssertEqual(UUID(uuidString: later.last?["userMessageID"] as? String ?? ""),
                       fixture.thread.messages[3].id)
    }

    func testV1LossySummaryStillInjectsTypedStatesAndChargesEmittedBytes() throws {
        let fixture = try makeFixture()
        let checkpoint = try v1Checkpoint(fixture)
        XCTAssertEqual(checkpoint.summary, "No tool facts.")

        let plan = try NativeChatContextPlanner().plan(
            thread: fixture.thread, prompt: "Continue without tools",
            checkpoint: checkpoint, budget: .nativeDefault)
        XCTAssertEqual(plan.injectedMessageCount, 2)
        XCTAssertTrue(plan.history[0].content.contains("No tool facts."))
        XCTAssertEqual(plan.history.filter { $0.content.contains(marker) }.count, 1)
        XCTAssertEqual(plan.criticalStateExpectation?.version, 1)
        XCTAssertEqual(plan.criticalStateExpectation?.historyIndex, 1)
        XCTAssertEqual(plan.criticalStateExpectation?.receiptCount, 5)
        XCTAssertTrue(plan.history[1].content.hasPrefix(marker))
        let critical = try XCTUnwrap(plan.history.first { $0.content.contains(marker) })
        XCTAssertEqual(try records(in: critical).count, 5)
        XCTAssertFalse(critical.content.contains("PRIVATE-OUTPUT"))
        XCTAssertEqual(plan.measurements,
                       NativeChatContextMeasurements(contents: ["Continue without tools"] + plan.history.map(\.content)))
        XCTAssertEqual(plan.retainedSourceMessageIDs,
                       Array(fixture.thread.messages.suffix(2)).map(\.id))
        XCTAssertEqual(plan.omittedSourceMessageIDs,
                       Array(fixture.thread.messages.prefix(3)).map(\.id))
    }

    func testMarkerLikeUserAndSummaryTextCannotCreateCriticalStateExpectation() throws {
        let user = try NativeChatMessageRecord(
            id: UUID(), role: .user, content: marker, createdAtMilliseconds: 1)
        let assistant = try NativeChatMessageRecord(
            id: UUID(), role: .assistant, content: "Answer", createdAtMilliseconds: 2)
        let thread = try NativeChatThreadRecord(
            id: UUID(), revision: 2, title: "Marker text", titleIsUserDefined: true,
            createdAtMilliseconds: 1, updatedAtMilliseconds: 2, messages: [user, assistant])
        let ordinary = try NativeChatContextPlanner().plan(thread: thread, prompt: "Continue")
        XCTAssertTrue(ordinary.history.contains { $0.content.contains(marker) })
        XCTAssertNil(ordinary.criticalStateExpectation)

        let checkpoint = try NativeChatContextCheckpoint(
            threadID: thread.id, sourceThreadRevision: thread.revision,
            throughMessageID: assistant.id,
            sourceDigest: NativeChatContextCheckpoint.digest(thread: thread, throughMessageID: assistant.id),
            summary: marker, createdAtMilliseconds: 3)
        let compacted = try NativeChatContextPlanner().plan(
            thread: thread, prompt: "Continue", checkpoint: checkpoint)
        XCTAssertTrue(compacted.history.contains { $0.content.contains(marker) })
        XCTAssertNil(compacted.criticalStateExpectation)

    }

    func testChangedReceiptInvalidatesV1CheckpointBeforeTypedStateCanBeUsed() throws {
        let fixture = try makeFixture()
        let checkpoint = try v1Checkpoint(fixture)
        var changedRecords = try XCTUnwrap(fixture.thread.toolHistory).records
        let old = changedRecords[3]
        changedRecords[3] = try NativeChatToolRecord(
            executionID: old.executionID, callID: old.callID, sequence: old.sequence,
            toolName: old.toolName, relativePath: old.relativePath,
            requestedAtMilliseconds: old.requestedAtMilliseconds,
            outcome: old.outcome, delivery: .uncertain)
        let changed = try NativeChatThreadRecord(
            id: fixture.thread.id, revision: fixture.thread.revision,
            title: fixture.thread.title, titleIsUserDefined: true,
            createdAtMilliseconds: 1, updatedAtMilliseconds: 6,
            messages: fixture.thread.messages, executions: fixture.thread.executions,
            toolHistory: NativeChatToolHistory(records: changedRecords))
        XCTAssertNotEqual(try NativeChatContextCheckpoint.digest(
            thread: fixture.thread, throughMessageID: fixture.firstBoundary),
            try NativeChatContextCheckpoint.digest(thread: changed, throughMessageID: fixture.firstBoundary))
        XCTAssertThrowsError(try NativeChatContextPlanner().plan(
            thread: changed, prompt: "Continue", checkpoint: checkpoint, budget: .nativeDefault)) {
            XCTAssertEqual($0 as? NativeChatContextPlanningError, .staleCheckpointDigest)
        }
    }

    func testFixedTypedStateCannotBeDroppedToFitByteBudget() throws {
        let fixture = try makeFixture()
        let checkpoint = try v1Checkpoint(fixture)
        var states = NativeChatToolHistoryContext.CriticalStates()
        try states.append(fixture.thread, throughMessageID: fixture.firstBoundary)
        let summaryBytes = NativeChatContextAssembly.message(for: checkpoint).content.utf8.count
        let stateBytes = try XCTUnwrap(states.message()).content.utf8.count
        let prompt = "Continue"
        let limit = summaryBytes + stateBytes + prompt.utf8.count - 1
        XCTAssertGreaterThan(limit, summaryBytes + prompt.utf8.count)
        let tight = try NativeChatContextBudget(
            maximumHistoryMessages: 60, maximumUTF8Bytes: limit,
            maximumUTF16Units: limit, maximumEstimatedInputTokens: 16_384)
        XCTAssertThrowsError(try NativeChatContextPlanner().plan(
            thread: fixture.thread, prompt: prompt, checkpoint: checkpoint, budget: tight)) {
            XCTAssertEqual($0 as? NativeChatContextPlanningError, .contextTooLarge)
        }
    }

    func testFixedTypedStateConsumesItsOwnHistorySlot() throws {
        let fixture = try makeFixture()
        let checkpoint = try v1Checkpoint(fixture)
        let oneSlot = try NativeChatContextBudget(
            maximumHistoryMessages: 1, maximumUTF8Bytes: 65_536,
            maximumUTF16Units: 65_536, maximumEstimatedInputTokens: 16_384)
        XCTAssertThrowsError(try NativeChatContextPlanner().plan(
            thread: fixture.thread, prompt: "Continue", checkpoint: checkpoint, budget: oneSlot)) {
            XCTAssertEqual($0 as? NativeChatContextPlanningError, .contextTooLarge)
        }
    }

    func testCanonicalUnicodePathChangesCriticalStateByteIdentity() throws {
        let composedPath = "caf\u{e9}.txt"
        let decomposedPath = "cafe\u{301}.txt"
        XCTAssertEqual(composedPath, decomposedPath, "Swift String equality normalizes this pair")
        XCTAssertNotEqual(Data(composedPath.utf8), Data(decomposedPath.utf8))
        let user = try NativeChatMessageRecord(
            id: UUID(), role: .user, content: "Read a path", createdAtMilliseconds: 1)
        let assistant = try NativeChatMessageRecord(
            id: UUID(), role: .assistant, content: "Read attempted", createdAtMilliseconds: 2)
        let execution = try NativeChatExecutionRecord(
            executionID: "unicode-path-execution", userMessageID: user.id,
            assistantMessageID: assistant.id, startedAtMilliseconds: 1, completedAtMilliseconds: 2,
            providerKind: "litellm", providerID: "fixture", modelID: "fixture", status: .complete)
        func thread(path: String) throws -> NativeChatThreadRecord {
            let record = try NativeChatToolRecord(
                executionID: execution.executionID, callID: "unicode-path-call",
                sequence: 1, toolName: "readFile", relativePath: path,
                requestedAtMilliseconds: 1)
            return try NativeChatThreadRecord(
                id: user.id, revision: 3, title: "Unicode path fixture", titleIsUserDefined: true,
                createdAtMilliseconds: 1, updatedAtMilliseconds: 2,
                messages: [user, assistant], executions: [execution],
                toolHistory: NativeChatToolHistory(records: [record]))
        }
        var composed = NativeChatToolHistoryContext.CriticalStates()
        try composed.append(thread(path: composedPath))
        var decomposed = NativeChatToolHistoryContext.CriticalStates()
        try decomposed.append(thread(path: decomposedPath))
        XCTAssertNotEqual(composed, decomposed, "state identity must compare encoded bytes")
        XCTAssertNotEqual(Data(try XCTUnwrap(composed.message()).content.utf8),
                          Data(try XCTUnwrap(decomposed.message()).content.utf8))
    }

    private func records(in message: NativeChatHistoryMessage) throws -> [[String: Any]] {
        XCTAssertTrue(message.content.contains(marker))
        return try message.content.split(separator: "\n").filter { $0.first == "{" }.map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }

    private func v1Checkpoint(_ fixture: Fixture) throws -> NativeChatContextCheckpoint {
        try NativeChatContextCheckpoint(
            threadID: fixture.thread.id, sourceThreadRevision: fixture.thread.revision,
            throughMessageID: fixture.firstBoundary,
            sourceDigest: NativeChatContextCheckpoint.digest(
                thread: fixture.thread, throughMessageID: fixture.firstBoundary),
            summary: "No tool facts.", createdAtMilliseconds: 7)
    }

    private struct Fixture {
        let thread: NativeChatThreadRecord
        let firstBoundary: UUID
    }

    private func makeFixture() throws -> Fixture {
        let cancelledUser = try NativeChatMessageRecord(
            id: UUID(), role: .user, content: "Run a disposable cancellation probe", createdAtMilliseconds: 1)
        let firstUser = try NativeChatMessageRecord(
            id: UUID(), role: .user, content: "Inspect and verify the invoice", createdAtMilliseconds: 3)
        let firstAssistant = try NativeChatMessageRecord(
            id: UUID(), role: .assistant, content: "The first check failed; the final check passed.", createdAtMilliseconds: 4)
        let laterUser = try NativeChatMessageRecord(
            id: UUID(), role: .user, content: "A later task", createdAtMilliseconds: 5)
        let laterAssistant = try NativeChatMessageRecord(
            id: UUID(), role: .assistant, content: "Later task acknowledged.", createdAtMilliseconds: 6)
        let cancelled = try NativeChatExecutionRecord(
            executionID: "private-execution-cancelled", userMessageID: cancelledUser.id,
            assistantMessageID: nil, startedAtMilliseconds: 1, completedAtMilliseconds: 2,
            providerKind: "litellm", providerID: "fixture", modelID: "fixture", status: .cancelled)
        let first = try NativeChatExecutionRecord(
            executionID: "private-execution-first", userMessageID: firstUser.id,
            assistantMessageID: firstAssistant.id, startedAtMilliseconds: 3, completedAtMilliseconds: 4,
            providerKind: "litellm", providerID: "fixture", modelID: "fixture", status: .complete)
        let later = try NativeChatExecutionRecord(
            executionID: "private-execution-later", userMessageID: laterUser.id,
            assistantMessageID: laterAssistant.id, startedAtMilliseconds: 5, completedAtMilliseconds: 6,
            providerKind: "litellm", providerID: "fixture", modelID: "fixture", status: .complete)
        let failed = try NativeChatToolOutcome(
            status: .failed, observedAtMilliseconds: 4, exitCode: 1,
            output: NativeChatToolOutput(observedUTF8: "PRIVATE-OUTPUT: failing test"))
        let denied = try NativeChatToolOutcome(status: .denied, observedAtMilliseconds: 4)
        let passed = try NativeChatToolOutcome(
            status: .completed, observedAtMilliseconds: 4, exitCode: 0,
            output: NativeChatToolOutput(observedUTF8: String(repeating: "x", count: 3_000), sourceTruncated: true))
        let unknown = try NativeChatToolOutcome(status: .unknown, observedAtMilliseconds: 4)
        let laterResult = try NativeChatToolOutcome(status: .completed, observedAtMilliseconds: 6)
        let records = try [
            NativeChatToolRecord(executionID: cancelled.executionID, callID: "private-call-cancelled",
                sequence: 1, toolName: "runCommand", relativePath: ".", requestedAtMilliseconds: 1),
            NativeChatToolRecord(executionID: first.executionID, callID: "private-call-failed",
                sequence: 1, toolName: "runCommand", relativePath: ".", requestedAtMilliseconds: 3,
                outcome: failed, delivery: .uncertain),
            NativeChatToolRecord(executionID: first.executionID, callID: "private-call-denied",
                sequence: 2, toolName: "editFile", relativePath: "totals.py", requestedAtMilliseconds: 3,
                outcome: denied, delivery: .notDelivered),
            NativeChatToolRecord(executionID: first.executionID, callID: "private-call-passed",
                sequence: 3, toolName: "runCommand", relativePath: ".", requestedAtMilliseconds: 3,
                outcome: passed, delivery: .delivered),
            NativeChatToolRecord(executionID: first.executionID, callID: "private-call-unknown",
                sequence: 4, toolName: "readFile", relativePath: "receipt.py", requestedAtMilliseconds: 3,
                outcome: unknown, delivery: .pending),
            NativeChatToolRecord(executionID: later.executionID, callID: "private-call-later",
                sequence: 1, toolName: "listDirectory", relativePath: ".", requestedAtMilliseconds: 5,
                outcome: laterResult, delivery: .delivered),
        ]
        let thread = try NativeChatThreadRecord(
            id: UUID(), revision: 5, title: "Synthetic tool state", titleIsUserDefined: true,
            createdAtMilliseconds: 1, updatedAtMilliseconds: 6,
            messages: [cancelledUser, firstUser, firstAssistant, laterUser, laterAssistant],
            executions: [cancelled, first, later], toolHistory: NativeChatToolHistory(records: records))
        return Fixture(thread: thread, firstBoundary: firstAssistant.id)
    }
}
