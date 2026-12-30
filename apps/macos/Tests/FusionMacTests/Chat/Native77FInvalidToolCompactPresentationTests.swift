import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class Native77FInvalidToolCompactPresentationTests: XCTestCase {
    func test77FOneFailedToolPromptOffersRetryWithoutManualCompact() throws {
        for code: NativeChatExecutionFailureCode in [.toolArgumentsInvalid, .toolInvalidStreak] {
            let prompt = try NativeChatMessageRecord(role: .user, content: "Synthetic failed tool request",
                createdAt: Date(timeIntervalSince1970: 0.001))
            let execution = try NativeChatExecutionRecord(executionID: "fixture-failed-tool",
                userMessageID: prompt.id, startedAtMilliseconds: 1, completedAtMilliseconds: 2,
                providerKind: "litellm", providerID: "synthetic", modelID: "fixture-model",
                status: .error, failureCode: code)
            let thread = try NativeChatThreadRecord(id: UUID(), revision: 1,
                title: "Synthetic failed tool request", titleIsUserDefined: false,
                createdAtMilliseconds: 0, updatedAtMilliseconds: 2,
                messages: [prompt], executions: [execution])

            let hasContent = ChatCompactionEligibility.hasContent(thread: thread, checkpointMessageID: nil)
            XCTAssertTrue(hasContent,
                "The latest invalid tool request is an uncovered compactable source")
            XCTAssertFalse(ChatCompactionEligibility.hasContent(thread: thread, checkpointMessageID: prompt.id),
                "A checkpoint through the failed prompt removes that source")
            let terminal = try XCTUnwrap(NativeChatTranscriptPresenter.items(for: thread).compactMap { item in
                if case .terminal(_, let presentation) = item { return presentation }
                return nil
            }.first)
            XCTAssertTrue(terminal.isRetryEligible)
            XCTAssertFalse(ChatCompactionEligibility.canOfferManualCompact(
                thread: thread, checkpointMessageID: nil, provider: .litellm,
                historyTokens: 40, capacity: 8_192),
                "An invalid tool call should offer Retry instead of Compact in a short chat")
            let archivedCheckpoint = ChatCompactionEligibility.checkpointInLoadedTail(
                UUID(), coveredMessages: 60, totalMessages: 61, loadedMessages: thread.messages.count)
            XCTAssertTrue(ChatCompactionEligibility.canOfferManualCompact(
                thread: thread, checkpointMessageID: archivedCheckpoint, provider: .litellm,
                historyTokens: 6_000, capacity: 8_192),
                "Measured context pressure in a long chat still offers Compact")
            XCTAssertFalse(ChatCompactionEligibility.canOfferManualCompact(
                thread: thread, checkpointMessageID: prompt.id, provider: .litellm,
                historyTokens: nil, capacity: nil))
            XCTAssertFalse(ChatCompactionEligibility.canOfferManualCompact(
                thread: thread, checkpointMessageID: nil, provider: .codex,
                historyTokens: nil, capacity: nil),
                "Subscription routes never gain native Compact")
            XCTAssertFalse(ChatCompactionEligibility.canOfferManualCompact(
                thread: nil, checkpointMessageID: nil, provider: .litellm,
                historyTokens: nil, capacity: nil),
                "Switching away from the failed thread removes its offer")
        }
    }

    func test77FLatestAttemptAndUnrelatedFailureClearInvalidToolOffer() throws {
        let first = try NativeChatMessageRecord(role: .user, content: "Failed tool request",
            createdAt: Date(timeIntervalSince1970: 0.001))
        let next = try NativeChatMessageRecord(role: .user, content: "A new attempt",
            createdAt: Date(timeIntervalSince1970: 0.003))
        let failed = try NativeChatExecutionRecord(executionID: "fixture-failed-tool",
            userMessageID: first.id, startedAtMilliseconds: 1, completedAtMilliseconds: 2,
            providerKind: "litellm", providerID: "synthetic", modelID: "fixture-model",
            status: .error, failureCode: .toolInvalidStreak)
        let running = try NativeChatExecutionRecord(executionID: "fixture-new-attempt",
            userMessageID: next.id, startedAtMilliseconds: 4,
            providerKind: "litellm", providerID: "synthetic", modelID: "fixture-model",
            status: .running)
        let newerThread = try NativeChatThreadRecord(id: UUID(), revision: 1,
            title: "Synthetic new attempt", titleIsUserDefined: false,
            createdAtMilliseconds: 0, updatedAtMilliseconds: 4,
            messages: [first, next], executions: [failed, running])
        XCTAssertFalse(ChatCompactionEligibility.hasLatestInvalidToolFailure(
            thread: newerThread, checkpointMessageID: nil))
        XCTAssertFalse(ChatCompactionEligibility.canOfferManualCompact(
            thread: newerThread, checkpointMessageID: nil, provider: .litellm,
            historyTokens: nil, capacity: nil))

        let unrelated = try NativeChatExecutionRecord(executionID: "fixture-unrelated-failure",
            userMessageID: first.id, startedAtMilliseconds: 1, completedAtMilliseconds: 2,
            providerKind: "litellm", providerID: "synthetic", modelID: "fixture-model",
            status: .error, failureCode: .providerFailure)
        let unrelatedThread = try NativeChatThreadRecord(id: UUID(), revision: 1,
            title: "Synthetic unrelated failure", titleIsUserDefined: false,
            createdAtMilliseconds: 0, updatedAtMilliseconds: 2,
            messages: [first], executions: [unrelated])
        XCTAssertFalse(ChatCompactionEligibility.hasContent(thread: unrelatedThread, checkpointMessageID: nil))
        XCTAssertFalse(ChatCompactionEligibility.canOfferManualCompact(
            thread: unrelatedThread, checkpointMessageID: nil, provider: .litellm,
            historyTokens: nil, capacity: nil))
    }
}
