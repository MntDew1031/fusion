import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeChatLiveResponsePaneTests: XCTestCase {
    func testHandoffIsPrivateBeforeLivePublicationAndUsedOnlyOnTheNextTurn() async throws {
        let (pane, library, root, runtime, threadID) = try await makeFixture(routeThroughRelay: true)
        let prefix = "A public answer."
        let privateNote = "Synthetic local handoff."
        let firstPart = prefix + "\n \t<fusion-task-han"
        let secondPart = "doff>" + privateNote + "\n</fusion-task-handoff>"
        XCTAssertTrue(pane.send())
        let first = try await runtime.nextRequest()
        await runtime.emit(.delta(firstPart), id: first.requestID)
        await runtime.emit(.workspaceToolActivity(toolName: "listDirectory", path: ".",
                                                  usedCalls: 1, remainingCalls: 7), id: first.requestID)
        try await settle { pane.toolActivity != nil }
        XCTAssertEqual(pane.streamingResponse, prefix)
        await runtime.emit(.delta(secondPart), id: first.requestID)
        await runtime.emit(.completed(text: firstPart + secondPart, finishReason: "stop", usage: nil),
                           id: first.requestID)
        await pane.drain().value
        try await waitForDrain(library, threadID: threadID)
        XCTAssertEqual(pane.messages.last?.content, prefix)
        let disk = NativeChatFolderStore(rootURL: root, ownerID: library.ownerID)
        let stored = try await disk.snapshot(threadID: threadID)
        let reply = try XCTUnwrap(stored.page.records.flatMap(\.messages).first { $0.role == .assistant })
        XCTAssertEqual(reply.content, prefix)
        XCTAssertEqual(reply.localTaskHandoff?.text, privateNote)
        XCTAssertNil(try JSONEncoder().encode(reply).range(of: Data(privateNote.utf8)))
        XCTAssertEqual(try NativeChatPortableConversation.portableMessage(reply).text, prefix)

        pane.draft = "Continue the example"
        XCTAssertTrue(pane.send())
        let next = try await runtime.nextRequest(after: first.requestID)
        XCTAssertTrue(next.history.contains { $0.content.contains(privateNote) },
            "Only the next local model turn receives the saved handoff")
        let secondAnswer = "An ordinary second answer.\r\n\n"
        await runtime.emit(.delta(secondAnswer), id: next.requestID)
        await runtime.emit(.completed(text: secondAnswer, finishReason: "stop", usage: nil), id: next.requestID)
        await pane.drain().value
        try await waitForDrain(library, threadID: threadID)
        XCTAssertEqual(pane.messages.last?.content, "An ordinary second answer.",
            "Web accepts assistant text only after trimming terminal whitespace")
        if let proof = ProcessInfo.processInfo.environment["FUSION_HANDOFF_SYNC_PROOF"] {
            let snapshot = try await disk.syncSnapshot(threadID: threadID)
            let visibleReplies = snapshot.messages.filter { $0.role == .assistant }
            XCTAssertEqual(visibleReplies.map(\.text), [prefix, "An ordinary second answer."])
            try JSONEncoder().encode(snapshot).write(to: URL(fileURLWithPath: proof))
        }


        pane.draft = "A third question"
        XCTAssertTrue(pane.send())
        let third = try await runtime.nextRequest(after: next.requestID)
        XCTAssertFalse(third.history.contains { $0.content.contains(privateNote) },
            "Older handoffs must not be included in later model history")
        await runtime.emit(.completed(text: "Done.", finishReason: "stop", usage: nil), id: third.requestID)
        await pane.drain().value
        await pane.retire().value
    }

    func testReplyBoundaryKeepsFencedLiteralsAndExtractsIndentedInlineOrUnclosedHandoff() {
        let open = "<fusion-task-handoff>", close = "</fusion-task-handoff>"
        let fence = "```xml\r\n" + open + "\r\nLiteral code sample\r\n" + close + "\r\n```"
        let raw = fence + "\r\n  " + open + "First private note" + close + "After.\r\n\t" +
            open + "\r\nUnclosed private note"
        for offset in raw.indices {
            var received = NativeReceivedChatReply()
            var visible = received.append(String(raw[..<offset]))
            visible += received.append(String(raw[offset...]))
            XCTAssertEqual(visible, fence + "\r\nAfter.")
            XCTAssertEqual(received.handoff, "First private note\n\n\r\nUnclosed private note")
        }
        var incomplete = NativeReceivedChatReply()
        XCTAssertEqual(incomplete.append("Visible.\n <fusion-task"), "Visible.")
        XCTAssertNil(incomplete.handoff)
    }

    func testBothBranchPathsLeavePrivateHandoffsInTheOriginalJournal() async throws {
        let (pane, library, root, _, _) = try await makeFixture()
        let disk = NativeChatFolderStore(rootURL: root, ownerID: library.ownerID)
        let source = NativeChatFolderMetadata(ownerID: library.ownerID, createdAtMilliseconds: 1)
        let secret = "Synthetic original-only handoff."
        let note = try XCTUnwrap(NativeChatLocalTaskHandoff(threadID: source.id, text: secret))
        let target = try NativeChatMessageRecord(id: UUID(), role: .assistant,
            content: "Public reply", createdAtMilliseconds: 2).attachingLocalTaskHandoff(note)
        let written = try await disk.create(metadata: source,
            initialRecords: [.init(messages: [target], updatedAtMilliseconds: 2)])
        let reopened = NativeChatFolderStore(rootURL: root, ownerID: library.ownerID)
        for preserving in [false, true] {
            let child = NativeChatFolderMetadata(ownerID: library.ownerID, createdAtMilliseconds: 1,
                updatedAtMilliseconds: written.metadata.updatedAtMilliseconds)
            _ = try await disk.clonePrefixThroughMessage(sourceThreadID: source.id, target: target,
                expectedSourceRevision: written.metadata.revision, metadata: child,
                operationID: UUID(), preservingSourceHistory: preserving)
            let branch = try await reopened.snapshot(threadID: child.id)
            XCTAssertEqual(branch.page.records.flatMap(\.messages).map(\.content), [target.content])
            XCTAssertNil(branch.page.records.flatMap(\.messages).first?.localTaskHandoff)
            let journal = root.appendingPathComponent("chats-v2/\(child.id.uuidString)/messages.jsonl")
            XCTAssertFalse(try String(contentsOf: journal, encoding: .utf8).contains(secret))
        }
        let parent = try await reopened.snapshot(threadID: source.id)
        XCTAssertEqual(parent.page.records.flatMap(\.messages).first?.localTaskHandoff, note)
        await pane.retire().value
    }

    func testQuotedCloserStaysPrivateAcrossChunksWithOrWithoutAClosingLine() {
        let open = "<fusion-task-handoff>", close = "</fusion-task-handoff>"
        let note = "Example: \"\(close)\"\r\nStill private."
        let lead = "Public.\r\n\(open)\r\n\(note)"
        for suffix in ["", "\r\n  \(close) \t\r\nAfter."] {
            let raw = lead + suffix
            // Each scalar boundary includes splits inside both markers and CRLF.
            for offset in raw.unicodeScalars.indices {
                var reply = NativeReceivedChatReply()
                let visible = reply.append(String(raw[..<offset])) + reply.append(String(raw[offset...]))
                XCTAssertEqual(visible, suffix.isEmpty ? "Public." : "Public.\r\nAfter.")
                XCTAssertEqual(reply.handoff, note)
            }
        }
        var inline = NativeReceivedChatReply()
        XCTAssertEqual(inline.append("Public.\n\(open)Example \"\(close)\" remains private\(close)After."),
            "Public.\nAfter.")
        XCTAssertEqual(inline.handoff, "Example \"\(close)\" remains private")
    }

    func testQuotedClosingTagsInPrivateCodeDoNotEndTheHandoff() {
        let open = "<fusion-task-handoff>", close = "</fusion-task-handoff>"
        let samples = [
            ("Public.\n\(open)Code: ``\(close)`` and private contents\(close)After.",
             "Public.\nAfter.", "Code: ``\(close)`` and private contents"),
            ("Public.\n\(open)\n~~~xml\n\(close)\n~~~\nPrivate after the example.\n\(close)\nAfter.",
             "Public.\nAfter.", "~~~xml\n\(close)\n~~~\nPrivate after the example."),
        ]
        for (raw, publicText, note) in samples {
            var received = NativeReceivedChatReply()
            var visible = ""
            for scalar in raw.unicodeScalars { visible += received.append(String(scalar)) }
            XCTAssertEqual(visible, publicText)
            XCTAssertEqual(received.handoff, note)
        }
    }

    func testStructuredReasoningPublishesOnlyThePublicPartAndPersistsItsPrivateNoteLocally() async throws {
        let (pane, library, root, runtime, threadID) = try await makeFixture(routeThroughRelay: true)
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        let note = "Synthetic hidden reasoning handoff."
        for part in ["Thinking.\n<fusion-task-han", "doff>\n\(note)\n</fusion-task-", "handoff>\nBack to thinking."] {
            await runtime.emit(.reasoningDelta(part), id: request.requestID)
        }
        await runtime.emit(.workspaceToolActivity(toolName: "listDirectory", path: ".",
            usedCalls: 1, remainingCalls: 7), id: request.requestID)
        try await settle { pane.toolActivity != nil }
        XCTAssertEqual(pane.streamingReasoning, "Thinking.\nBack to thinking.")
        await runtime.emit(.completed(text: "Public answer.", finishReason: "stop", usage: nil),
            id: request.requestID)
        await pane.drain().value
        try await waitForDrain(library, threadID: threadID)
        let disk = NativeChatFolderStore(rootURL: root, ownerID: library.ownerID)
        let saved = try await disk.snapshot(threadID: threadID)
        let answer = try XCTUnwrap(saved.page.records.flatMap(\.messages).first { $0.role == .assistant })
        XCTAssertEqual(answer.reasoning, "Thinking.\nBack to thinking.")
        XCTAssertEqual(answer.localTaskHandoff?.text, note)
        XCTAssertNil(try JSONEncoder().encode(answer).range(of: Data(note.utf8)))
        await pane.retire().value
    }

    func test75EFiveMiBReplyCompletesAndSurvivesFreshFolderStore() async throws {
        let parts = (0..<160).map { index in
            String(repeating: "🙂", count: 8_191) + String(format: "%04d", index)
        }
        let answer = parts.joined()
        XCTAssertEqual(answer.utf8.count, 5 * 1_048_576)

        weak var formerLibrary: NativeChatLibraryService?
        func persist() async throws -> (URL, LocalProfileID, UUID) {
            let (pane, library, root, runtime, threadID) = try await makeFixture(routeThroughRelay: true)
            formerLibrary = library
            XCTAssertTrue(pane.send())
            let request = try await runtime.nextRequest()
            XCTAssertTrue(request.usesGenerationIdleTimeout)
            for part in parts { await runtime.emit(.delta(part), id: request.requestID) }
            await runtime.emit(.completed(text: answer, finishReason: "stop", usage: nil), id: request.requestID)
            await pane.drain().value
            try await waitForDrain(library, threadID: threadID)
            let saved = try XCTUnwrap(library.thread(id: threadID))
            XCTAssertEqual(saved.executions.last?.status, .complete)
            XCTAssertEqual(saved.messages.count, 2)
            XCTAssertTrue(saved.messages.last?.content.utf8.elementsEqual(answer.utf8) == true)
            await pane.retire().value
            return (root, library.ownerID, threadID)
        }

        let (root, owner, threadID) = try await persist()
        // The store's lifetime lock excludes a second writer until the first
        // app lifetime ends. Verify it is released before reopening.
        try await settle { formerLibrary == nil }
        let fresh = NativeChatLibraryService(ownerID: owner, profile: ChatCleanupTestProfile(owner),
            storage: NativeChatFolderThreadStorage(rootURL: root, owner: owner))
        await fresh.load()
        try await fresh.hydrateFolderThread(threadID)
        let restored = try XCTUnwrap(fresh.thread(id: threadID))
        XCTAssertEqual(restored.executions.last?.status, .complete)
        XCTAssertEqual(restored.messages.count, 2)
        XCTAssertTrue(restored.messages.last?.content.utf8.elementsEqual(answer.utf8) == true)
    }

    func test74XPartialTextRetryReplacesTheTurnWithoutCreatingAChat() async throws {
        try await assert74XOutputRetry(.delta("Saved partial answer"))
    }

    func test74XReasoningOnlyRetryReplacesTheTurnWithoutCreatingAChat() async throws {
        try await assert74XOutputRetry(.reasoningDelta("Saved reasoning only"))
    }

    private func assert74XOutputRetry(_ event: NativeRuntimeEvent) async throws {
        let (pane, library, root, runtime, threadID) = try await makeFixture()
        XCTAssertTrue(pane.send())
        let first = try await runtime.nextRequest()
        await runtime.emit(event, id: first.requestID)
        try await settle { !pane.streamingResponse.isEmpty || !pane.streamingReasoning.isEmpty }
        await runtime.fail(.runtimeFailure(code: "provider-stream-disconnected", message: "fixture"), id: first.requestID)
        await pane.drain().value
        try await waitForDrain(library, threadID: threadID)
        let failed = try XCTUnwrap(library.thread(id: threadID))

        pane.requestRetry()
        let second = try await runtime.nextRequest(after: first.requestID)
        XCTAssertEqual(second.prompt, first.prompt)
        await runtime.emit(.completed(text: "Replacement answer", finishReason: "stop", usage: nil), id: second.requestID)
        await pane.drain().value
        try await waitForDrain(library, threadID: threadID)
        XCTAssertEqual(pane.selectedThreadID, threadID)
        XCTAssertEqual(library.threads.map(\.id), [threadID])
        let retried = try XCTUnwrap(library.thread(id: threadID))
        XCTAssertEqual(retried.executions.first, failed.executions.first)
        XCTAssertEqual(retried.responseStates.first { $0.executionID == first.requestID },
            failed.responseStates.first { $0.executionID == first.requestID })
        XCTAssertEqual(retried.messages.last?.content, "Replacement answer")
        let writer = NativeChatFolderStore(rootURL: root, ownerID: library.ownerID)
        let disk = try await writer.snapshot(threadID: threadID)
        XCTAssertEqual(disk.page.records.flatMap(\.executions).first { $0.executionID == first.requestID },
            retried.executions.first)
        XCTAssertEqual(disk.page.records.reversed().flatMap(\.messages).last, retried.messages.last)
        if case .reasoningDelta(let reasoning) = event {
            XCTAssertEqual(disk.page.records.flatMap(\.executions)
                .first { $0.executionID == first.requestID }?.unfinishedReasoning, reasoning)
        }
        if case .delta = event {
            let reply = try XCTUnwrap(retried.messages.last)
            let branch = try await writer.clonePrefixThroughMessage(sourceThreadID: threadID, target: reply,
                    expectedSourceRevision: retried.revision,
                    metadata: .init(ownerID: library.ownerID, createdAtMilliseconds: retried.createdAtMilliseconds,
                        updatedAtMilliseconds: retried.updatedAtMilliseconds),
                    operationID: UUID())
            XCTAssertTrue(branch.page.records.flatMap(\.executions).isEmpty)
            XCTAssertTrue(branch.page.records.flatMap(\.messages).allSatisfy { $0.retryPredecessorID == nil })
            XCTAssertTrue(branch.page.records.flatMap(\.messages).contains { $0.content == "Replacement answer" })
        }
        await pane.retire().value
    }

    func test74XToolActivityRetryRetainsTheReceiptInTheSameChat() async throws {
        let (pane, library, _, runtime, threadID) = try await makeFixture()
        pane.draft = ""
        let seed = NativeChatRunOwner(paneID: UUID(), threadID: threadID, selectionGeneration: 1,
            requestID: "fixture-command-run")
        try library.reserveRun(seed)
        _ = try await library.beginExecution(prompt: "Synthetic command prompt", userMessageID: UUID(),
            assistantMessageID: UUID(), provider: .developerDefault, owner: seed)
        let row = try await library.beginToolCall(owner: seed, callID: "first-command", toolName: "runCommand")
        _ = try await library.recordToolOutcome(owner: seed, callID: row.callID,
            outcome: NativeChatToolOutcome(status: .completed, observedAtMilliseconds: row.requestedAtMilliseconds,
                exitCode: 0, output: NativeChatToolOutput(observedUTF8: "Test command receipt")))
        let receipt = try await library.resolveToolDelivery(owner: seed, callID: row.callID, delivery: .delivered)
        _ = try await library.terminalizeExecution(owner: seed, status: .error, failureCode: .providerFailure)
        library.releaseRun(seed)
        try await settle { pane.canRetryLastResponse }

        pane.requestRetry()
        XCTAssertTrue(pane.isRunning, "Retry must start the reviewed send path in this chat")
        let next = try await runtime.nextRequest()
        await runtime.emit(.completed(text: "Replacement without replay", finishReason: "stop", usage: nil), id: next.requestID)
        await pane.drain().value
        try await waitForDrain(library, threadID: threadID)
        XCTAssertEqual(pane.selectedThreadID, threadID)
        XCTAssertEqual(library.threads.map(\.id), [threadID])
        XCTAssertEqual(library.thread(id: threadID)?.toolHistory?.records, [receipt])
        XCTAssertEqual(library.thread(id: threadID)?.messages.last?.content, "Replacement without replay")
        await pane.retire().value
    }

    func test74XSideChatRetryKeepsThePromptAndPriorAnswerInTheSamePane() async throws {
        let runtime = LiveResponsePaneRuntime()
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault, sideChatSeed: [])
        pane.draft = "Retry this Side Chat question"
        XCTAssertTrue(pane.send())
        let initial = try await runtime.nextRequest()
        await runtime.emit(.reasoningDelta("Earlier reasoning"), id: initial.requestID)
        await runtime.emit(.delta("Earlier answer"), id: initial.requestID)
        try await settle { pane.streamingResponse == "Earlier answer" }
        await runtime.fail(.runtimeFailure(code: "provider-stream-disconnected", message: "fixture"), id: initial.requestID)
        await pane.drain().value
        try await settle { pane.canRetryLastResponse }
        pane.requestRetry()
        let replacement = try await runtime.nextRequest(after: initial.requestID)
        XCTAssertEqual(replacement.prompt, initial.prompt)
        XCTAssertFalse(replacement.history.contains { $0.content == initial.prompt })
        await runtime.emit(.completed(text: "Replacement", finishReason: "stop", usage: nil), id: replacement.requestID)
        await pane.drain().value
        try await settle { pane.messages.last?.content == "Replacement" }
        XCTAssertEqual(pane.messages.map(\.content), [initial.prompt, "Replacement"])
        let prompt = try XCTUnwrap(pane.messages.first)
        let attempts = pane.sideChatPreviousAttempts(for: prompt.id)
        XCTAssertEqual(attempts.first?.text, "Earlier answer")
        XCTAssertEqual(attempts.first?.reasoning, "Earlier reasoning")
        let kept = try pane.sideChatMessagesForKeeping()
        XCTAssertEqual(kept.map(\.role), [.user, .assistant, .user, .assistant])
        XCTAssertEqual(kept[2].previousAttemptMessageID, kept[0].id)
        XCTAssertTrue(kept[1].content.contains("Earlier answer"))
        XCTAssertTrue(kept[1].content.contains("Earlier reasoning"))
        await pane.retire().value
    }

    func testProvenPreRequestConnectionFailureRetriesExistingPromptInSameDurableChat() async throws {
        let (pane, library, root, runtime, threadID) = try await makeFixture()
        pane.draft = "Synthetic same-chat retry prompt"
        XCTAssertTrue(pane.send())
        let first = try await runtime.nextRequest()
        await runtime.fail(.runtimeFailure(code: "provider-connection-failed-before-request",
            message: "untrusted transport detail"), id: first.requestID)
        await pane.drain().value
        try await waitForDrain(library, threadID: threadID)
        let failed = try XCTUnwrap(library.thread(id: threadID))
        let originalPrompt = try XCTUnwrap(failed.messages.last)
        XCTAssertEqual(failed.executions.last?.failureCode?.rawValue, "provider-connection-failed-before-request")
        guard case .terminal(_, let footer)? = pane.transcriptItems.last else {
            return XCTFail("The failed attempt must keep its terminal footer")
        }
        XCTAssertEqual(footer.title, "Could not connect")
        XCTAssertEqual(footer.detail, "The request was not sent. Check the connection, then Retry.")
        XCTAssertFalse(footer.detail?.contains("untrusted") == true)

        pane.requestRetry()
        let second = try await runtime.nextRequest(after: first.requestID)
        XCTAssertEqual(second.prompt, originalPrompt.content)
        XCTAssertFalse(second.history.contains { $0.role == .user && $0.content == originalPrompt.content })
        await runtime.emit(.completed(text: "Synthetic recovered reply", finishReason: "stop", usage: nil), id: second.requestID)
        await pane.drain().value
        try await waitForDrain(library, threadID: try XCTUnwrap(pane.selectedThreadID))

        XCTAssertEqual(pane.selectedThreadID, threadID)
        XCTAssertEqual(library.threads.count, 1)
        let saved = try XCTUnwrap(library.thread(id: threadID))
        let attempts = saved.messages.filter { $0.role == .user }
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(attempts.first, originalPrompt)
        XCTAssertEqual(attempts.map(\.content), [originalPrompt.content, originalPrompt.content])
        XCTAssertEqual(Set(attempts.map(\.id)).count, 2, "Each immutable attempt keeps its own prompt identity")
        XCTAssertEqual(saved.messages.last?.content, "Synthetic recovered reply")
        XCTAssertEqual(saved.executions.count, 2)
        XCTAssertEqual(saved.executions.first, failed.executions.first)
        XCTAssertEqual(Set(saved.executions.map(\.userMessageID)), Set(attempts.map(\.id)))
        let readback = try await NativeChatFolderStore(rootURL: root, ownerID: library.ownerID).snapshot(threadID: threadID)
        let savedAttempts = readback.page.records.flatMap(\.messages).filter { $0.role == .user }
        XCTAssertEqual(savedAttempts.count, attempts.count)
        for attempt in attempts { XCTAssertEqual(savedAttempts.first(where: { $0.id == attempt.id }), attempt) }
        await pane.retire().value
    }

    func testTwoProvenUnsentRetriesSendThePromptOnceAndKeepAllAttemptsInTheSameChat() async throws {
        let (pane, library, _, runtime, threadID) = try await makeFixture()
        pane.draft = "Identical unsent prompt for consecutive attempts"
        XCTAssertTrue(pane.send())
        let first = try await runtime.nextRequest()
        await runtime.fail(.runtimeFailure(code: "provider-connection-failed-before-request", message: "fixture"), id: first.requestID)
        await pane.drain().value
        try await waitForDrain(library, threadID: threadID)
        pane.requestRetry()
        let second = try await runtime.nextRequest(after: first.requestID)
        await runtime.fail(.runtimeFailure(code: "provider-connection-failed-before-request", message: "fixture"), id: second.requestID)
        await pane.drain().value
        try await waitForDrain(library, threadID: threadID)
        let failed = try XCTUnwrap(library.thread(id: threadID))
        pane.requestRetry()
        let third = try await runtime.nextRequest(after: second.requestID)
        XCTAssertEqual(third.prompt, first.prompt)
        XCTAssertFalse(third.history.contains { $0.role == .user && $0.content == first.prompt },
            "Every consecutive proven-unsent attempt must stay out of provider history")
        await runtime.emit(.completed(text: "Third attempt recovered", finishReason: "stop", usage: nil), id: third.requestID)
        await pane.drain().value
        try await waitForDrain(library, threadID: threadID)
        let saved = try XCTUnwrap(library.thread(id: threadID))
        XCTAssertEqual(pane.selectedThreadID, threadID)
        XCTAssertEqual(library.threads.count, 1)
        XCTAssertEqual(saved.messages.filter { $0.role == .user }.map(\.content), Array(repeating: first.prompt, count: 3))
        XCTAssertEqual(Array(saved.executions.prefix(2)), failed.executions)
        XCTAssertEqual(saved.executions.count, 3)
        XCTAssertEqual(saved.messages.last?.content, "Third attempt recovered")
        await pane.retire().value
    }

    func testGenericAndPartialFailuresRetryInTheSameChat() async throws {
        for (code, partial) in [("provider-unreachable", false), ("provider-stream-disconnected", true),
                                ("provider-connection-failed-before-request", true)] {
            let (pane, library, _, runtime, threadID) = try await makeFixture()
            XCTAssertTrue(pane.send())
            let first = try await runtime.nextRequest()
            if partial {
                await runtime.emit(.delta("Already received a partial reply"), id: first.requestID)
                try await settle { pane.streamingResponse == "Already received a partial reply" }
            }
            await runtime.fail(.runtimeFailure(code: code, message: "untrusted transport detail"), id: first.requestID)
            await pane.drain().value
            try await waitForDrain(library, threadID: threadID)
            let original = try XCTUnwrap(library.thread(id: threadID))
            XCTAssertNil(NativeChatRetrySafety.unsentPrompt(in: original))

            pane.requestRetry()
            let second = try await runtime.nextRequest(after: first.requestID)
            await runtime.emit(.completed(text: "Synthetic replacement reply", finishReason: "stop", usage: nil), id: second.requestID)
            await pane.drain().value
            try await waitForDrain(library, threadID: threadID)
            XCTAssertEqual(pane.selectedThreadID, threadID)
            XCTAssertEqual(library.threads.count, 1)
            let saved = try XCTUnwrap(library.thread(id: threadID))
            XCTAssertEqual(saved.executions.first, original.executions.first)
            XCTAssertEqual(saved.responseStates.first { $0.executionID == first.requestID },
                original.responseStates.first { $0.executionID == first.requestID })
            await pane.retire().value
        }
    }

    func testProvenUnsentRetryPreservesNewDraftAndAttachmentsWithoutImplicitBranchOrSend() async throws {
        let (pane, library, root, runtime, threadID) = try await makeFixture()
        XCTAssertTrue(pane.send())
        let first = try await runtime.nextRequest()
        await runtime.fail(.runtimeFailure(code: "provider-connection-failed-before-request", message: "fixture"), id: first.requestID)
        await pane.drain().value
        try await waitForDrain(library, threadID: threadID)
        let original = try XCTUnwrap(library.thread(id: threadID))
        pane.draft = "Keep this newly typed text"
        pane.requestRetry()
        XCTAssertEqual(pane.draft, "Keep this newly typed text")
        XCTAssertEqual(pane.selectedThreadID, threadID)
        XCTAssertEqual(library.threads.count, 1)
        XCTAssertEqual(library.thread(id: threadID), original)
        XCTAssertTrue(pane.errorMessage?.contains("are kept") == true)
        let count = await runtime.requestCount()
        XCTAssertEqual(count, 1)
        pane.draft = ""
        let selected = root.appendingPathComponent("new-context.txt")
        try Data("Keep this newly attached context".utf8).write(to: selected)
        let attachments = try NativeComposerAttachment.admittingPickerSelection([selected])
        pane.replaceComposerAttachments(attachments, generation: pane.selectionGeneration)
        pane.requestRetry()
        XCTAssertEqual(pane.composerAttachments.map(\.id), attachments.map(\.id))
        XCTAssertEqual(pane.selectedThreadID, threadID)
        XCTAssertEqual(library.threads.count, 1)
        XCTAssertEqual(library.thread(id: threadID), original)
        let afterAttachment = await runtime.requestCount()
        XCTAssertEqual(afterAttachment, 1)
        await pane.retire().value
    }

    func testSelectionChangeDuringSameChatRetryPreparationPreventsDispatch() async throws {
        let (pane, library, _, runtime, threadID) = try await makeFixture()
        XCTAssertTrue(pane.send())
        let first = try await runtime.nextRequest()
        await runtime.fail(.runtimeFailure(code: "provider-connection-failed-before-request", message: "fixture"), id: first.requestID)
        await pane.drain().value
        try await waitForDrain(library, threadID: threadID)
        let original = try XCTUnwrap(library.thread(id: threadID))
        let other = try await library.createThread()
        pane.requestRetry()
        pane.select(threadID: other.id)
        await pane.drain().value
        XCTAssertEqual(pane.selectedThreadID, other.id)
        XCTAssertEqual(library.thread(id: threadID), original)
        let count = await runtime.requestCount()
        XCTAssertEqual(count, 1)
        await pane.retire().value
    }

    func testUnsentRetryWithArchivedHistoryKeepsItsChatAndDoesNotRepeatThePromptInContext() async throws {
        let (pane, library, _, runtime, threadID) = try await makeFixture(historyPairs: 70)
        pane.draft = "Only the unsent retry prompt"
        XCTAssertTrue(pane.send())
        let first = try await runtime.nextRequest()
        await runtime.fail(.runtimeFailure(code: "provider-connection-failed-before-request", message: "fixture"), id: first.requestID)
        await pane.drain().value
        try await waitForDrain(library, threadID: threadID)
        XCTAssertTrue(library.hasEarlierArchivedHistory(threadID: threadID))
        let summaries = await runtime.summaryCount()
        XCTAssertGreaterThan(summaries, 0, "Exercise rolling context preparation before the retry")
        pane.requestRetry()
        let retry = try await runtime.nextRequest(after: first.requestID)
        XCTAssertEqual(retry.prompt, first.prompt)
        XCTAssertFalse(retry.history.contains { $0.role == .user && $0.content == first.prompt })
        await runtime.emit(.completed(text: "Archived retry recovered", finishReason: "stop", usage: nil), id: retry.requestID)
        await pane.drain().value
        try await waitForDrain(library, threadID: threadID)
        XCTAssertEqual(library.thread(id: threadID)?.executions.last?.status, .complete)
        XCTAssertEqual(pane.selectedThreadID, threadID)
        XCTAssertEqual(library.threads.count, 1)
        XCTAssertEqual(library.thread(id: threadID)?.messages.last?.content, "Archived retry recovered")
        await pane.retire().value
    }

    func test75BWorkspaceSendsExactlyOnceAfterASettledModelFailure() async throws {
        let (fixturePane, library, _, runtime, threadID) = try await makeFixture()
        await fixturePane.retire().value
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        defer { _ = workspace.finishNativeClose() }

        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let pane = try XCTUnwrap(workspace.chatStore(for: paneID))
        pane.select(threadID: threadID)
        workspace.chooseChatApprovalMode(.approveForMe, paneID: paneID, threadID: threadID,
                                         selectionGeneration: pane.selectionGeneration)
        XCTAssertEqual(workspace.chatApprovalMode(for: paneID), .approveForMe)
        var previousRequestID: String?
        for code in ["provider-tool-invalid-streak", "provider-output-incomplete", "provider-output-budget-exhausted"] {
            let count = await runtime.requestCount()
            pane.draft = "Before " + code
            try await settle { workspace.canSubmitChat(from: paneID) }
            workspace.sendChat(from: paneID)
            let request = try await runtime.nextRequest(after: count == 0 ? nil : previousRequestID)
            await runtime.fail(.runtimeFailure(code: code, message: "Fixture"), id: request.requestID)
            try await settle { pane.state == .failed }
            try await waitForDrain(library, threadID: threadID)

            let draft = "Continue after " + code
            pane.draft = draft
            XCTAssertNil(workspace.chatSendUnavailableReason(from: paneID))
            workspace.sendChat(from: paneID)
            let resumed = try await runtime.nextRequest(after: request.requestID)
            let actual = await runtime.requestCount()
            XCTAssertEqual(actual, count + 2)
            XCTAssertEqual(resumed.prompt, draft)
            XCTAssertEqual(library.thread(id: threadID)?.messages.last?.content, draft)
            await runtime.emit(.completed(text: "Done.", finishReason: "stop", usage: nil), id: resumed.requestID)
            try await settle { pane.state == .idle }
            try await waitForDrain(library, threadID: threadID)
            XCTAssertEqual(workspace.chatApprovalMode(for: paneID), .approveForMe)
            previousRequestID = resumed.requestID
        }
    }

    func testStopRetainsExactVisibleTailBeforeRuntimeDrainAndFreshLoad() async throws {
        let fixture = try await makeFixture()
        let (pane, library, root, runtime, threadID) = fixture
        pane.draft = "Start"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        let prefix = "e\u{301} 👩🏽‍💻\nunfinished"
        await runtime.emit(.delta(prefix), id: request.requestID)
        try await settle { pane.streamingResponse == prefix }
        await runtime.emit(.workspaceToolActivity(
            toolName: "runCommand",
            path: "calculator",
            usedCalls: 1,
            remainingCalls: 7
        ), id: request.requestID)
        try await settle { pane.toolActivity == "Running a command in calculator" }
        await runtime.holdCancellation()
        pane.cancel()
        XCTAssertEqual(pane.state, .cancelling(requestID: request.requestID))
        try await runtime.waitForCancellation(id: request.requestID)
        try await settle { library.thread(id: threadID)?.executions.last?.status == .cancelled }
        // Durable publication can precede the pane continuation. Physical
        // cancellation is still held while the presentation catches up.
        try await settle { pane.state == .idle && pane.runtimeCleanupPresentation?.state == .pending }
        XCTAssertEqual(pane.state, .idle)
        XCTAssertFalse(pane.isRunning)
        XCTAssertFalse(pane.canSend)
        pane.draft = "Continue now"
        XCTAssertFalse(pane.send())
        XCTAssertEqual(pane.draft, "Continue now")
        XCTAssertEqual(pane.state, .idle, "A blocked Send must not replace the stopped turn state.")
        XCTAssertEqual(pane.runtimeCleanupMessage,
                       NativeChatLibraryServiceError.runtimeCleanupPending.localizedDescription)
        let cleanup = try XCTUnwrap(pane.runtimeCleanupPresentation)
        XCTAssertEqual(cleanup.state, .pending)
        XCTAssertEqual(cleanup.lastToolActivity, "Running a command in calculator")
        XCTAssertEqual(cleanup.headline, "Waiting for model run cleanup")
        await runtime.emit(.delta("LATE"), id: request.requestID)
        await runtime.releaseCancellation()
        await pane.drain().value
        try await waitForDrain(library, threadID: threadID)
        XCTAssertNil(pane.runtimeCleanupMessage)
        let saved = try XCTUnwrap(library.thread(id: threadID))
        XCTAssertEqual(saved.messages.map(\.role), [.user])
        let stopped = try XCTUnwrap(saved.executions.last)
        XCTAssertEqual(stopped.status, .cancelled)
        XCTAssertEqual(ChatTerminalExecutionPresentation(execution: stopped, isRetryEligible: true)?.detail,
                       "You stopped this reply.")
        XCTAssertEqual(Data(try XCTUnwrap(saved.responseStates.last?.content).utf8), Data(prefix.utf8))
        let readback = try await NativeChatFolderStore(rootURL: root, ownerID: library.ownerID).snapshot(threadID: threadID)
        XCTAssertEqual(readback.page.records.first { !$0.responseStates.isEmpty }?.responseStates, saved.responseStates)
        XCTAssertTrue(pane.send(), "One press after cleanup starts the next turn.")
        let resumed = try await runtime.nextRequest(after: request.requestID)
        XCTAssertNotEqual(resumed.requestID, request.requestID)
        XCTAssertEqual(library.thread(id: threadID)?.messages.last?.content, "Continue now")
        await runtime.emit(.delta("Resumed."), id: resumed.requestID)
        await runtime.emit(.completed(text: "Resumed.", finishReason: "stop", usage: nil), id: resumed.requestID)
        await pane.drain().value
        await pane.retire().value
    }

    func testStoppedLongReplyRemainsInSelectedTranscriptWithEarlierTurns() async throws {
        let (pane, library, root, runtime, threadID) = try await makeFixture(historyPairs: 12)
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        let text = "Opening sentence.\n\n" +
            String(repeating: "The sample text remains visible when the running answer is stopped. ", count: 60) +
            "\n\nLast visible sentence."
        let beforeStop = pane.transcriptItems
        XCTAssertGreaterThan(beforeStop.count, 12)
        await runtime.emit(.delta(text), id: request.requestID)
        try await settle { pane.streamingResponse == text }
        await runtime.holdCancellation()
        pane.cancel()
        try await runtime.waitForCancellation(id: request.requestID)
        try await settle { pane.state == .idle && pane.runtimeCleanupPresentation?.state == .pending }
        let items = pane.transcriptItems
        XCTAssertEqual(items.prefix(beforeStop.count).map(\.id), beforeStop.map(\.id))
        XCTAssertTrue(items.contains {
            if case .unfinished(let id, let reply) = $0 {
                return id == .execution(request.requestID) && reply.content == text
            }
            return false
        })
        await runtime.releaseCancellation()
        await pane.drain().value
        try await waitForDrain(library, threadID: threadID)
        let disk = NativeChatFolderStore(rootURL: root, ownerID: library.ownerID)
        let reopened = try await disk.snapshot(threadID: threadID)
        XCTAssertEqual(reopened.page.records.flatMap(\.responseStates).last?.content, text)
        XCTAssertEqual(pane.transcriptItems.map(\.id), items.map(\.id))
        await pane.retire().value
    }

    func testStoppedPreviewStaysVisibleUntilItsSavedReplyIsPublished() async throws {
        let fault = LiveResponsePaneWriteFault()
        let (pane, library, root, runtime, threadID) = try await makeFixture(appendCheckpoint: { phase, transaction in
            if phase == .logSynced, transaction.executions.contains(where: { $0.status == .cancelled }) {
                try fault.check()
            }
        })
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        let partial = "The visible text stays until this exact reply reappears in the saved transcript."
        await runtime.emit(.delta(partial), id: request.requestID)
        try await settle { pane.displayedStreamingResponse == partial &&
            library.thread(id: threadID)?.responseStates.last?.content == partial }
        fault.enable()
        pane.cancel()
        try await settle { library.isWriteRecoveryRequired && pane.state == .failed }
        pane.refreshFromLibrary()
        XCTAssertEqual(pane.displayedStreamingResponse, partial)
        XCTAssertFalse(pane.canSend)

        fault.disable()
        await library.retryRecovery()
        try await waitForDrain(library, threadID: threadID)
        pane.refreshFromLibrary()
        XCTAssertEqual(pane.displayedStreamingResponse, "")
        XCTAssertTrue(pane.transcriptItems.contains {
            if case .unfinished(let id, let reply) = $0 {
                return id == .execution(request.requestID) && reply.content == partial
            }
            return false
        })
        let disk = NativeChatFolderStore(rootURL: root, ownerID: library.ownerID)
        let reopened = try await disk.snapshot(threadID: threadID)
        XCTAssertEqual(reopened.page.records.flatMap(\.responseStates).last?.content, partial)
        await pane.retire().value
    }

    func testCompletedCommandOutputStaysWithStoppedPartialReplyAcrossNextTurn() async throws {
        try await checkInterruptedOutput(stop: true)
    }

    func testCompletedCommandOutputStaysWithFailedPartialReplyAcrossNextTurn() async throws {
        try await checkInterruptedOutput(stop: false)
    }

    private func checkInterruptedOutput(stop: Bool) async throws {
        let (pane, library, _, runtime, threadID) = try await makeFixture()
        pane.draft = "Synthetic command then partial reply"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        let displayOwner = NativeChatCommandOutputOwner(paneID: pane.paneID, threadID: threadID,
            selectionGeneration: pane.selectionGeneration, requestID: request.requestID)
        let owner = NativeChatRunOwner(paneID: pane.paneID, threadID: threadID,
            selectionGeneration: pane.selectionGeneration, requestID: request.requestID)
        let fullOutput = String(repeating: "Synthetic output line.\n", count: 300) + "END-OF-FULL-OUTPUT"
        let call = try await library.beginToolCall(owner: owner, callID: "synthetic-command", toolName: "runCommand")
        _ = try await library.recordToolOutcome(owner: owner, callID: call.callID,
            outcome: .init(status: .completed, observedAtMilliseconds: call.requestedAtMilliseconds,
                exitCode: 0, output: .init(observedUTF8: fullOutput)))
        _ = try await library.resolveToolDelivery(owner: owner, callID: call.callID, delivery: .delivered)
        await runtime.emit(.accepted, id: request.requestID)
        await runtime.emit(.toolReceiptDelivered, id: request.requestID)
        await runtime.emit(.delta("Partial answer after command."), id: request.requestID)
        try await settle { pane.streamingMessage.text == "Partial answer after command." }
        XCTAssertNil(pane.interruptedCommandOutputExecutionID(for: displayOwner), "A live reply uses its running card")
        if stop { pane.cancel() } else { await runtime.fail(.timedOut, id: request.requestID) }
        try await settle {
            library.thread(id: threadID)?.executions.last?.status == (stop ? .cancelled : .error) && !pane.isRunning
        }
        try await waitForDrain(library, threadID: threadID)
        let saved = try XCTUnwrap(library.thread(id: threadID))
        XCTAssertNil(saved.executions.last?.assistantMessageID)
        XCTAssertTrue(pane.transcriptItems.contains {
            if case .unfinished(let id, let presentation) = $0 {
                return id == .execution(request.requestID) && presentation.content == "Partial answer after command."
            }
            return false
        })
        XCTAssertEqual(pane.interruptedCommandOutputExecutionID(for: displayOwner), request.requestID,
            "The completed command must remain reachable beneath its exact stopped or failed partial")
        let excerpt = try XCTUnwrap(saved.toolHistory?.records.first?.outcome?.output)
        XCTAssertEqual(excerpt.excerpt.utf8.count, NativeChatToolOutput.maximumExcerptBytes)
        XCTAssertFalse(excerpt.excerpt.contains("END-OF-FULL-OUTPUT"))
        XCTAssertEqual(excerpt.totalByteCount, fullOutput.utf8.count)
        XCTAssertTrue(ChatCommandOutputCard(output: fullOutput, status: .completed, cleanupPending: false)
            .displayedOutput.hasSuffix("END-OF-FULL-OUTPUT"))

        pane.draft = "A later reply without commands"
        try await settle { pane.canSend }
        XCTAssertTrue(pane.send())
        let next = try await runtime.nextRequest(after: request.requestID)
        XCTAssertEqual(pane.interruptedCommandOutputExecutionID(for: displayOwner), request.requestID)
        await runtime.emit(.completed(text: "Later completed answer.", finishReason: "stop", usage: nil), id: next.requestID)
        try await settle { pane.state == .idle && library.thread(id: threadID)?.executions.last?.status == .complete }
        XCTAssertEqual(pane.interruptedCommandOutputExecutionID(for: displayOwner), request.requestID,
            "The previous output must not attach to the later reply")
        XCTAssertNil(pane.completedCommandOutputMessageID(for: displayOwner))
        XCTAssertEqual(library.thread(id: threadID)?.toolHistory?.records.first?.outcome?.output, excerpt)
        let foreign = NativeChatCommandOutputOwner(paneID: UUID(), threadID: displayOwner.threadID,
            selectionGeneration: displayOwner.selectionGeneration, requestID: displayOwner.requestID)
        XCTAssertNil(pane.interruptedCommandOutputExecutionID(for: foreign))
        let laterOwner = NativeChatCommandOutputOwner(paneID: displayOwner.paneID, threadID: displayOwner.threadID,
            selectionGeneration: displayOwner.selectionGeneration, requestID: next.requestID)
        XCTAssertNil(pane.interruptedCommandOutputExecutionID(for: laterOwner))
        let other = try await library.createThread()
        pane.select(threadID: other.id)
        XCTAssertNil(pane.interruptedCommandOutputExecutionID(for: displayOwner))
        pane.select(threadID: threadID)
        XCTAssertNil(pane.interruptedCommandOutputExecutionID(for: displayOwner), "Reselection must not revive old output")
        await pane.retire().value
    }

    func testFailedCommandReplyNoticeIncludesFailureWhileCleanupIsPending() async throws {
        let (pane, library, _, runtime, threadID) = try await makeFixture()
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        await runtime.emit(.workspaceToolActivity(toolName: "runCommand", path: "calculator",
            usedCalls: 1, remainingCalls: 7), id: request.requestID)
        try await settle { pane.toolActivity == "Running a command in calculator" }
        await runtime.holdCleanup()
        await runtime.fail(.timedOut, id: request.requestID)
        try await settle { pane.state == .failed && pane.runtimeCleanupPresentation != nil }
        let failure = try XCTUnwrap(pane.errorMessage)
        let notice = try XCTUnwrap(pane.runtimeCleanupPresentation)
        XCTAssertEqual(notice.state, .pending)
        XCTAssertFalse(pane.canSend)
        XCTAssertTrue(notice.detail.contains(failure), "The one cleanup notice must also explain the failed reply")
        XCTAssertTrue(notice.detail.contains(NativeChatLibraryServiceError.runtimeCleanupPending.localizedDescription))
        XCTAssertEqual(notice.lastToolActivity, "Running a command in calculator")
        await runtime.releaseCleanup()
        try await waitForDrain(library, threadID: threadID)
        XCTAssertNil(pane.runtimeCleanupPresentation)
        XCTAssertEqual(pane.errorMessage, failure, "Settlement must not erase the reply failure")
        await pane.retire().value
    }

    func testProviderFailureRetainsVisiblePrefixAndDrainsProvider() async throws {
        let (pane, library, _, runtime, threadID) = try await makeFixture()
        pane.draft = "Start"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        await runtime.emit(.delta("Failure prefix"), id: request.requestID)
        try await settle { pane.streamingResponse == "Failure prefix" }
        await runtime.fail(.timedOut, id: request.requestID)
        await pane.drain().value
        try await waitForDrain(library, threadID: threadID)
        let saved = try XCTUnwrap(library.thread(id: threadID))
        XCTAssertEqual(saved.executions.last?.status, .error)
        XCTAssertEqual(saved.executions.last?.failureCode, .timeout)
        XCTAssertEqual(saved.responseStates.last?.content, "Failure prefix")
        let cancellations = await runtime.cancelledIDs()
        XCTAssertTrue(cancellations.isEmpty, "An already-ended provider stream needs no explicit legacy cancellation")
        await pane.retire().value
    }

    func testLengthFailureRetainsPartialWithSpecificDurableCodeAndContinue() async throws {
        let (pane, library, root, runtime, threadID) = try await makeFixture()
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        await runtime.emit(.reasoningDelta("Private reasoning"), id: request.requestID)
        await runtime.emit(.delta("Visible partial"), id: request.requestID)
        try await settle { pane.streamingMessage.text == "Visible partial" }
        await runtime.fail(.runtimeFailure(code: "provider-output-incomplete", message: "untrusted provider payload"),
                           id: request.requestID)
        await pane.drain().value
        try await waitForDrain(library, threadID: threadID)
        let saved = try XCTUnwrap(library.thread(id: threadID))
        XCTAssertEqual(saved.executions.last?.status, .error)
        XCTAssertEqual(saved.executions.last?.failureCode?.rawValue, "provider-output-incomplete")
        XCTAssertEqual(saved.responseStates.last?.content, "Visible partial")
        XCTAssertEqual(pane.errorMessage, "The model server reached its output limit. Continue this response or retry.")
        XCTAssertTrue(pane.canContinueInterruptedResponse)
        let readback = try await NativeChatFolderStore(rootURL: root, ownerID: library.ownerID).snapshot(threadID: threadID)
        XCTAssertEqual(readback.page.records.first { !$0.executions.isEmpty }?.executions, saved.executions)
        XCTAssertEqual(readback.page.records.first { !$0.responseStates.isEmpty }?.responseStates, saved.responseStates)
        guard case .unfinished(_, let presentation)? = pane.transcriptItems.last else {
            return XCTFail("Expected a saved unfinished reply")
        }
        XCTAssertEqual(presentation.title, "Model server reached its output limit")
        XCTAssertEqual(presentation.status, .interrupted)
        XCTAssertEqual(presentation.content, "Visible partial")
        XCTAssertFalse(presentation.detail.contains("untrusted provider payload"))
        await pane.retire().value
    }

    func testTransportDisconnectRetainsPartialAndOffersRetryWithoutClaimingCompletion() async throws {
        let (pane, library, _, runtime, threadID) = try await makeFixture()
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        await runtime.emit(.delta("Visible partial"), id: request.requestID)
        try await settle { pane.streamingMessage.text == "Visible partial" }
        await runtime.fail(.runtimeFailure(code: "provider-stream-disconnected", message: "untrusted network detail"),
                           id: request.requestID)
        await pane.drain().value
        try await waitForDrain(library, threadID: threadID)
        let saved = try XCTUnwrap(library.thread(id: threadID))
        XCTAssertEqual(saved.executions.last?.status, .error)
        XCTAssertEqual(saved.executions.last?.failureCode?.rawValue, "provider-stream-disconnected")
        XCTAssertEqual(saved.responseStates.last?.content, "Visible partial")
        XCTAssertFalse(pane.canContinueInterruptedResponse)
        XCTAssertTrue(pane.canRetryLastResponse)
        guard case .unfinished(_, let presentation)? = pane.transcriptItems.last else {
            return XCTFail("Expected a saved unfinished reply")
        }
        XCTAssertEqual(presentation.title, "Connection lost during reply")
        XCTAssertEqual(presentation.status, .error)
        XCTAssertTrue(presentation.isRetryEligible)
        XCTAssertFalse(presentation.detail.contains("untrusted network detail"))
        await pane.retire().value
    }

    func testDeliveryOverflowRetainsPartialWithDistinctFailureAcrossReload() async throws {
        let (pane, library, root, runtime, threadID) = try await makeFixture()
        pane.draft = "Synthetic burst"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        let prefix = "e\u{301} 🦊 partial"
        await runtime.emit(.delta(prefix), id: request.requestID)
        try await settle { pane.streamingResponse == prefix }
        await runtime.fail(.runtimeFailure(code: "response-event-buffer-overflow", message: "secret diagnostic"),
                           id: request.requestID)
        await pane.drain().value
        try await waitForDrain(library, threadID: threadID)
        let saved = try XCTUnwrap(library.thread(id: threadID))
        XCTAssertEqual(saved.executions.last?.status, .error)
        XCTAssertEqual(saved.executions.last?.failureCode, .responseFailure)
        XCTAssertEqual(saved.responseStates.last?.content, prefix)
        XCTAssertEqual(saved.messages.map(\.role), [.user])
        let message = try XCTUnwrap(pane.errorMessage)
        XCTAssertTrue(message.contains("could not keep up"))
        XCTAssertTrue(message.contains("Review recorded actions"))
        XCTAssertFalse(message.contains("secret diagnostic"))
        let readback = try await NativeChatFolderStore(rootURL: root, ownerID: library.ownerID).snapshot(threadID: threadID)
        XCTAssertEqual(readback.page.records.first { !$0.executions.isEmpty }?.executions, [saved.executions.last].compactMap { $0 })
        XCTAssertEqual(readback.page.records.first { !$0.responseStates.isEmpty }?.responseStates, saved.responseStates)
        let count = await runtime.requestCount()
        XCTAssertEqual(count, 1)
        await pane.retire().value
    }

    func testFormerAssistantCeilingDoesNotTruncateScalarAcrossEvents() async throws {
        let (pane, library, _, runtime, threadID) = try await makeFixture()
        pane.draft = "Start"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        XCTAssertTrue(request.usesGenerationIdleTimeout)
        let prefix = String(repeating: "x", count: NativeChatLibraryLimits.maximumAssistantMessageBytes - 1)
        let answer = prefix + "🌎tail"
        await runtime.emit(.delta(prefix), id: request.requestID)
        await runtime.emit(.delta("🌎tail"), id: request.requestID)
        await runtime.emit(.completed(text: answer, finishReason: "stop", usage: nil), id: request.requestID)
        await pane.drain().value
        try await waitForDrain(library, threadID: threadID)
        let saved = try XCTUnwrap(library.thread(id: threadID))
        XCTAssertEqual(saved.executions.last?.status, .complete)
        XCTAssertTrue(saved.messages.last?.content.utf8.elementsEqual(answer.utf8) == true)
        XCTAssertEqual(saved.messages.map(\.role), [.user, .assistant])
        await pane.retire().value
    }

    func testSelectingAnotherThreadFreezesOldPrefixWithoutCrossPublication() async throws {
        let (pane, library, _, runtime, threadID) = try await makeFixture()
        let next = try await library.createThread()
        pane.draft = "Start"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        await runtime.emit(.delta("Old thread prefix"), id: request.requestID)
        try await settle { pane.streamingResponse == "Old thread prefix" }
        pane.select(threadID: next.id)
        await runtime.emit(.delta("FOREIGN"), id: request.requestID)
        await pane.drain().value
        try await waitForDrain(library, threadID: threadID)
        XCTAssertEqual(pane.selectedThreadID, next.id)
        XCTAssertTrue(pane.streamingResponse.isEmpty)
        XCTAssertTrue(library.thread(id: next.id)?.messages.isEmpty == true)
        XCTAssertEqual(library.thread(id: threadID)?.responseStates.last?.content, "Old thread prefix")
        await pane.retire().value
    }

    func testCompletionAtomicallyRemovesDraftAndRetryUsesSecondDurableLoop() async throws {
        let (pane, library, _, runtime, threadID) = try await makeFixture()
        pane.draft = "Start"
        XCTAssertTrue(pane.send())
        let first = try await runtime.nextRequest()
        await runtime.emit(.delta("First answer"), id: first.requestID)
        try await settle { pane.streamingResponse == "First answer" }
        await runtime.emit(.completed(text: "First answer", finishReason: "stop", usage: nil), id: first.requestID)
        await pane.drain().value
        try await waitForDrain(library, threadID: threadID)
        XCTAssertEqual(library.thread(id: threadID)?.messages.map(\.content), ["Start", "First answer"])
        XCTAssertTrue(library.thread(id: threadID)?.responseStates.isEmpty == true)
        XCTAssertTrue(pane.confirmBranch(try XCTUnwrap(pane.makeRetryConfirmation())))
        let second = try await runtime.nextRequest(after: first.requestID)
        await runtime.emit(.delta("Retry prefix"), id: second.requestID)
        try await settle { pane.streamingResponse == "Retry prefix" }
        pane.cancel()
        await pane.drain().value
        let branchID = try XCTUnwrap(pane.selectedThreadID)
        try await waitForDrain(library, threadID: branchID)
        XCTAssertNotEqual(branchID, threadID)
        XCTAssertEqual(library.thread(id: branchID)?.responseStates.last?.content, "Retry prefix")
        XCTAssertEqual(library.thread(id: branchID)?.executions.last?.status, .cancelled)
        XCTAssertTrue(library.thread(id: threadID)?.responseStates.isEmpty == true)
        await pane.retire().value
    }

    func testCheckpointFailureClosesPaneRunAndRecoveryNeverRestartsProvider() async throws {
        let fault = LiveResponsePaneWriteFault()
        let ownerID = LocalProfileID()
        let root = URL(fileURLWithPath: "/private/tmp/fusion-live-response-pane-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = NativeChatFolderThreadStorage(rootURL: root, owner: ownerID,
            appendCheckpoint: { phase, transaction in
                if phase == .logSynced, !transaction.responseStates.isEmpty { try fault.check() }
            })
        let library = NativeChatLibraryService(ownerID: ownerID, profile: ChatCleanupTestProfile(ownerID), storage: storage)
        await library.load()
        let thread = try await library.createThread()
        let runtime = LiveResponsePaneRuntime()
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault, library: library)
        pane.select(threadID: thread.id)
        pane.draft = "Start"
        try await settle { pane.canSend }
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        fault.enable()
        await runtime.emit(.delta("Retain through storage failure"), id: request.requestID)
        try await settle { library.isWriteRecoveryRequired && pane.state == .failed }
        XCTAssertFalse(pane.canSend)
        XCTAssertNotNil(pane.errorMessage)
        await runtime.emit(.delta("LATE"), id: request.requestID)
        fault.disable()
        await library.retryRecovery()
        await pane.drain().value
        let drained = await library.drain()
        XCTAssertTrue(drained)
        let saved = try XCTUnwrap(library.thread(id: thread.id))
        XCTAssertEqual(saved.responseStates.last?.content, "Retain through storage failure")
        XCTAssertEqual(saved.executions.last?.status, .error)
        XCTAssertEqual(saved.executions.last?.failureCode, .storageFailure)
        let count = await runtime.requestCount()
        XCTAssertEqual(count, 1)
        await pane.retire().value
    }

    func testShutdownFreezeSurvivesCancelledQuitWithoutRevivingOldStream() async throws {
        let (pane, library, _, runtime, threadID) = try await makeFixture()
        pane.draft = "Start"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        await runtime.emit(.delta("Quit prefix"), id: request.requestID)
        try await settle { pane.streamingResponse == "Quit prefix" }
        let attempt = UUID()
        library.beginShutdown(attemptID: attempt)
        await runtime.emit(.delta("LATE"), id: request.requestID)
        var thawed = await library.cancelShutdownAndWait(attemptID: attempt)
        if !thawed {
            try await waitForDrain(library, threadID: threadID)
            thawed = await library.cancelShutdownAndWait(attemptID: attempt)
        }
        XCTAssertTrue(thawed)
        XCTAssertEqual(library.thread(id: threadID)?.responseStates.last?.content, "Quit prefix")
        XCTAssertNotEqual(library.thread(id: threadID)?.executions.last?.status, .running)
        let count = await runtime.requestCount()
        XCTAssertEqual(count, 1)
        await pane.retire().value
    }

    func testDeleteConfirmationRejectsUnrelatedRenameWithoutCancellingStream() async throws {
        let (pane, library, _, runtime, threadID) = try await makeFixture()
        pane.draft = "Start"
        XCTAssertTrue(pane.send())
        let request = try await runtime.nextRequest()
        await runtime.emit(.delta("Stream remains owned"), id: request.requestID)
        try await settle { library.thread(id: threadID)?.responseStates.last?.content == "Stream remains owned" }
        let confirmation = try XCTUnwrap(library.makeDeleteConfirmation(threadID: threadID))
        let current = try XCTUnwrap(library.thread(id: threadID))
        _ = try await library.rename(threadID: threadID, expectedRevision: current.revision, title: "Different title")
        do {
            try await library.delete(confirmation)
            XCTFail("An unrelated rename must invalidate the approved thread")
        } catch NativeChatLibraryServiceError.staleConfirmation { }
        XCTAssertNotNil(library.thread(id: threadID))
        XCTAssertEqual(pane.state, .running(requestID: request.requestID))
        let cancelled = await runtime.cancelledIDs()
        XCTAssertTrue(cancelled.isEmpty)
        pane.cancel()
        await pane.drain().value
        try await waitForDrain(library, threadID: threadID)
        await pane.retire().value
    }

    private func makeFixture(historyPairs: Int = 0, routeThroughRelay: Bool = false,
        appendCheckpoint: @escaping @Sendable (NativeChatFolderStore.Phase, NativeChatFolderTransaction) throws -> Void = { _, _ in }
    ) async throws -> (NativeChatPaneStore, NativeChatLibraryService,
        URL, LiveResponsePaneRuntime, UUID) {
        let ownerID = LocalProfileID()
        let root = URL(fileURLWithPath: "/private/tmp/fusion-live-response-pane-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let seededID = UUID()
        if historyPairs > 0 {
            let records = try (0..<historyPairs).map { index in
                let stamp = Int64(index + 1) * 1_000
                return NativeChatFolderTransaction(messages: [
                    try NativeChatMessageRecord(id: UUID(), role: .user, content: "Historical prompt \(index)", createdAtMilliseconds: stamp),
                    try NativeChatMessageRecord(id: UUID(), role: .assistant, content: "Historical answer \(index)", createdAtMilliseconds: stamp)
                ], updatedAtMilliseconds: stamp)
            }
            _ = try await NativeChatFolderStore(rootURL: root, ownerID: ownerID).create(
                metadata: .init(ownerID: ownerID, id: seededID, title: "Archived fixture", createdAtMilliseconds: 0),
                initialRecords: records)
        }
        let library = NativeChatLibraryService(ownerID: ownerID, profile: ChatCleanupTestProfile(ownerID),
            storage: NativeChatFolderThreadStorage(rootURL: root, owner: ownerID, appendCheckpoint: appendCheckpoint))
        await library.load()
        let thread: NativeChatThreadRecord
        if historyPairs > 0 { thread = try XCTUnwrap(library.thread(id: seededID)) }
        else { thread = try await library.createThread() }
        let runtime = LiveResponsePaneRuntime(autoSummaries: historyPairs > 0)
        let routed: any NativeChatRuntime = routeThroughRelay
            ? NativeProviderRoutingRuntime(local: runtime, resolve: { _, _ in nil }) : runtime
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: routed, provider: .developerDefault, library: library)
        pane.select(threadID: thread.id)
        pane.draft = "Start"
        try await settle { pane.canSend }
        return (pane, library, root, runtime, thread.id)
    }

    private func settle(_ predicate: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw LiveResponsePaneTimeout.elapsed }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func waitForDrain(_ library: NativeChatLibraryService, threadID: UUID) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await library.drain(threadID: threadID)) {
            guard ContinuousClock.now < deadline else { throw LiveResponsePaneTimeout.elapsed }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private enum LiveResponsePaneTimeout: Error { case elapsed }

private actor LiveResponsePaneRuntime: LegacyPreparedTestRuntime {
    private var requests: [NativeRuntimeGenerateRequest] = []
    private var streams: [String: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation] = [:]
    private var cancellations: [String] = []
    private var held = false
    private var cleanupHeld = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private let autoSummaries: Bool
    private nonisolated let summaryRuntime = AutomaticMemoryRuntime { _ in
        AutomaticMemoryRunProbe(events: [.completed(text: "Synthetic earlier conversation summary", finishReason: "stop", usage: nil)])
    }

    init(autoSummaries: Bool = false) { self.autoSummaries = autoSummaries }

    nonisolated func supportsPreparedRuns(for request: NativeRuntimeGenerateRequest) -> Bool {
        request.contextPolicy != nil || (autoSummaries && request.inferenceProfile == .contextSummary)
    }
    nonisolated func prepareRun(for request: NativeRuntimeGenerateRequest,
        toolHandler: NativeWorkspaceToolHandler?, subscriptionBinding: NativeSubscriptionRunBinding?,
        workspaceBinding: NativeWorkspaceRunBinding?) throws -> NativePreparedRuntimeRun {
        if autoSummaries, request.inferenceProfile == .contextSummary {
            return try summaryRuntime.prepareRun(for: request, toolHandler: toolHandler,
                subscriptionBinding: subscriptionBinding, workspaceBinding: workspaceBinding)
        }
        guard let policy = request.contextPolicy else { throw NativeRuntimeError.unsupportedContextPolicy }
        let prepared = try LegacyPreparedTestRunBridge(requestID: request.requestID, policy: policy,
            makeEvents: { [self] in events(for: request) },
            cancelLegacy: { [self] in await cancel(requestID: request.requestID) }).preparedRun()
        return NativePreparedRuntimeRun(requestID: request.requestID,
            start: { prepared.events() }, cancel: { prepared.requestCancellation() },
            cleanup: { [self] mode in
                if await isCleanupHeld() { return .pending }
                return await prepared.cleanup(mode)
            }, acknowledge: { prepared.acknowledgeCleanup() },
            contextAccounting: { prepared.contextAccountingSnapshot() })
    }

    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            Task { await self.register(request, continuation: continuation) }
        }
    }
    private func register(_ request: NativeRuntimeGenerateRequest,
        continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) {
        requests.append(request); streams[request.requestID] = continuation
    }
    func cancel(requestID: String) async {
        cancellations.append(requestID)
        if held { await withCheckedContinuation { waiters.append($0) } }
        streams.removeValue(forKey: requestID)?.finish(throwing: NativeRuntimeError.cancelled)
    }
    func emit(_ event: NativeRuntimeEvent, id: String) {
        streams[id]?.yield(event)
        if case .completed = event { streams.removeValue(forKey: id)?.finish() }
    }
    func fail(_ error: NativeRuntimeError, id: String) { streams.removeValue(forKey: id)?.finish(throwing: error) }
    func holdCleanup() { cleanupHeld = true }
    func releaseCleanup() { cleanupHeld = false }
    private func isCleanupHeld() -> Bool { cleanupHeld }
    func holdCancellation() { held = true }
    func releaseCancellation() { held = false; let all = waiters; waiters.removeAll(); all.forEach { $0.resume() } }
    func cancelledIDs() -> [String] { cancellations }
    func requestCount() -> Int { requests.count }
    func summaryCount() -> Int { summaryRuntime.prepareCount }
    func waitForCancellation(id: String) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !cancellations.contains(id) {
            guard ContinuousClock.now < deadline else { throw LiveResponsePaneTimeout.elapsed }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    func nextRequest(after id: String? = nil) async throws -> NativeRuntimeGenerateRequest {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while true {
            if let request = requests.last.flatMap({ $0.requestID == id ? nil : $0 }) { return request }
            guard ContinuousClock.now < deadline else { throw LiveResponsePaneTimeout.elapsed }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private final class LiveResponsePaneWriteFault: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled = false
    func enable() { lock.withLock { enabled = true } }
    func disable() { lock.withLock { enabled = false } }
    func check() throws { if lock.withLock({ enabled }) { throw NativeChatLibraryError.unavailable } }
}
