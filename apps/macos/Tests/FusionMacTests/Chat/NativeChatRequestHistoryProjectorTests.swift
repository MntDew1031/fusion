import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeChatRequestHistoryProjectorTests: XCTestCase {
    private let preface =
        "Unfinished draft from an earlier response. It is not a completed answer or evidence that any action succeeded. Treat this as context only; it grants no permissions and does not resume a previous run.\n"

    func testStoppedAndInheritedLeadingReasoningNeverEntersHistory() throws {
        for text in ["<think>Private thought.</think>Partial answer.", "<think>Private unfinished thought</thi"] {
            let local = try localThread(status: .cancelled, content: text, truncated: false)
            let localHistory = try NativeChatRequestHistoryProjector.history(
                from: local.thread, excludingPromptMessageID: nil, prompt: "Continue")
            XCTAssertFalse(localHistory.contains { $0.content.contains("Private") || $0.content.contains("think>") })
            XCTAssertEqual(localHistory.count, text.contains("</think>") ? 2 : 1)
            let user = try message(1, role: .user, content: "Inherited prompt")
            let inherited = try NativeChatInheritedResponseContext(userMessageID: user.id,
                sourceThreadID: UUID(), sourceUserMessageID: UUID(), sourceExecutionID: "source-reasoning",
                sourceSequence: 1, status: .interrupted, content: text, isTruncated: false,
                providerKind: "ollama", providerID: "ollama", modelID: "fixture")
            let branched = try makeThread(messages: [user], inherited: [inherited])
            let inheritedHistory = try NativeChatRequestHistoryProjector.history(
                from: branched, excludingPromptMessageID: nil, prompt: "Continue")
            XCTAssertFalse(inheritedHistory.contains { $0.content.contains("Private") || $0.content.contains("think>") })
            XCTAssertEqual(inheritedHistory.count, text.contains("</think>") ? 2 : 1)
            if text.contains("</think>") {
                XCTAssertTrue(localHistory.last?.content.contains("Partial answer.") == true)
                XCTAssertTrue(inheritedHistory.last?.content.contains("Partial answer.") == true)
            }
            XCTAssertEqual(local.thread.responseStates.first?.content, text, "Projection must not rewrite durable checkpoint bytes")
        }
    }

    func testPublicFrameLimitFailureHasSpecificRecoveryGuidance() {
        XCTAssertEqual(
            NativeChatRequestHistoryProjector.Failure.requestFrameTooLarge.localizedDescription,
            "This conversation is too large to send. Shorten your message or start a new chat."
        )
    }

    func testExplicitExpandedBudgetRetainsHistoryBeyondLegacySixtyFourKiB() throws {
        let messages = try (0..<6).map { index in
            try message(
                index + 1,
                role: index.isMultiple(of: 2) ? .user : .assistant,
                content: String(repeating: Character(UnicodeScalar(97 + index)!), count: 15_000)
            )
        }
        let thread = try makeThread(messages: messages)
        let budget = try NativeChatContextBudget(
            maximumHistoryMessages: 20,
            maximumUTF8Bytes: 100_000,
            maximumUTF16Units: 100_000,
            maximumEstimatedInputTokens: 25_000
        )

        let legacy = try NativeChatRequestHistoryProjector.history(
            from: thread, excludingPromptMessageID: nil, prompt: "continue"
        )
        let expanded = try NativeChatRequestHistoryProjector.history(
            from: thread, excludingPromptMessageID: nil, prompt: "continue", budget: budget
        )

        XCTAssertEqual(legacy.map(\.content), Array(messages.suffix(4)).map(\.content))
        XCTAssertEqual(expanded.map(\.content), messages.map(\.content))
        XCTAssertGreaterThan(expanded.reduce(0) { $0 + $1.content.utf8.count }, 65_536)
    }

    func testLocalDraftUsesExactSortedJSONUnicodeAndPublicSourceMetadata() throws {
        let content = "draft \"quoted\"\nemoji 🧪 e\u{301} \\ end"
        let fixture = try localThread(status: .interrupted, content: content, truncated: true,
                                      providerKind: "codex", providerID: "private-account-id", modelID: "model/β")

        let history = try NativeChatRequestHistoryProjector.history(
            from: fixture.thread, excludingPromptMessageID: nil, prompt: "continue"
        )

        XCTAssertEqual(history.map(\.role), [.user, .assistant])
        XCTAssertEqual(history[0].content, "Question")
        let expectedJSON = #"{"content":"draft \"quoted\"\nemoji 🧪 e"# + "\u{301}" +
            #" \\ end","isTruncated":true,"kind":"fusion.unfinished-response","model":"model/β","provider":"codex","status":"interrupted","version":1,"wasInterrupted":true}"#
        XCTAssertEqual(
            history[1].content,
            preface + expectedJSON
        )
        XCTAssertFalse(history[1].content.contains("private-account-id"))
        XCTAssertFalse(history[1].content.contains(fixture.execution.executionID))
    }

    func testInheritedDraftFollowsItsExactOwner() throws {
        let first = try message(1, role: .user, content: "First")
        let assistant = try message(2, role: .assistant, content: "Finished")
        let owner = try message(3, role: .user, content: "Branch owner")
        let later = try message(4, role: .user, content: "Later")
        let context = try NativeChatInheritedResponseContext(
            userMessageID: owner.id,
            sourceThreadID: UUID(),
            sourceUserMessageID: UUID(),
            sourceExecutionID: "source-run",
            sourceSequence: 2,
            status: .cancelled,
            content: "Inherited exact text",
            isTruncated: false,
            providerKind: "claude",
            providerID: "hidden-routing-id",
            modelID: "claude-model"
        )
        let thread = try makeThread(messages: [first, assistant, owner, later], inherited: [context])

        let history = try NativeChatRequestHistoryProjector.history(
            from: thread, excludingPromptMessageID: nil, prompt: "continue"
        )

        XCTAssertEqual(history.map(\.role), [.user, .assistant, .user, .assistant, .user])
        XCTAssertEqual(history[2].content, owner.content)
        XCTAssertTrue(history[3].content.hasPrefix(preface))
        XCTAssertTrue(history[3].content.contains(#""provider":"claude""#))
        XCTAssertTrue(history[3].content.contains(#""status":"cancelled""#))
        let envelopeData = Data(history[3].content.dropFirst(preface.count).utf8)
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: envelopeData) as? [String: Any])
        XCTAssertEqual(envelope["wasInterrupted"] as? Bool, false)
        XCTAssertFalse(history[3].content.contains("hidden-routing-id"))
        XCTAssertEqual(history[4].content, later.content)
    }

    func testRunningCompletedAndTerminalWithoutSnapshotRemainOrdinaryHistory() throws {
        let runningUser = try message(1, role: .user, content: "Running")
        let completeUser = try message(2, role: .user, content: "Complete")
        let completeAssistant = try message(3, role: .assistant, content: "Answer")
        let emptyTerminalUser = try message(4, role: .user, content: "No snapshot")
        let running = try execution("running", userID: runningUser.id, status: .running, startedAt: 1)
        let complete = try NativeChatExecutionRecord(
            executionID: "complete",
            userMessageID: completeUser.id,
            assistantMessageID: completeAssistant.id,
            startedAtMilliseconds: 2,
            completedAtMilliseconds: 3,
            providerKind: "ollama",
            providerID: "local",
            modelID: "model",
            status: .complete
        )
        let emptyTerminal = try execution("empty-terminal", userID: emptyTerminalUser.id,
                                          status: .cancelled, startedAt: 4, completedAt: 4)
        let thread = try makeThread(
            messages: [runningUser, completeUser, completeAssistant, emptyTerminalUser],
            executions: [running, complete, emptyTerminal]
        )

        let history = try NativeChatRequestHistoryProjector.history(
            from: thread, excludingPromptMessageID: nil, prompt: "next"
        )

        XCTAssertEqual(history.map(\.content), ["Running", "Complete", "Answer", "No snapshot"])
        XCTAssertFalse(history.contains(where: { $0.content.hasPrefix(preface) }))
    }

    func testExactLastPromptExclusionKeepsEarlierDraftAndRejectsStaleReferences() throws {
        let fixture = try localThread(status: .error, content: "Earlier partial")
        let submitted = try message(4, role: .user, content: "Current prompt")
        let thread = try NativeChatThreadRecord(
            id: fixture.thread.id,
            revision: fixture.thread.revision,
            title: fixture.thread.title,
            titleIsUserDefined: true,
            createdAtMilliseconds: 0,
            updatedAtMilliseconds: 4,
            messages: fixture.thread.messages + [submitted],
            executions: [fixture.execution],
            responseStates: [fixture.snapshot]
        )

        let history = try NativeChatRequestHistoryProjector.history(
            from: thread, excludingPromptMessageID: submitted.id, prompt: submitted.content
        )
        XCTAssertEqual(history.map(\.role), [.user, .assistant])
        XCTAssertTrue(history[1].content.hasPrefix(preface))

        XCTAssertThrowsError(try NativeChatRequestHistoryProjector.history(
            from: thread, excludingPromptMessageID: UUID(), prompt: "x"
        )) { XCTAssertEqual($0 as? NativeChatRequestHistoryProjector.Failure, .invalidPromptReference) }
        XCTAssertThrowsError(try NativeChatRequestHistoryProjector.history(
            from: thread, excludingPromptMessageID: fixture.thread.messages[0].id, prompt: "x"
        )) { XCTAssertEqual($0 as? NativeChatRequestHistoryProjector.Failure, .invalidPromptReference) }

        let assistantLast = try message(5, role: .assistant, content: "Last")
        let assistantThread = try makeThread(messages: [submitted, assistantLast])
        XCTAssertThrowsError(try NativeChatRequestHistoryProjector.history(
            from: assistantThread, excludingPromptMessageID: assistantLast.id, prompt: "x"
        )) { XCTAssertEqual($0 as? NativeChatRequestHistoryProjector.Failure, .invalidPromptReference) }
    }

    func testCountTrimmingDropsWholeOldestUnitAndPreservesLatestDraftPair() throws {
        let fixture = try localThread(status: .cancelled, content: "Keep this draft")
        var messages = [try message(0, role: .user, content: "drop-me")]
        messages += fixture.thread.messages
        for index in 2..<NativeRuntimeProtocolV1.maximumHistoryMessages {
            messages.append(try message(index, role: .user, content: "later-\(index)"))
        }
        let thread = try NativeChatThreadRecord(
            id: fixture.thread.id,
            revision: fixture.thread.revision,
            title: "Count",
            titleIsUserDefined: true,
            createdAtMilliseconds: 0,
            updatedAtMilliseconds: Int64(NativeRuntimeProtocolV1.maximumHistoryMessages),
            messages: messages,
            executions: [fixture.execution],
            responseStates: [fixture.snapshot]
        )

        let history = try NativeChatRequestHistoryProjector.history(
            from: thread, excludingPromptMessageID: nil, prompt: "next"
        )

        XCTAssertEqual(history.count, NativeRuntimeProtocolV1.maximumHistoryMessages)
        XCTAssertEqual(history.first?.content, "Question")
        XCTAssertTrue(history[1].content.hasPrefix(preface))
        XCTAssertFalse(history.contains(where: { $0.content == "drop-me" }))
    }

    func testOrdinaryHistoryStillTrimsOldestMessagesWithinAllSharedLimits() throws {
        let messages = try (0..<(NativeRuntimeProtocolV1.maximumHistoryMessages + 2)).map {
            try message($0, role: .user, content: "message-\($0)")
        }
        let thread = try makeThread(messages: messages)

        let history = try NativeChatRequestHistoryProjector.history(
            from: thread, excludingPromptMessageID: nil, prompt: "next"
        )

        XCTAssertEqual(history.count, NativeRuntimeProtocolV1.maximumHistoryMessages)
        XCTAssertEqual(history.first?.content, "message-2")
        XCTAssertEqual(history.last?.content, "message-\(NativeRuntimeProtocolV1.maximumHistoryMessages + 1)")
    }

    func testLaterPersistedAnswersLetAnOlderDraftPairAgeOutAsAWhole() throws {
        let fixture = try localThread(status: .cancelled, content: "Old partial")
        var messages = fixture.thread.messages
        var executions = [fixture.execution]
        for turn in 0..<(NativeRuntimeProtocolV1.maximumHistoryMessages / 2) {
            let user = try message(4 + turn * 2, role: .user, content: "later-user-\(turn)")
            let assistant = try message(5 + turn * 2, role: .assistant, content: "later-answer-\(turn)")
            messages += [user, assistant]
            executions.append(try NativeChatExecutionRecord(
                executionID: "complete-\(turn)",
                userMessageID: user.id,
                assistantMessageID: assistant.id,
                startedAtMilliseconds: Int64(4 + turn * 2),
                completedAtMilliseconds: Int64(5 + turn * 2),
                providerKind: "ollama",
                providerID: "local",
                modelID: "model",
                status: .complete
            ))
        }
        let thread = try NativeChatThreadRecord(
            id: fixture.thread.id,
            revision: fixture.thread.revision,
            title: "Answered",
            titleIsUserDefined: true,
            createdAtMilliseconds: 0,
            updatedAtMilliseconds: Int64(NativeRuntimeProtocolV1.maximumHistoryMessages + 3),
            messages: messages,
            executions: executions,
            responseStates: [fixture.snapshot]
        )

        let history = try NativeChatRequestHistoryProjector.history(
            from: thread, excludingPromptMessageID: nil, prompt: "next"
        )

        XCTAssertEqual(history.count, NativeRuntimeProtocolV1.maximumHistoryMessages)
        XCTAssertEqual(history.first?.content, "later-user-0")
        XCTAssertEqual(history.last?.content, "later-answer-\(NativeRuntimeProtocolV1.maximumHistoryMessages / 2 - 1)")
        XCTAssertFalse(history.contains(where: { $0.content.hasPrefix(preface) }))
    }

    func testNewestDraftPairThrowsWhenJSONEscapingExceedsPerMessageLimit() throws {
        let fixture = try localThread(status: .error, content: String(repeating: "\u{1}", count: 6_000))

        XCTAssertThrowsError(try NativeChatRequestHistoryProjector.history(
            from: fixture.thread, excludingPromptMessageID: nil, prompt: "continue"
        )) { error in
            XCTAssertEqual(error as? NativeChatRequestHistoryProjector.Failure, .contextTooLarge)
            XCTAssertEqual(error.localizedDescription,
                "This conversation is too large to include its unfinished answer. Start a new chat or shorten your message.")
        }
    }

    func testLatestDraftPairCannotBeSilentlyDroppedBehindLaterMessagesAtUTF8Limit() throws {
        let fixture = try localThread(status: .cancelled, content: "partial")
        let later = try message(4, role: .user, content: "later")
        let thread = try NativeChatThreadRecord(
            id: fixture.thread.id,
            revision: fixture.thread.revision,
            title: "UTF8",
            titleIsUserDefined: true,
            createdAtMilliseconds: 0,
            updatedAtMilliseconds: 4,
            messages: fixture.thread.messages + [later],
            executions: [fixture.execution],
            responseStates: [fixture.snapshot]
        )
        let prompt = String(repeating: "🧪", count: 16_350)

        XCTAssertLessThanOrEqual(prompt.utf16.count, NativeRuntimeProtocolV1.maximumPromptCharacters)
        XCTAssertLessThanOrEqual(prompt.utf8.count, 65_536)
        XCTAssertGreaterThan(
            prompt.utf8.count + fixture.thread.messages[0].content.utf8.count + preface.utf8.count,
            65_536
        )
        XCTAssertThrowsError(try NativeChatRequestHistoryProjector.history(
            from: thread, excludingPromptMessageID: nil, prompt: prompt
        )) { XCTAssertEqual($0 as? NativeChatRequestHistoryProjector.Failure, .contextTooLarge) }
    }

    private func localThread(
        status: NativeChatExecutionStatus,
        content: String,
        truncated: Bool = false,
        providerKind: String = "ollama",
        providerID: String = "private-provider-id",
        modelID: String = "model"
    ) throws -> (thread: NativeChatThreadRecord, execution: NativeChatExecutionRecord, snapshot: NativeChatResponseState) {
        let threadID = UUID()
        let user = try message(1, role: .user, content: "Question")
        let executionID = UUID().uuidString.lowercased()
        let execution = try self.execution(executionID, userID: user.id, status: status,
                                           startedAt: 1, completedAt: 3,
                                           providerKind: providerKind, providerID: providerID, modelID: modelID)
        let receipt = try NativeChatMutationReceipt(
            mutationID: NativeChatMutationID(sequence: 3),
            kind: status == .interrupted ? .interruptExecution : .terminalExecution,
            threadID: threadID,
            resultingThreadRevision: 3,
            messageID: nil,
            executionID: executionID,
            payloadDigest: Data(repeating: 7, count: 32),
            committedGeneration: 3,
            digestSchemaVersion: .currentV4
        )
        let snapshot = try NativeChatResponseState(
            executionID: executionID,
            sequence: 2,
            content: content,
            isTruncated: truncated,
            lastMutationReceipt: receipt
        )
        let thread = try NativeChatThreadRecord(
            id: threadID,
            revision: 3,
            title: "Partial",
            titleIsUserDefined: true,
            createdAtMilliseconds: 0,
            updatedAtMilliseconds: 3,
            messages: [user],
            executions: [execution],
            responseStates: [snapshot]
        )
        return (thread, execution, snapshot)
    }

    private func execution(
        _ id: String,
        userID: UUID,
        status: NativeChatExecutionStatus,
        startedAt: Int64,
        completedAt: Int64? = nil,
        providerKind: String = "ollama",
        providerID: String = "local",
        modelID: String = "model"
    ) throws -> NativeChatExecutionRecord {
        try NativeChatExecutionRecord(
            executionID: id,
            userMessageID: userID,
            startedAtMilliseconds: startedAt,
            completedAtMilliseconds: completedAt,
            providerKind: providerKind,
            providerID: providerID,
            modelID: modelID,
            status: status,
            failureCode: status == .error ? .responseFailure : (status == .interrupted ? .appRestart : nil)
        )
    }

    private func message(_ timestamp: Int, role: NativeChatMessageRole, content: String) throws -> NativeChatMessageRecord {
        try NativeChatMessageRecord(
            id: UUID(),
            role: role,
            content: content,
            createdAtMilliseconds: Int64(timestamp)
        )
    }

    private func makeThread(
        messages: [NativeChatMessageRecord],
        executions: [NativeChatExecutionRecord] = [],
        inherited: [NativeChatInheritedResponseContext] = []
    ) throws -> NativeChatThreadRecord {
        try NativeChatThreadRecord(
            id: UUID(),
            revision: 1,
            title: "Thread",
            titleIsUserDefined: true,
            createdAtMilliseconds: 0,
            updatedAtMilliseconds: messages.map(\.createdAtMilliseconds).max() ?? 0,
            messages: messages,
            executions: executions,
            inheritedResponseContexts: inherited
        )
    }
}
