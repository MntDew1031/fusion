import AppKit
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class ChatUnfinishedResponsePresentationTests: XCTestCase {
    func testStoppedLeadingThinkAnswerProjectionUsesExistingContentSurface() throws {
        let fixture = try makeThread(status: .cancelled,
            content: "<think>Private thought</think>Visible answer")
        guard case .unfinished(_, let presentation) = NativeChatTranscriptPresenter.items(for: fixture.thread)[1] else {
            return XCTFail("Expected stopped response")
        }
        XCTAssertEqual(presentation.content, "Visible answer")
    }

    func testStoppedLeadingThinkIsSeparateAndOutOfAnswerCopy() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for (raw, answer, thought) in [
            ("<think>Private thought</think>Visible answer", "Visible answer", "Private thought"),
            ("<think>Still thinking", "", "Still thinking"),
        ] {
            let fixture = try makeThread(status: .cancelled, content: raw)
            guard case .unfinished(_, let presentation) = NativeChatTranscriptPresenter.items(for: fixture.thread)[1] else {
                return XCTFail("Expected stopped response")
            }
            XCTAssertEqual(presentation.content, answer)
            XCTAssertEqual(presentation.reasoning, thought)
            XCTAssertEqual(NativeChatTranscriptPresenter.items(for: fixture.thread)[1],
                           .unfinished(id: .execution(fixture.execution.executionID), presentation: presentation))
            XCTAssertTrue(ChatUnfinishedResponseView.copy(presentation.content, to: board))
            XCTAssertEqual(board.string(forType: .string), answer)
            XCTAssertFalse(try XCTUnwrap(board.string(forType: .string)).contains("Private thought"))
        }
    }

    func testStoppedReplyUsesPlainCopyAndKeepsRetryEligibility() throws {
        let fixture = try makeThread(status: .cancelled, failureCode: .userStopped)
        guard case .unfinished(_, let presentation) = NativeChatTranscriptPresenter.items(for: fixture.thread)[1] else {
            return XCTFail("Expected stopped reply")
        }
        XCTAssertEqual(presentation.failureDetail, "You stopped this reply.")
        XCTAssertTrue(presentation.detail.contains("You stopped this reply."))
        XCTAssertTrue(presentation.isRetryEligible)
    }

    func testInheritedUnfinishedThinkingKeepsAnswerSeparate() throws {
        let context = try NativeChatInheritedResponseContext(userMessageID: UUID(),
            sourceThreadID: UUID(), sourceUserMessageID: UUID(), sourceExecutionID: "source-run",
            sourceSequence: 2, status: .interrupted,
            content: "<think>Earlier thought</think>Earlier answer", isTruncated: false,
            providerKind: "ollama", providerID: "fixture", modelID: "fixture")
        let presentation = ChatUnfinishedResponsePresentation(context: context)
        XCTAssertEqual(presentation.content, "Earlier answer")
        XCTAssertEqual(presentation.reasoning, "Earlier thought")
        XCTAssertFalse(presentation.isRetryEligible)
    }

    func testLocalFailedPartialShowsSavedCauseWithoutChangingItsTextOrRetryEligibility() throws {
        let fixture = try makeThread(status: .error, content: "Exact unfinished text")
        guard case .unfinished(_, let presentation) = NativeChatTranscriptPresenter.items(for: fixture.thread)[1] else {
            return XCTFail("Expected failed partial")
        }
        XCTAssertEqual(presentation.content, "Exact unfinished text")
        XCTAssertEqual(presentation.failureDetail,
                       ChatSavedFailurePresentation.detail(for: fixture.execution.failureCode))
        XCTAssertTrue(presentation.detail.contains(try XCTUnwrap(presentation.failureDetail)))
        XCTAssertTrue(presentation.isRetryEligible)
    }

    func testTerminalTextFollowsItsUserWithoutCreatingCompletedAssistantMessage() throws {
        for (status, title) in [(NativeChatExecutionStatus.cancelled, "Stopped"), (.error, "Failed"), (.interrupted, "Interrupted")] {
            let fixture = try makeThread(status: status)
            let items = NativeChatTranscriptPresenter.items(for: fixture.thread)
            XCTAssertEqual(items.map(\.id), [.message(fixture.execution.userMessageID), .execution(fixture.execution.executionID)])
            guard case .unfinished(_, let presentation) = items[1] else { return XCTFail("Missing unfinished row") }
            XCTAssertEqual(presentation.title, title)
            XCTAssertEqual(Array(presentation.content.utf8), Array(fixture.snapshot.content.utf8))
            XCTAssertTrue(presentation.isRetryEligible)
            XCTAssertEqual(presentation.providerText, "Codex")
            XCTAssertEqual(presentation.modelText, "test-model")
            XCTAssertEqual(fixture.thread.messages.count, 1)
            XCTAssertNil(fixture.execution.assistantMessageID)
            XCTAssertEqual(NativeChatTranscriptPresenter.items(for: fixture.thread), items)
            if status == .interrupted { XCTAssertTrue(presentation.detail.contains("may be missing")) }
        }
    }

    func testRecoveryHintRequiresBothActionsAndKeepsConnectionLossRetryOnly() throws {
        let partial = try makeThread(status: .interrupted)
        func presentation(for fixture: (thread: NativeChatThreadRecord, execution: NativeChatExecutionRecord,
            snapshot: NativeChatResponseState), eligible: Bool = true) throws -> ChatUnfinishedResponsePresentation {
            try XCTUnwrap(ChatUnfinishedResponsePresentation(execution: fixture.execution,
                snapshot: fixture.snapshot, isRetryEligible: eligible))
        }
        let resumable = try presentation(for: partial)
        XCTAssertEqual(resumable.recoveryActionHint(retryIsEnabled: true, continueIsEnabled: true),
            "Continue uses your partial answer. Retry starts the request again.")
        XCTAssertNil(resumable.recoveryActionHint(retryIsEnabled: false, continueIsEnabled: false))
        XCTAssertNil(try presentation(for: partial, eligible: false).recoveryActionHint(retryIsEnabled: true, continueIsEnabled: true))
        let emptyAnswer = try makeThread(status: .interrupted, content: "<think>Still working")
        XCTAssertFalse(try presentation(for: emptyAnswer).offersContinue)
        XCTAssertNil(try presentation(for: emptyAnswer).recoveryActionHint(retryIsEnabled: true, continueIsEnabled: true))
        let disconnected = try makeThread(status: .error, failureCode: .providerStreamDisconnected)
        let failed = try presentation(for: disconnected)
        XCTAssertEqual(failed.title, "Connection lost during reply")
        XCTAssertTrue(failed.isRetryEligible)
        XCTAssertFalse(failed.offersContinue)
        XCTAssertNil(failed.recoveryActionHint(retryIsEnabled: true, continueIsEnabled: true))
        let childExit = try presentation(for: makeThread(status: .error, failureCode: .childExit))
        XCTAssertTrue(childExit.offersContinue)
        XCTAssertNil(childExit.recoveryActionHint(retryIsEnabled: true, continueIsEnabled: false))
    }

    func testRunningAndEmptyLegacyTerminalKeepExistingPresentation() throws {
        let running = try makeThread(status: .running)
        XCTAssertEqual(NativeChatTranscriptPresenter.items(for: running.thread).count, 1)
        XCTAssertNil(ChatUnfinishedResponsePresentation(execution: running.execution, snapshot: running.snapshot, isRetryEligible: true))

        let cancelled = try makeThread(status: .cancelled)
        let legacy = try NativeChatThreadRecord(id: cancelled.thread.id, revision: 3, title: "Legacy",
            titleIsUserDefined: true, createdAtMilliseconds: 0, updatedAtMilliseconds: 3,
            messages: cancelled.thread.messages, executions: [cancelled.execution])
        guard case .terminal(_, let status) = NativeChatTranscriptPresenter.items(for: legacy)[1] else {
            return XCTFail("Legacy terminal status changed")
        }
        XCTAssertEqual(status.title, "Cancelled")
    }

    func testOnlyLatestLocalUnfinishedResponseOffersRetry() throws {
        let first = try makeThread(status: .cancelled)
        let last = try makeThread(status: .error, threadID: first.thread.id, mutationSequence: 4)
        let thread = try NativeChatThreadRecord(id: first.thread.id, revision: 4, title: "Two questions",
            titleIsUserDefined: true, createdAtMilliseconds: 0, updatedAtMilliseconds: 3,
            messages: first.thread.messages + last.thread.messages,
            executions: [first.execution, last.execution], responseStates: [first.snapshot, last.snapshot])
        let items = NativeChatTranscriptPresenter.items(for: thread)
        XCTAssertEqual(items.map(\.id), [.message(first.execution.userMessageID), .execution(first.execution.executionID),
                                        .message(last.execution.userMessageID), .execution(last.execution.executionID)])
        let partials = items.compactMap { item -> ChatUnfinishedResponsePresentation? in
            guard case .unfinished(_, let presentation) = item else { return nil }
            return presentation
        }
        XCTAssertEqual(partials.map(\.isRetryEligible), [false, true])
    }

    func testInheritedPartialHasStableCloneIdentityAndNoRetryOrLocalExecution() throws {
        let user = try NativeChatMessageRecord(role: .user, content: "Earlier question", createdAt: Date(timeIntervalSince1970: 0.001))
        let context = try NativeChatInheritedResponseContext(userMessageID: user.id,
            sourceThreadID: UUID(), sourceUserMessageID: UUID(), sourceExecutionID: "source-run",
            sourceSequence: 2, status: .interrupted, content: "Earlier unfinished text", isTruncated: true,
            providerKind: "claude", providerID: "private-topology", modelID: "claude-test")
        let thread = try NativeChatThreadRecord(id: UUID(), revision: 1, title: "Branch", titleIsUserDefined: true,
            createdAtMilliseconds: 0, updatedAtMilliseconds: 1, messages: [user], inheritedResponseContexts: [context])
        let items = NativeChatTranscriptPresenter.items(for: thread)
        XCTAssertEqual(items.map(\.id), [.message(user.id), .inheritedResponse(user.id)])
        guard case .unfinished(_, let presentation) = items[1] else { return XCTFail("Missing inherited row") }
        XCTAssertTrue(presentation.isInherited)
        XCTAssertNil(presentation.failureDetail, "Inherited context has no saved failure category")
        XCTAssertFalse(presentation.isRetryEligible)
        XCTAssertEqual(presentation.providerText, "Claude Code")
        XCTAssertTrue(presentation.detail.contains("original chat"))
        XCTAssertTrue(presentation.detail.contains("Output limit"))
        XCTAssertTrue(presentation.detail.contains("may be missing"))
        XCTAssertTrue(thread.executions.isEmpty)
        XCTAssertTrue(thread.responseStates.isEmpty)
    }

    func testExactClipboardBytesAndByteDistinctPresentationUseOnlyAnIsolatedPasteboard() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for text in [" \n\t ", "e\u{301}\n", "é\n", String(repeating: "é", count: 8_192), "{\"tool\":\"writeFile\"}\n```\nunfinished"] {
            let fixture = try makeThread(status: .error, content: text)
            let presentation = try XCTUnwrap(ChatUnfinishedResponsePresentation(
                execution: fixture.execution, snapshot: fixture.snapshot, isRetryEligible: false))
            XCTAssertTrue(ChatUnfinishedResponseView.copy(presentation.content, to: board))
            XCTAssertEqual(Array(try XCTUnwrap(board.string(forType: .string)).utf8), Array(text.utf8))
        }
        let a = try makeThread(status: .error, content: "é")
        let b = try makeThread(status: .error, content: "e\u{301}")
        XCTAssertNotEqual(ChatUnfinishedResponsePresentation(execution: a.execution, snapshot: a.snapshot, isRetryEligible: false),
                          ChatUnfinishedResponsePresentation(execution: b.execution, snapshot: b.snapshot, isRetryEligible: false))
    }

    func testForeignSnapshotRefusesPresentationAndMetadataDoesNotExposeRoutingIDs() throws {
        let fixture = try makeThread(status: .error, model: String(repeating: "模", count: 60) + "test-suffix")
        let other = try makeThread(status: .cancelled)
        XCTAssertNil(ChatUnfinishedResponsePresentation(execution: fixture.execution, snapshot: other.snapshot, isRetryEligible: true))
        let presentation = try XCTUnwrap(ChatUnfinishedResponsePresentation(execution: fixture.execution,
            snapshot: fixture.snapshot, isRetryEligible: false))
        XCTAssertLessThanOrEqual(presentation.modelText.utf8.count, 64)
        XCTAssertTrue(presentation.modelText.hasSuffix("test-suffix"))
        for label in [presentation.title, presentation.detail, presentation.providerText, presentation.modelText] {
            XCTAssertFalse(label.contains("private-provider-topology"))
            XCTAssertFalse(label.contains(fixture.execution.executionID))
        }
    }

    func testPartialCardsRenderInNarrowDarkAndWideLightNativeViews() async throws {
        _ = NSApplication.shared
        let fixture = try makeThread(status: .interrupted,
            content: "Here is the beginning of the change:\n\n```swift\nfunc greeting() {\n    print(\"Hello\")\n", truncated: true)
        let presentation = try XCTUnwrap(ChatUnfinishedResponsePresentation(execution: fixture.execution,
            snapshot: fixture.snapshot, isRetryEligible: true))
        for (width, scheme) in [(CGFloat(400), ColorScheme.dark), (CGFloat(760), ColorScheme.light)] {
            let view = ChatUnfinishedResponseView(presentation: presentation, retry: {}, retryIsEnabled: true,
                continueResponse: {}, continueIsEnabled: true)
                .padding(20).environment(\.colorScheme, scheme)
                .frame(width: width, height: 420, alignment: .topLeading)
                .background(Color(nsColor: .windowBackgroundColor))
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 420),
                styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            window.contentView = host
            defer { window.close() }
            host.frame = NSRect(x: 0, y: 0, width: width, height: 420)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.width, width, accuracy: 1)
        }
    }

    private func makeThread(status: NativeChatExecutionStatus, content: String = "Partial answer\n",
                            truncated: Bool = false, model: String = "test-model", failureCode: NativeChatExecutionFailureCode? = nil,
                            threadID: UUID = UUID(), mutationSequence: UInt64 = 3) throws
        -> (thread: NativeChatThreadRecord, execution: NativeChatExecutionRecord, snapshot: NativeChatResponseState) {
        let executionID = UUID().uuidString.lowercased()
        let user = try NativeChatMessageRecord(role: .user, content: "Question", createdAt: Date(timeIntervalSince1970: 0.001))
        let execution = try NativeChatExecutionRecord(executionID: executionID, userMessageID: user.id,
            startedAtMilliseconds: 1, completedAtMilliseconds: status == .running ? nil : 3,
            providerKind: "codex", providerID: "private-provider-topology", modelID: model, status: status,
            failureCode: failureCode ?? (status == .error ? .responseFailure : (status == .interrupted ? .appRestart : nil)))
        let receipt = try NativeChatMutationReceipt(mutationID: NativeChatMutationID(sequence: mutationSequence),
            kind: status == .running ? .checkpointResponse : (status == .interrupted ? .interruptExecution : .terminalExecution),
            threadID: threadID, resultingThreadRevision: mutationSequence, messageID: nil, executionID: executionID,
            payloadDigest: Data(repeating: 7, count: 32), committedGeneration: mutationSequence, digestSchemaVersion: .currentV4)
        let snapshot = try NativeChatResponseState(executionID: executionID, sequence: 2, content: content,
            isTruncated: truncated, lastMutationReceipt: receipt)
        let thread = try NativeChatThreadRecord(id: threadID, revision: mutationSequence, title: "Partial", titleIsUserDefined: true,
            createdAtMilliseconds: 0, updatedAtMilliseconds: 3, messages: [user], executions: [execution], responseStates: [snapshot])
        return (thread, execution, snapshot)
    }
}
