import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeChatSummaryPrefixTargetBoundaryTests: XCTestCase {
    private let planner = NativeChatSummaryPrefixPlanner()

    func testExactTargetStopsAtRequestedCompleteBoundary() throws {
        let thread = try fixture(count: 8)

        let plan = try XCTUnwrap(planner.plan(
            thread: thread,
            targetThroughMessageID: thread.messages[3].id,
            budget: .nativeDefault
        ))

        XCTAssertEqual(plan.throughMessageID, thread.messages[3].id)
        XCTAssertEqual(plan.newlyCoveredMessageIDs, Array(thread.messages.prefix(4)).map(\.id))
        XCTAssertEqual(plan.history.map(\.content), Array(thread.messages.prefix(4)).map(\.content))
        XCTAssertEqual(
            plan.sourceDigest,
            try NativeChatContextCheckpoint.digest(
                thread: thread, throughMessageID: thread.messages[3].id
            )
        )
    }

    func testNilTargetPreservesLargestFittingPrefixSelection() throws {
        let limit = NativeRuntimeProtocolV1.maximumHistoryMessages
        let thread = try fixture(count: limit + 10)

        let plan = try XCTUnwrap(planner.plan(
            thread: thread, targetThroughMessageID: nil, budget: .nativeDefault
        ))

        XCTAssertEqual(plan.throughMessageID, thread.messages[limit - 1].id)
        XCTAssertEqual(plan.newlyCoveredMessageIDs, Array(thread.messages.prefix(limit)).map(\.id))
    }

    func testTargetThatDoesNotFitRefusesInsteadOfReturningEarlierBoundary() throws {
        let thread = try fixture(count: 4)

        XCTAssertThrowsError(try planner.plan(
            thread: thread,
            targetThroughMessageID: thread.messages[3].id,
            budget: budget(slots: 2)
        )) {
            XCTAssertEqual($0 as? NativeChatContextPlanningError, .contextTooLarge)
        }
    }

    func testTargetAfterPreviousCheckpointCoversExactContinuousGap() throws {
        let thread = try fixture(count: 8)
        let first = try XCTUnwrap(planner.plan(
            thread: thread,
            targetThroughMessageID: thread.messages[1].id,
            budget: .nativeDefault
        ))
        let checkpoint = try first.checkpoint(
            summary: "First turn summary", finishReason: "stop", createdAtMilliseconds: 20
        )

        let plan = try XCTUnwrap(planner.plan(
            thread: thread,
            previousCheckpoint: checkpoint,
            targetThroughMessageID: thread.messages[5].id,
            budget: .nativeDefault
        ))

        XCTAssertEqual(plan.throughMessageID, thread.messages[5].id)
        XCTAssertEqual(plan.newlyCoveredMessageIDs, Array(thread.messages[2...5]).map(\.id))
        XCTAssertEqual(plan.history.first, NativeChatContextAssembly.message(for: checkpoint))
        XCTAssertEqual(
            Array(plan.history.dropFirst()).map(\.content),
            Array(thread.messages[2...5]).map(\.content)
        )
    }

    func testMissingUserProtectedAndAlreadyCoveredTargetsAreStale() throws {
        let thread = try fixture(count: 5)
        let first = try XCTUnwrap(planner.plan(
            thread: thread,
            targetThroughMessageID: thread.messages[1].id,
            budget: .nativeDefault
        ))
        let checkpoint = try first.checkpoint(
            summary: "First turn summary", finishReason: "stop", createdAtMilliseconds: 20
        )

        for target in [UUID(), thread.messages[0].id] {
            assertStale(try planner.plan(
                thread: thread, targetThroughMessageID: target, budget: .nativeDefault
            ))
        }
        assertStale(try planner.plan(
            thread: thread,
            previousCheckpoint: checkpoint,
            targetThroughMessageID: checkpoint.throughMessageID,
            budget: .nativeDefault
        ))
        assertStale(try planner.plan(
            thread: thread,
            excludingPromptMessageID: thread.messages[4].id,
            targetThroughMessageID: thread.messages[4].id,
            budget: .nativeDefault
        ))
    }

    func testTargetBeforeProtectedPromptSucceedsWithoutIncludingPrompt() throws {
        let thread = try fixture(count: 5)

        let plan = try XCTUnwrap(planner.plan(
            thread: thread,
            excludingPromptMessageID: thread.messages[4].id,
            targetThroughMessageID: thread.messages[3].id,
            budget: .nativeDefault
        ))

        XCTAssertEqual(plan.throughMessageID, thread.messages[3].id)
        XCTAssertEqual(plan.newlyCoveredMessageIDs, Array(thread.messages.prefix(4)).map(\.id))
        XCTAssertFalse(plan.history.contains { $0.content == thread.messages[4].content })
    }

    func testTargetCannotSplitInterleavedCompletedExecutionPairs() throws {
        let messages = try [
            message(.user, "question one", 1),
            message(.user, "question two", 2),
            message(.assistant, "answer one", 3),
            message(.assistant, "answer two", 4),
        ]
        let executions = try [(0, 2), (1, 3)].map { pair in
            try NativeChatExecutionRecord(
                executionID: UUID().uuidString.lowercased(),
                userMessageID: messages[pair.0].id,
                assistantMessageID: messages[pair.1].id,
                startedAtMilliseconds: Int64(pair.0 + 1),
                completedAtMilliseconds: Int64(pair.1 + 1),
                providerKind: "ollama", providerID: "local", modelID: "fixture",
                status: .complete
            )
        }
        let thread = try NativeChatThreadRecord(
            id: UUID(), revision: 5, title: "Interleaved", titleIsUserDefined: true,
            createdAtMilliseconds: 0, updatedAtMilliseconds: 5,
            messages: messages, executions: executions
        )

        assertStale(try planner.plan(
            thread: thread,
            targetThroughMessageID: messages[2].id,
            budget: .nativeDefault
        ))
        let plan = try XCTUnwrap(planner.plan(
            thread: thread,
            targetThroughMessageID: messages[3].id,
            budget: .nativeDefault
        ))
        XCTAssertEqual(plan.newlyCoveredMessageIDs, messages.map(\.id))
    }

    private func assertStale(
        _ expression: @autoclosure () throws -> NativeChatSummaryPrefixPlanner.Plan?,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try expression(), file: file, line: line) {
            XCTAssertEqual(
                $0 as? NativeChatContextPlanningError,
                .staleCheckpointBoundary,
                file: file,
                line: line
            )
        }
    }

    private func budget(slots: Int) throws -> NativeChatContextBudget {
        try .init(
            maximumHistoryMessages: slots,
            maximumUTF8Bytes: 65_536,
            maximumUTF16Units: 65_536,
            maximumEstimatedInputTokens: 16_384
        )
    }

    private func message(
        _ role: NativeChatMessageRole,
        _ content: String,
        _ time: Int64
    ) throws -> NativeChatMessageRecord {
        try .init(id: UUID(), role: role, content: content, createdAtMilliseconds: time)
    }

    private func fixture(count: Int) throws -> NativeChatThreadRecord {
        try fixture(messages: (0..<count).map {
            try message($0.isMultiple(of: 2) ? .user : .assistant, "message-\($0)", Int64($0 + 1))
        })
    }

    private func fixture(messages: [NativeChatMessageRecord]) throws -> NativeChatThreadRecord {
        try .init(
            id: UUID(), revision: 100, title: "Target fixture", titleIsUserDefined: true,
            createdAtMilliseconds: 0,
            updatedAtMilliseconds: max(1, messages.last?.createdAtMilliseconds ?? 1),
            messages: messages
        )
    }
}
