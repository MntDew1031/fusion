import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class ChatExecutionPresentationTests: XCTestCase {
    func test74XPreviousAttemptKeepsExactSavedAnswerAndWarnsAboutCommands() {
        let sourceID = UUID()
        let attempt = ChatPreviousAttemptPresentation(id: sourceID, status: "Failed",
            text: "Retained partial answer", reasoning: "Retained reasoning", tools: [], commandsRan: true)
        let item = NativeChatTranscriptItem.previousAttempts(id: sourceID, attempts: [attempt])
        XCTAssertEqual(item.id, .previousAttempts(sourceID))
        XCTAssertEqual(attempt.text, "Retained partial answer")
        XCTAssertEqual(attempt.reasoning, "Retained reasoning")
        XCTAssertEqual(attempt.warning, "Commands from the failed attempt already ran")
        XCTAssertNil(ChatPreviousAttemptPresentation(id: UUID(), status: "Failed", text: nil,
            reasoning: nil, tools: [], commandsRan: false).warning)
    }

    func testSavedLegacyAssistantReasoningIsSeparatedOnlyForDisplay() throws {
        let user = try NativeChatMessageRecord(id: UUID(), role: .user, content: "User says </think> literally.",
                                               createdAtMilliseconds: 1)
        let oldRecord = try NativeChatMessageRecord(id: UUID(), role: .assistant,
                                                    content: "Check carefully.</think>Answer.",
                                                    createdAtMilliseconds: 2)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let oldBytes = try encoder.encode(oldRecord)
        XCTAssertFalse(String(decoding: oldBytes, as: UTF8.self).contains("\"reasoning\""))
        let restored = try JSONDecoder().decode(NativeChatMessageRecord.self, from: oldBytes)
        let separate = try NativeChatMessageRecord(id: UUID(), role: .assistant,
                                                   content: "Answer with </think> example.",
                                                   createdAtMilliseconds: 3,
                                                   reasoning: "Separate thought.")
        let thread = try NativeChatThreadRecord(id: UUID(), revision: 1, title: "Saved reasoning",
                                                titleIsUserDefined: true, createdAtMilliseconds: 0,
                                                updatedAtMilliseconds: 3,
                                                messages: [user, restored, separate])

        let displayed = NativeChatTranscriptPresenter.items(for: thread).compactMap { item -> NativeChatPaneMessage? in
            guard case .message(let message, _) = item else { return nil }
            return message
        }
        XCTAssertEqual(displayed.map(\.content), ["User says </think> literally.", "Answer.",
                                                  "Answer with </think> example."])
        XCTAssertEqual(displayed.map(\.reasoning), [nil, "Check carefully.", "Separate thought."])
        XCTAssertEqual(thread.messages[1], restored, "Presentation must not rewrite stored messages")
        XCTAssertEqual(try encoder.encode(restored), oldBytes)
    }

    func testBrowserSourcesUseOnlyDeliveredSameTurnSnapshotsAndValidateTheObservedOrigin() throws {
        func record(_ sequence: Int, url: String, origin: String, title: String = "Synthetic source",
                    execution: String = "browser-run", delivery: NativeChatToolDelivery = .delivered) throws -> NativeChatToolRecord {
            let json = try JSONSerialization.data(withJSONObject: ["url": url, "origin": origin, "title": title])
            return try .init(executionID: execution, callID: "call-\(sequence)", sequence: sequence,
                toolName: "browser_snapshot", requestedAtMilliseconds: 1,
                outcome: .init(status: .completed, observedAtMilliseconds: 1,
                    output: .init(browserObservedUTF8: String(decoding: json, as: UTF8.self))), delivery: delivery)
        }
        let sources = try ChatAssistantExecutionPresentation.observedBrowserSources(executionID: "browser-run", records: [
            record(1, url: "http://127.0.0.1:1234/a", origin: "http://127.0.0.1:1234"),
            record(2, url: "http://127.0.0.1:1234/a", origin: "http://127.0.0.1:1234"),
            record(3, url: "file:///tmp/example", origin: "file://"),
            record(4, url: "http://127.0.0.1:1234/b", origin: "http://127.0.0.1:1235"),
            record(5, url: "http://127.0.0.1:1234/c", origin: "http://127.0.0.1:1234", execution: "old-run"),
            record(6, url: "http://127.0.0.1:1234/d", origin: "http://127.0.0.1:1234", delivery: .notDelivered),
        ])
        XCTAssertEqual(sources.map(\.destination.absoluteString), ["http://127.0.0.1:1234/a"])
        XCTAssertEqual(sources.map(\.title), ["Synthetic source"])
    }

    func testSavedFailureExplanationSurvivesDecodingWithoutInventingSpecificCause() throws {
        for (code, expected) in [
            (NativeChatExecutionFailureCode.timeout, "Fusion stopped this turn because the model server took too long to respond."),
            (.runtimeUnavailable, "Fusion could not start the turn because the model connection was unavailable or busy."),
            (.authenticationFailure, "Fusion could not authenticate the model connection."),
            (.protocolFailure, "Fusion could not process this request or response.")
        ] {
            let userID = UUID()
            let execution = try NativeChatExecutionRecord(
                executionID: "private-run", userMessageID: userID,
                startedAtMilliseconds: 1, completedAtMilliseconds: 2,
                providerKind: "codex", providerID: "private-provider", modelID: "test-model",
                status: .error, failureCode: code)
            let original = try NativeChatThreadRecord(
                id: UUID(), revision: 1, title: "Failed", titleIsUserDefined: true,
                createdAtMilliseconds: 0, updatedAtMilliseconds: 2,
                messages: [message(userID, role: .user, content: "Saved prompt", at: 1)],
                executions: [execution])
            let bytes = try JSONEncoder().encode(original)
            let restored = try JSONDecoder().decode(NativeChatThreadRecord.self, from: bytes)
            guard case .terminal(_, let presentation) = NativeChatTranscriptPresenter.items(for: restored)[1] else {
                return XCTFail("Expected failed row from restored record")
            }
            XCTAssertEqual(presentation.detail, expected)
            XCTAssertTrue(presentation.isRetryEligible)
            XCTAssertEqual(restored, original)
            XCTAssertFalse(expected.contains(execution.executionID))
            XCTAssertFalse(expected.contains(execution.providerID))
        }
    }

    func testStoppedResponseDoesNotAcquireAnErrorExplanation() throws {
        let execution = try terminal("stopped", userID: UUID(), status: .cancelled, completedAt: 2)
        let presentation = try XCTUnwrap(ChatTerminalExecutionPresentation(execution: execution, isRetryEligible: true))
        XCTAssertNil(presentation.detail)
        XCTAssertEqual(presentation.title, "Cancelled")
    }

    func testCompletedAssistantMetadataUsesProviderTotalAndStableMessageIdentity() throws {
        let userID = UUID(), assistantID = UUID()
        let usage = try NativeChatTokenUsage(inputTokens: 12, outputTokens: 7, totalTokens: 19)
        let thread = try completedThread(
            userID: userID,
            assistantID: assistantID,
            executionID: "run-complete",
            modelID: "qwen3:4b",
            usage: usage,
            startedAt: 2_000,
            completedAt: 67_000
        )

        let items = NativeChatTranscriptPresenter.items(for: thread)
        XCTAssertEqual(items.map(\.id), [.message(userID), .message(assistantID)])
        guard case .message(let message, let metadata) = items[1] else {
            return XCTFail("Expected completed assistant message")
        }
        XCTAssertEqual(message.content, "Durable answer")
        XCTAssertEqual(metadata?.displayText, "qwen3:4b · 19 tokens · 1m 5s")
        XCTAssertEqual(
            metadata?.accessibilityLabel,
            "Response details. Model qwen3:4b. 19 tokens total. Elapsed 1 minute 5 seconds."
        )

        XCTAssertEqual(
            NativeChatTranscriptPresenter.items(for: thread),
            items,
            "Rebuilding the same durable thread must preserve exact item identity and presentation"
        )
    }

    func testMissingZeroAndIndependentTotalUsageRemainDistinct() throws {
        let missing = try completedPresentation(usage: nil)
        XCTAssertNil(missing.totalTokensText)
        XCTAssertFalse(missing.displayText.contains("token"))
        XCTAssertFalse(missing.displayText.contains("0"))

        let zero = try completedPresentation(
            usage: NativeChatTokenUsage(totalTokens: 0)
        )
        XCTAssertEqual(zero.totalTokensText, "0 tokens")
        XCTAssertTrue(zero.displayText.contains("0 tokens"))

        let componentsOnly = try completedPresentation(
            usage: NativeChatTokenUsage(inputTokens: 12, outputTokens: 7)
        )
        XCTAssertNil(componentsOnly.totalTokensText, "Input and output must not be summed into a guessed total")

        let independent = try completedPresentation(
            usage: NativeChatTokenUsage(inputTokens: 12, outputTokens: 7, totalTokens: 42)
        )
        XCTAssertEqual(independent.totalTokensText, "42 tokens")
    }

    func testTokenFormattingIsCompactAndBoundedByPersistedLimit() throws {
        let presentation = try completedPresentation(
            usage: NativeChatTokenUsage(totalTokens: 1_000_000_000)
        )
        XCTAssertEqual(presentation.totalTokensText, "1,000,000,000 tokens")
        XCTAssertEqual(
            try completedPresentation(usage: NativeChatTokenUsage(totalTokens: 1)).totalTokensText,
            "1 token"
        )
    }

    func testMaximumLegalMultibyteModelIsGraphemeSafelyBoundedForDisplayAndVoiceOver() throws {
        let rawModel = String(repeating: "模", count: 65) + "q4_K_"
        let privateExecutionID = "private-execution-id"
        XCTAssertEqual(rawModel.utf8.count, 200)
        let execution = try NativeChatExecutionRecord(
            executionID: privateExecutionID,
            userMessageID: UUID(),
            assistantMessageID: UUID(),
            startedAtMilliseconds: 1,
            completedAtMilliseconds: 2,
            providerKind: "ollama",
            providerID: "local",
            modelID: rawModel,
            status: .complete,
            tokenUsage: try NativeChatTokenUsage(totalTokens: 19)
        )

        let presentation = try XCTUnwrap(ChatAssistantExecutionPresentation(execution: execution))
        XCTAssertLessThanOrEqual(
            presentation.modelText.utf8.count,
            ChatAssistantExecutionPresentation.maximumModelPresentationBytes
        )
        XCTAssertTrue(presentation.modelText.contains("…"))
        XCTAssertTrue(presentation.modelText.hasSuffix("q4_K_"), "The distinguishing model suffix was lost")
        XCTAssertLessThan(presentation.accessibilityLabel.utf8.count, 200)
        XCTAssertFalse(presentation.displayText.contains(privateExecutionID))
        XCTAssertFalse(presentation.accessibilityLabel.contains(privateExecutionID))
        XCTAssertFalse(presentation.modelText.unicodeScalars.contains {
            CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
        })
    }

    func testElapsedFormattingCoversSubsecondMinuteHourAndLongBounds() {
        XCTAssertEqual(elapsed(0).displayText, "<1s")
        XCTAssertEqual(elapsed(999).accessibilityText, "under 1 second")
        XCTAssertEqual(elapsed(1_000).displayText, "1s")
        XCTAssertEqual(elapsed(59_999).displayText, "59s")
        XCTAssertEqual(elapsed(60_000).displayText, "1m")
        XCTAssertEqual(elapsed(65_000).displayText, "1m 5s")
        XCTAssertEqual(elapsed(3_600_000).displayText, "1h")
        XCTAssertEqual(elapsed(3_660_000).accessibilityText, "1 hour 1 minute")
        XCTAssertEqual(elapsed(359_999_999).displayText, "99h 59m")
        XCTAssertEqual(elapsed(360_000_000).displayText, "100h+")
        XCTAssertEqual(elapsed(Int64.max).accessibilityText, "at least 100 hours")
    }

    func testEveryTerminalStatusAppearsImmediatelyAfterItsUserWithStableIdentity() throws {
        let cancelledUser = UUID(), failedUser = UUID(), interruptedUser = UUID()
        let messages = try [
            message(cancelledUser, role: .user, content: "Cancel", at: 10),
            message(failedUser, role: .user, content: "Fail", at: 20),
            message(interruptedUser, role: .user, content: "Restart", at: 30),
        ]
        let executions = try [
            terminal("cancelled-run", userID: cancelledUser, status: .cancelled, completedAt: 11),
            terminal("failed-run", userID: failedUser, status: .error, completedAt: 21),
            terminal("interrupted-run", userID: interruptedUser, status: .interrupted, completedAt: 31),
        ]
        let thread = try NativeChatThreadRecord(
            id: UUID(), revision: 1, title: "Terminal states", titleIsUserDefined: true,
            createdAtMilliseconds: 0, updatedAtMilliseconds: 31,
            messages: messages, executions: executions
        )

        let items = NativeChatTranscriptPresenter.items(for: thread)
        XCTAssertEqual(items.map(\.id), [
            .message(cancelledUser), .execution("cancelled-run"),
            .message(failedUser), .execution("failed-run"),
            .message(interruptedUser), .execution("interrupted-run"),
        ])
        XCTAssertEqual(terminalPresentations(in: items).map(\.title), ["Cancelled", "Failed", "Interrupted"])
        XCTAssertEqual(terminalPresentations(in: items).map(\.isRetryEligible), [false, false, true])
    }

    func testTerminalAndMetadataLabelsNeverDiscloseExecutionProviderFailureOrFinishDetails() throws {
        let userID = UUID(), assistantID = UUID()
        let executionID = "private-request-123"
        let providerID = "private-provider-topology"
        let finishReason = "private-finish-detail"
        let complete = try NativeChatExecutionRecord(
            executionID: executionID,
            userMessageID: userID,
            assistantMessageID: assistantID,
            startedAtMilliseconds: 1,
            completedAtMilliseconds: 2,
            providerKind: "ollama",
            providerID: providerID,
            modelID: "safe-model",
            status: .complete,
            finishReason: finishReason,
            tokenUsage: nil
        )
        let metadata = try XCTUnwrap(ChatAssistantExecutionPresentation(execution: complete))
        for value in [metadata.displayText, metadata.accessibilityLabel] {
            XCTAssertFalse(value.contains(executionID))
            XCTAssertFalse(value.contains(providerID))
            XCTAssertFalse(value.contains(finishReason))
        }

        let failure = try terminal(
            executionID,
            userID: userID,
            status: .error,
            completedAt: 2,
            providerID: providerID
        )
        let status = try XCTUnwrap(ChatTerminalExecutionPresentation(
            execution: failure,
            isRetryEligible: true
        ))
        XCTAssertEqual(status.accessibilityLabel, "Failed response. Retry available.")
        XCTAssertLessThan(status.accessibilityLabel.utf8.count, 80)
        for value in [status.title, status.accessibilityLabel] {
            XCTAssertFalse(value.contains(executionID))
            XCTAssertFalse(value.contains(providerID))
            XCTAssertFalse(value.contains(NativeChatExecutionFailureCode.providerFailure.rawValue))
        }
    }

    func testExecutionRowsDeclareKeyboardReachabilityAndConciseVoiceOverLabels() throws {
        XCTAssertTrue(ChatAssistantExecutionMetadataView.isKeyboardReachable)
        XCTAssertTrue(ChatTerminalExecutionStatusView.isKeyboardReachable)

        let metadata = try completedPresentation(usage: NativeChatTokenUsage(totalTokens: 19))
        XCTAssertFalse(metadata.accessibilityLabel.isEmpty)
        XCTAssertLessThan(metadata.accessibilityLabel.utf8.count, 200)
        let terminal = try terminal("terminal", userID: UUID(), status: .cancelled, completedAt: 2)
        let status = try XCTUnwrap(ChatTerminalExecutionPresentation(
            execution: terminal,
            isRetryEligible: false
        ))
        XCTAssertEqual(status.accessibilityLabel, "Cancelled response.")
    }

    func testDurableStatusRevisionChangesTheContentFreeConstantSizeScrollSignal() {
        let before = ChatTranscriptScrollSignal(
            transcriptRevision: 41,
            streamingRevision: 0,
            hasError: false
        )
        let after = ChatTranscriptScrollSignal(
            transcriptRevision: 42,
            streamingRevision: 0,
            hasError: false
        )

        XCTAssertNotEqual(before, after)
        XCTAssertEqual(MemoryLayout<ChatTranscriptScrollSignal>.stride, 24)
        XCTAssertEqual(
            Mirror(reflecting: after).children.map { String(reflecting: type(of: $0.value)) },
            ["Swift.UInt64", "Swift.UInt64", "Swift.Bool"]
        )
    }

    private func completedPresentation(
        usage: NativeChatTokenUsage?
    ) throws -> ChatAssistantExecutionPresentation {
        let execution = try NativeChatExecutionRecord(
            executionID: "complete",
            userMessageID: UUID(),
            assistantMessageID: UUID(),
            startedAtMilliseconds: 10_000,
            completedAtMilliseconds: 11_000,
            providerKind: "ollama",
            providerID: "local",
            modelID: "model",
            status: .complete,
            tokenUsage: usage
        )
        return try XCTUnwrap(ChatAssistantExecutionPresentation(execution: execution))
    }

    private func completedThread(
        userID: UUID,
        assistantID: UUID,
        executionID: String,
        modelID: String,
        usage: NativeChatTokenUsage?,
        startedAt: Int64,
        completedAt: Int64
    ) throws -> NativeChatThreadRecord {
        let messages = try [
            message(userID, role: .user, content: "Question", at: 1_000),
            message(assistantID, role: .assistant, content: "Durable answer", at: completedAt),
        ]
        let execution = try NativeChatExecutionRecord(
            executionID: executionID,
            userMessageID: userID,
            assistantMessageID: assistantID,
            startedAtMilliseconds: startedAt,
            completedAtMilliseconds: completedAt,
            providerKind: "ollama",
            providerID: "local",
            modelID: modelID,
            status: .complete,
            finishReason: "stop",
            tokenUsage: usage
        )
        return try NativeChatThreadRecord(
            id: UUID(), revision: 2, title: "Completed", titleIsUserDefined: true,
            createdAtMilliseconds: 0, updatedAtMilliseconds: completedAt,
            messages: messages, executions: [execution]
        )
    }

    private func terminal(
        _ executionID: String,
        userID: UUID,
        status: NativeChatExecutionStatus,
        completedAt: Int64,
        providerID: String = "local"
    ) throws -> NativeChatExecutionRecord {
        try NativeChatExecutionRecord(
            executionID: executionID,
            userMessageID: userID,
            startedAtMilliseconds: completedAt - 1,
            completedAtMilliseconds: completedAt,
            providerKind: "ollama",
            providerID: providerID,
            modelID: "model",
            status: status,
            failureCode: status == .error ? .providerFailure : (status == .interrupted ? .appRestart : nil)
        )
    }

    private func message(
        _ id: UUID,
        role: NativeChatMessageRole,
        content: String,
        at milliseconds: Int64
    ) throws -> NativeChatMessageRecord {
        try NativeChatMessageRecord(
            id: id,
            role: role,
            content: content,
            createdAtMilliseconds: milliseconds
        )
    }

    private func elapsed(_ milliseconds: Int64) -> ChatExecutionElapsedPresentation {
        ChatExecutionElapsedPresentation(
            startedAtMilliseconds: 0,
            completedAtMilliseconds: milliseconds
        )
    }

    private func terminalPresentations(
        in items: [NativeChatTranscriptItem]
    ) -> [ChatTerminalExecutionPresentation] {
        items.compactMap {
            guard case .terminal(_, let presentation) = $0 else { return nil }
            return presentation
        }
    }
}
