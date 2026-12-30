import Foundation
import FusionCore
import Network
import XCTest
@testable import FusionMac

@MainActor
final class Native75CSendSettlementTests: XCTestCase {
    func test77FOneQueuedSendAfterInvalidToolFailureCompactsThroughLoopbackAndContinues() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/Fusion77F-compact-loopback-" + UUID().uuidString,
            isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let profile = SettlementProfile()
        let library = NativeChatLibraryService(ownerID: profile.owner, profile: profile,
            storage: NativeChatFolderThreadStorage(rootURL: root, owner: profile.owner))
        await library.load()
        let thread = try await library.createThread()
        // Between the independently resolved conversation and summary budgets:
        // this requires one summary, without manufacturing a summary-limit failure.
        let partial = String(repeating: "Synthetic inspection evidence. ", count: 900)
        let visiblePartial = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        let server = try await SettlementServer { _, index in
            index == 1 ? partial : "Loopback compacted answer"
        }
        let runtime = SettlementRuntime(url: server.url, previous: .normal,
            failFirstToolRequest: true, holdingSummaries: true)
        defer { server.stop(); runtime.releaseCleanup(); runtime.releaseHeldResponses() }
        let model = NativeModelConfiguration(provider: .init(kind: .litellm, providerId: "litellm",
            modelId: "synthetic", baseUrl: server.url.deletingLastPathComponent().absoluteString),
            contextCapacity: .init(limit: 16_384, provenance: .manual))
        let workspace = WorkspaceStore(makeChatRuntime: { runtime }, chatProvider: model.provider,
            chatConfiguration: { model })
        workspace.nativeCloseIsProtected = { true }; workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library); workspace.selectChat(threadID: thread.id)
        let pane = try XCTUnwrap(workspace.chatStore(for: workspace.layout.focusedPaneID))
        pane.draft = "Inspect synthetic source"
        try await eventually { pane.canSend }
        workspace.sendChat(from: pane.paneID)
        try await eventually("failed request awaits cleanup") {
            !pane.isRunning && library.runtimeCleanupState(threadID: thread.id) == .pending
        }
        let failed = try XCTUnwrap(library.thread(id: thread.id))
        XCTAssertEqual(failed.executions.last?.failureCode, .toolArgumentsInvalid)
        XCTAssertEqual(failed.responseStates.last?.content, visiblePartial)
        XCTAssertEqual(server.prompts, ["Inspect synthetic source"])

        let draft = "  Continue the exact loopback review.\n"
        let attachments = try NativeComposerAttachment.admittingProjectText(name: "fixture.txt",
            bytes: Data("Exact loopback attachment".utf8), existing: [])
        pane.draft = draft; pane.restoreComposerAttachments(attachments)
        workspace.sendChat(from: pane.paneID) // the only follow-up Send
        XCTAssertEqual(pane.draft, draft)
        XCTAssertEqual(pane.composerAttachments, attachments)
        XCTAssertNotNil(pane.queuedSendMessage)
        XCTAssertEqual(server.prompts.count, 1)
        runtime.releaseCleanup()
        try await eventually("summary reached the local server") { runtime.heldResponseCount == 1 }
        XCTAssertEqual(runtime.requests.last?.inferenceProfile, .contextSummary)
        XCTAssertEqual(pane.compactionStatus, .compacting)
        XCTAssertEqual(pane.draft, draft)
        XCTAssertEqual(pane.composerAttachments, attachments)
        XCTAssertEqual(library.thread(id: thread.id), failed)
        runtime.releaseHeldResponses()
        try await eventually("same Send admitted the continued answer") {
            !pane.isRunning && library.canStartRun(threadID: thread.id) && server.prompts.count == 3
        }
        XCTAssertNil(pane.errorMessage)
        let requests = runtime.requests
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(requests.filter { $0.inferenceProfile == .contextSummary }.count, 1)
        XCTAssertEqual(server.prompts, requests.map(\.prompt))
        let continued = try XCTUnwrap(requests.last)
        XCTAssertNil(continued.inferenceProfile)
        XCTAssertEqual(continued.prompt, draft.trimmingCharacters(in: .whitespacesAndNewlines))
        XCTAssertEqual(continued.attachments.map(\.bytes), [Data("Exact loopback attachment".utf8)])
        let policy = try XCTUnwrap(continued.contextPolicy)
        let inputBytes = continued.history.reduce(continued.prompt.utf8.count) { $0 + $1.content.utf8.count }
        XCTAssertLessThanOrEqual((inputBytes + 3) / 4, policy.capacityTokens - policy.outputReserveTokens)
        XCTAssertEqual(library.threads.map(\.id), [thread.id])
        let saved = try XCTUnwrap(library.thread(id: thread.id))
        XCTAssertEqual(saved.executions.first, failed.executions.first)
        XCTAssertEqual(saved.responseStates.first?.content, visiblePartial)
        XCTAssertEqual(saved.messages.filter { $0.content == continued.prompt }.count, 1)
        XCTAssertEqual(saved.messages.last?.content, "Loopback compacted answer")
        XCTAssertNotNil(library.folderRollingCheckpoints[thread.id])
        _ = await workspace.finishNativeClose()?.value
    }

    func test75MRetryImmediatelyAfterStopQueuesExactlyOnceOnItsChat() async throws {
        let (workspace, pane, library, runtime, server, threadID) = try await makeFixture(previous: .stopped)
        defer { server.stop(); runtime.releaseCleanup() }
        pane.draft = "Retry this exact question"
        workspace.sendChat(from: pane.paneID)
        try await eventually { server.prompts.count == 1 && pane.isRunning }
        workspace.stopFocusedChat()
        XCTAssertTrue(pane.canRetryLastResponse)
        workspace.retryFocusedChat()
        workspace.retryFocusedChat()
        XCTAssertEqual(server.prompts.count, 1)
        XCTAssertTrue(pane.queuedSendMessage?.contains("Retry") == true)
        runtime.releaseCleanup()
        try await eventually { server.prompts.count == 2 }
        try await eventually { !pane.isRunning && library.canStartRun(threadID: threadID) }
        XCTAssertEqual(server.prompts, ["Retry this exact question", "Retry this exact question"])
        XCTAssertEqual(library.threads.map(\.id), [threadID])
        _ = await workspace.finishNativeClose()?.value
    }

    func testNormalRetryUsesTheExactAttachmentBytesFromTheFinishedTurn() async throws {
        let (workspace, pane, library, runtime, server, threadID) = try await makeFixture(
            previous: .normal, holdingFirstRequests: 1)
        defer { server.stop(); runtime.releaseHeldResponses() }
        runtime.releaseCleanup()
        let bytes = Data("Synthetic original attachment\r\nSecond line\n".utf8)
        let admitted = try NativeComposerAttachment.admittingProjectText(
            name: "sample-notes.txt", bytes: bytes, existing: [])
        pane.restoreComposerAttachments(admitted)
        pane.draft = "Read the sample attachment"
        workspace.sendChat(from: pane.paneID)
        try await eventually("the first reply is active") { runtime.heldResponseCount == 1 && pane.isRunning }
        XCTAssertEqual(runtime.requests.first?.attachments.map(\.bytes), [bytes])
        XCTAssertTrue(pane.composerAttachments.isEmpty, "The admitted file belongs to the message while generating")
        runtime.releaseHeldResponses()
        try await eventually("the answer and its turn have settled") {
            !pane.isRunning && library.canStartRun(threadID: threadID)
        }
        XCTAssertTrue(pane.canRetryLastResponse, "The completed attachment turn needs the normal Retry")
        guard pane.canRetryLastResponse else { return }
        workspace.retryFocusedChat()
        try await eventually("the native Retry sends the original attachment") { runtime.requests.count == 2 }
        try await eventually("retry settles") { !pane.isRunning && library.canStartRun(threadID: threadID) }
        XCTAssertEqual(runtime.requests.last?.attachments.map(\.bytes), [bytes])
        XCTAssertEqual(server.prompts, ["Read the sample attachment", "Read the sample attachment"])
        XCTAssertTrue(pane.composerAttachments.isEmpty, "Retry should leave the current composer alone")
        XCTAssertEqual(library.threads.map(\.id), [threadID])
        let sent = try XCTUnwrap(library.thread(id: threadID)).messages.filter {
            $0.role == .user && $0.content == "Read the sample attachment"
        }
        XCTAssertEqual(sent.count, 2)
        XCTAssertTrue(sent.allSatisfy(\.composerAttachmentsIncluded))
        XCTAssertNil(sent.last?.previousAttemptMessageID, "The saved attachment turn remains readable by earlier builds")
        pane.select(threadID: nil)
        pane.select(threadID: threadID)
        XCTAssertTrue(pane.isRetryLastResponseAvailable, "Reopening still offers Retry with a way to recover")
        pane.requestRetry()
        XCTAssertTrue(pane.errorMessage?.contains("attach the original files or notes again") == true)
        XCTAssertEqual(runtime.requests.count, 2, "Retry without the original files must never contact the model")
        _ = await workspace.finishNativeClose()?.value
    }

    func testAttachmentStaysInComposerWhenRuntimeRefusesBeforeAcceptance() async throws {
        let (workspace, pane, library, runtime, server, threadID) = try await makeFixture(
            previous: .normal, failsBeforeFirstAcceptance: true)
        defer { server.stop() }
        runtime.releaseCleanup()
        let attachment = try NativeComposerAttachment.admittingProjectText(
            name: "sample-notes.txt", bytes: Data("Synthetic attachment".utf8), existing: [])
        pane.restoreComposerAttachments(attachment)
        pane.draft = "Read the sample attachment"
        workspace.sendChat(from: pane.paneID)
        try await eventually("the prepared run fails before acceptance") {
            runtime.requests.count == 1 && !pane.isRunning && library.canStartRun(threadID: threadID)
        }
        XCTAssertNotNil(pane.errorMessage)
        XCTAssertTrue(server.prompts.isEmpty)
        XCTAssertEqual(pane.composerAttachments, attachment, "A rejected send must keep its visible file")
        _ = await workspace.finishNativeClose()?.value
    }

    func test75MQueuedRetryRechecksProjectAdmission() async throws {
        let (workspace, pane, library, runtime, server, threadID) = try await makeFixture(previous: .stopped)
        defer { server.stop(); runtime.releaseCleanup() }
        pane.draft = "Question with revoked access"
        workspace.sendChat(from: pane.paneID)
        try await eventually { server.prompts.count == 1 && pane.isRunning }
        workspace.stopFocusedChat()
        workspace.retryFocusedChat()
        pane.projectSendBlock = { "Project permission changed" }
        runtime.releaseCleanup()
        try await eventually { !pane.isRunning && library.canStartRun(threadID: threadID) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(server.prompts.count, 1)
        _ = await workspace.finishNativeClose()?.value
    }

    func testSingleSendAtAllOffsetsAfterNormalToolAndStopSettlement() async throws {
        for previous in SettlementRuntime.Previous.allCases {
            for offset in [0, 50, 200, 1000] {
                let fixture = try await makeFixture(previous: previous)
                let (workspace, pane, library, runtime, server, threadID) = fixture
                defer { server.stop(); runtime.releaseCleanup() }
                pane.draft = "First turn"
                workspace.sendChat(from: pane.paneID)
                try await eventually { server.prompts.count == 1 }
                if previous == .stopped {
                    try await eventually { pane.isRunning }
                    workspace.stopFocusedChat()
                }
                try await eventually { !pane.isRunning && library.runtimeCleanupState(threadID: threadID) == .pending }
                if offset > 0 { try await Task.sleep(for: .milliseconds(offset)) }
                let raw = "  Follow-up \(previous.rawValue) at \(offset) ms\n"
                pane.draft = raw
                workspace.sendChat(from: pane.paneID) // one deliberate Send while cleanup is pending
                XCTAssertEqual(pane.draft, raw, "The queue must not consume the composer before admission")
                runtime.releaseCleanup()
                try await eventually(timeout: .seconds(2)) { server.prompts.count == 2 }
                try await eventually { !pane.isRunning && library.canStartRun(threadID: threadID) }
                XCTAssertEqual(server.prompts, ["First turn", raw.trimmingCharacters(in: .whitespacesAndNewlines)])
                XCTAssertEqual(library.threads.map(\.id), [threadID])
                XCTAssertTrue(pane.draft.isEmpty)
                _ = await workspace.finishNativeClose()?.value
            }
        }
    }

    func testTwoLoopbackChatsRemainRunningThroughNavigationAndBothComplete() async throws {
        let (workspace, firstPane, library, runtime, server, firstID) = try await makeFixture(previous: .normal,
            holdingFirstRequests: 2)
        defer { server.stop(); runtime.releaseCleanup(); runtime.releaseHeldResponses() }
        firstPane.draft = "Background one"; workspace.sendChat(from: firstPane.paneID)
        try await eventually("first loopback response held") { runtime.heldResponseCount == 1 && firstPane.isRunning }
        workspace.createChat()
        try await eventually("new chat selected") { workspace.chatStore(for: firstPane.paneID)?.selectedThreadID != firstID }
        let secondPane = try XCTUnwrap(workspace.chatStore(for: firstPane.paneID))
        let secondID = try XCTUnwrap(secondPane.selectedThreadID)
        secondPane.draft = "Background two"; workspace.sendChat(from: secondPane.paneID)
        try await eventually("both loopback responses held") { runtime.heldResponseCount == 2 }
        XCTAssertEqual(server.prompts, ["Background one", "Background two"])
        workspace.select(.memory)
        workspace.selectChat(threadID: firstID)
        XCTAssertTrue(library.hasRunningResponse(threadID: firstID))
        XCTAssertTrue(library.hasRunningResponse(threadID: secondID))
        XCTAssertTrue(workspace.chatStore(for: firstPane.paneID)?.isRunning == true)
        runtime.releaseHeldResponses(); runtime.releaseCleanup()
        try await eventually("both exact chat producers completed") {
            library.canStartRun(threadID: firstID) && library.canStartRun(threadID: secondID)
        }
        XCTAssertEqual(library.thread(id: firstID)?.executions.last?.status, .complete)
        XCTAssertEqual(library.thread(id: secondID)?.executions.last?.status, .complete)
        XCTAssertEqual(library.thread(id: firstID)?.messages.last?.content, "Loopback answer")
        XCTAssertEqual(library.thread(id: secondID)?.messages.last?.content, "Loopback answer")
        XCTAssertEqual(server.prompts.count, 2)
        _ = await workspace.finishNativeClose()?.value
    }

    func test75ETwoLoopbackProjectChatsKeepIndependentLiveGrants() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/Fusion75E-" + UUID().uuidString, isDirectory: true)
        let x = root.appendingPathComponent("Project X"), y = root.appendingPathComponent("Project Y")
        for project in [x, y] {
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            try Data(project.lastPathComponent.utf8).write(to: project.appendingPathComponent("value.txt"))
        }
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }

        let profile = SettlementProfile()
        let library = NativeChatLibraryService(ownerID: profile.owner, profile: profile,
                                               storage: NativeChatThreadMemoryStorage())
        await library.load()
        let xReference = try XCTUnwrap(NativeChatProjectReference.forFolder(x, displayName: x.lastPathComponent))
        let yReference = try XCTUnwrap(NativeChatProjectReference.forFolder(y, displayName: y.lastPathComponent))
        let a = try await library.createThread(project: xReference)
        let b = try await library.createThread(project: yReference)
        let server = try await SettlementServer()
        let runtime = SettlementRuntime(url: server.url, previous: .normal, holdingFirstRequests: 2)
        defer { server.stop(); runtime.releaseCleanup(); runtime.releaseHeldResponses() }
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.nativeCloseIsProtected = { true }; workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        let budget = ProjectResourceBudget()
        let services = NativeProjectServices(profileID: profile.owner, budget: budget,
            projectStorage: ProjectGrantStorage(rootURL: root.appendingPathComponent("grants"), budget: budget))
        let owner = services.makeWindow()
        workspace.projects = owner
        await owner.cancelProjectRestoration()
        for project in [y, x] {
            let picker = try XCTUnwrap(owner.chooseFolder())
            owner.pickerCompleted(.success([project]), request: picker)
            owner.confirmConsent()
            await owner.waitForOpening()
            try await eventually("authorized fixture folder published") {
                workspace.selectedChatProject?.displayName == project.lastPathComponent && owner.phase == .idle
            }
        }

        workspace.selectChat(threadID: a.id)
        let paneID = workspace.layout.workPanel.primaryPaneID
        try await eventually("chat A selected with its project grant") {
            workspace.focusedChatThreadID == a.id && workspace.hasChatProjectReadAccess(paneID: paneID)
        }
        let first = try XCTUnwrap(workspace.chatStore(for: paneID))
        first.draft = "Read only Project X"; workspace.sendChat(from: paneID)
        try await eventually("project X model response held") { runtime.heldResponseCount == 1 }
        workspace.selectChat(threadID: b.id)
        try await eventually("chat B selected with project Y") { workspace.focusedChatThreadID == b.id }
        let second = try XCTUnwrap(workspace.chatStore(for: paneID))
        second.draft = "Read only Project Y"
        try await eventually("project Y has its own ready grant") {
            workspace.hasChatProjectReadAccess(paneID: paneID) && workspace.canSubmitChat(from: paneID)
        }
        workspace.sendChat(from: paneID)
        try await eventually("both project responses held") { runtime.heldResponseCount == 2 }
        XCTAssertTrue(first.isRunning)
        XCTAssertTrue(second.isRunning)
        let firstGrant = try XCTUnwrap(runtime.workspaceGrant(for: "Read only Project X"))
        let secondGrant = try XCTUnwrap(runtime.workspaceGrant(for: "Read only Project Y"))
        XCTAssertNotEqual(firstGrant, secondGrant)
        let firstRead = try await runtime.readProject(for: "Read only Project X", grantID: firstGrant)
        let secondRead = try await runtime.readProject(for: "Read only Project Y", grantID: secondGrant)
        XCTAssertTrue(firstRead.success && firstRead.output.contains("Project X"))
        XCTAssertFalse(firstRead.output.contains("Project Y"))
        XCTAssertTrue(secondRead.success && secondRead.output.contains("Project Y"))
        XCTAssertFalse(secondRead.output.contains("Project X"))
        let crossed = try await runtime.readProject(for: "Read only Project Y", grantID: firstGrant)
        XCTAssertFalse(crossed.success)
        runtime.releaseHeldResponses(); runtime.releaseCleanup()
        try await eventually("both project turns committed") {
            library.canStartRun(threadID: a.id) && library.canStartRun(threadID: b.id)
        }
        XCTAssertEqual(library.thread(id: a.id)?.executions.last?.status, .complete)
        XCTAssertEqual(library.thread(id: b.id)?.executions.last?.status, .complete)
        XCTAssertEqual(server.prompts, ["Read only Project X", "Read only Project Y"])
        _ = await workspace.finishNativeClose()?.value
    }

    func testSendDuringAReplyQueuesAndSendsOnceAfterItFinishes() async throws {
        let (workspace, pane, library, runtime, server, threadID) = try await makeFixture(
            previous: .normal, holdingFirstRequests: 1)
        defer { server.stop(); runtime.releaseHeldResponses(); runtime.releaseCleanup() }
        runtime.releaseCleanup()
        pane.draft = "First turn"
        workspace.sendChat(from: pane.paneID)
        try await eventually { runtime.heldResponseCount == 1 && pane.isRunning }

        pane.draft = "Queued follow-up"
        XCTAssertTrue(workspace.canSubmitChat(from: pane.paneID))
        workspace.sendChat(from: pane.paneID)
        workspace.sendChat(from: pane.paneID)
        XCTAssertTrue(pane.queuedSendMessage?.contains("Queued") == true)
        XCTAssertEqual(server.prompts, ["First turn"])
        guard pane.queuedSendMessage != nil else { return }

        runtime.releaseHeldResponses()
        try await eventually { server.prompts.count == 2 && library.canStartRun(threadID: threadID) }
        XCTAssertEqual(server.prompts, ["First turn", "Queued follow-up"])
        XCTAssertTrue(pane.draft.isEmpty)
        XCTAssertNil(pane.queuedSendMessage)
        _ = await workspace.finishNativeClose()?.value
    }

    func testStopKeepsTheQueuedFollowupAsAnUnsentDraft() async throws {
        let (workspace, pane, library, runtime, server, threadID) = try await makeFixture(previous: .stopped)
        defer { server.stop(); runtime.releaseCleanup() }
        pane.draft = "First turn"
        workspace.sendChat(from: pane.paneID)
        try await eventually { server.prompts.count == 1 && pane.isRunning }

        let followup = "  Keep these exact words\n"
        pane.draft = followup
        workspace.sendChat(from: pane.paneID)
        XCTAssertTrue(pane.queuedSendMessage?.contains("Queued") == true)
        workspace.stopFocusedChat()
        runtime.releaseCleanup()
        try await eventually { library.canStartRun(threadID: threadID) }

        XCTAssertEqual(pane.draft, followup)
        XCTAssertEqual(server.prompts, ["First turn"])
        XCTAssertFalse(pane.queuedSendMessage?.contains("sending") == true)
        _ = await workspace.finishNativeClose()?.value
    }

    func testSendImmediatelyAfterStopQueuesBeforeCancellationSettles() async throws {
        let (workspace, pane, library, runtime, server, threadID) = try await makeFixture(previous: .stopped)
        defer { server.stop(); runtime.releaseCleanup() }
        pane.draft = "First turn"; workspace.sendChat(from: pane.paneID)
        try await eventually("first stopped turn entered loopback") { server.prompts.count == 1 && pane.isRunning }
        workspace.stopFocusedChat()
        pane.draft = "Immediate follow-up"
        workspace.sendChat(from: pane.paneID) // deliberately no suspension after Stop
        XCTAssertTrue(pane.queuedSendMessage?.contains("Queued") == true)
        runtime.releaseCleanup()
        try await eventually("immediate follow-up delivered once") { server.prompts.count == 2 && library.canStartRun(threadID: threadID) }
        XCTAssertEqual(server.prompts, ["First turn", "Immediate follow-up"])
        XCTAssertTrue(pane.draft.isEmpty)
        _ = await workspace.finishNativeClose()?.value
    }

    func testQueuedSendCancelsOnDraftEditAndSelectionChange() async throws {
        for changeSelection in [false, true] {
            let (workspace, pane, library, runtime, server, threadID) = try await makeFixture(previous: .normal)
            defer { server.stop(); runtime.releaseCleanup() }
            pane.draft = "First turn"; workspace.sendChat(from: pane.paneID)
            try await eventually { !pane.isRunning && library.runtimeCleanupState(threadID: threadID) == .pending }
            pane.draft = "Must stay unsent"; workspace.sendChat(from: pane.paneID)
            if changeSelection {
                let other = try await library.createThread()
                workspace.selectChat(threadID: other.id)
            } else { pane.draft = "Edited draft" }
            runtime.releaseCleanup()
            try await eventually { library.canStartRun(threadID: threadID) }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(server.prompts, ["First turn"])
            if !changeSelection { XCTAssertEqual(pane.draft, "Edited draft") }
            _ = await workspace.finishNativeClose()?.value
        }
    }

    func testSendImmediatelyAfterStopWaitsBeyondThreeSecondsAndDispatchesExactlyOnce() async throws {
        let (workspace, pane, library, runtime, server, threadID) = try await makeFixture(previous: .stopped)
        defer { server.stop(); runtime.releaseCleanup() }
        pane.draft = "First turn"; workspace.sendChat(from: pane.paneID)
        try await eventually { server.prompts.count == 1 && pane.isRunning }
        workspace.stopFocusedChat()
        let raw = "  Follow-up after slow Stop\n"
        pane.draft = raw
        XCTAssertTrue(workspace.canSubmitChat(from: pane.paneID), "Stop must allow the next explicit Send immediately")
        workspace.sendChat(from: pane.paneID)
        workspace.sendChat(from: pane.paneID)
        XCTAssertTrue(pane.queuedSendMessage?.contains("Queued") == true)
        // Real providers can hold ownership longer than the former three-second
        // UI deadline. No second Send should be required when cleanup settles.
        try await Task.sleep(for: .milliseconds(3_300))
        XCTAssertTrue(workspace.hasActiveAgentRuns, "The original Send still belongs to Stop All")
        XCTAssertTrue(pane.queuedSendMessage?.contains("Queued") == true)
        XCTAssertFalse(workspace.chatSendUnavailableReason(from: pane.paneID)?.contains("send again") == true)
        XCTAssertEqual(pane.draft, raw)
        XCTAssertEqual(server.prompts, ["First turn"])
        runtime.releaseCleanup()
        try await eventually("the original Send dispatches after slow cleanup") {
            server.prompts.count == 2 && library.canStartRun(threadID: threadID)
        }
        XCTAssertEqual(server.prompts, ["First turn", raw.trimmingCharacters(in: .whitespacesAndNewlines)])
        XCTAssertEqual(library.thread(id: threadID)?.messages.filter { $0.role == .user }.count, 2)
        XCTAssertTrue(pane.draft.isEmpty)
        XCTAssertTrue(pane.composerAttachments.isEmpty)
        XCTAssertNil(pane.errorMessage)
        _ = await workspace.finishNativeClose()?.value
    }

    func testQueuedStopFollowupRestoresExactDraftAndAttachmentFromPreDispatchRestartSnapshot() async throws {
        let fixture = try ProjectDirectoryFixture()
        defer { try? fixture.remove() }
        let presentationURL = fixture.root.appendingPathComponent("presentation")
        let restartURL = fixture.root.appendingPathComponent("restart-presentation")
        let profile = SettlementProfile(), storage = NativeChatThreadMemoryStorage()
        let library = NativeChatLibraryService(ownerID: profile.owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread()
        let coordinator = WorkspacePresentationCoordinator(ownerID: profile.owner,
            storage: WorkspacePresentationFileStorage(rootURL: presentationURL))
        await coordinator.load()
        let session = coordinator.claim(sceneID: nil)
        let server = try await SettlementServer()
        let runtime = SettlementRuntime(url: server.url, previous: .stopped)
        defer { server.stop(); runtime.releaseCleanup() }
        let workspace = WorkspaceStore(makeChatRuntime: { runtime }, presentationSession: session)
        workspace.nativeCloseIsProtected = { true }; workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library); workspace.selectChat(threadID: thread.id)
        let pane = try XCTUnwrap(workspace.chatStore(for: workspace.layout.focusedPaneID))
        pane.draft = "First turn"; workspace.sendChat(from: pane.paneID)
        try await eventually { server.prompts.count == 1 && pane.isRunning }
        workspace.stopFocusedChat()
        // Attachment admission opens after cancellation presentation ends, while
        // the runtime still owns cleanup. Use the same admission/callback as UI.
        try await eventually {
            !pane.isRunning && library.thread(id: thread.id)?.executions.last?.status == .cancelled &&
                library.runtimeCleanupState(threadID: thread.id) == .pending
        }
        let raw = "  Resume this exact follow-up e\u{301}\r\n"
        let attachmentBytes = Data("Queued file e\u{301}\r\n".utf8)
        let attachments = try NativeComposerAttachment.admittingProjectText(name: "queued.txt",
            bytes: attachmentBytes, existing: [])
        pane.draft = raw
        pane.replaceComposerAttachments(attachments, generation: pane.selectionGeneration)
        XCTAssertEqual(pane.composerAttachments, attachments, "The fixture must enter through attachment admission")
        workspace.sendChat(from: pane.paneID)
        try await eventually { pane.queuedSendMessage?.contains("Queued") == true }
        // Capture only persisted state while the queued follow-up has no run or
        // dispatch receipt. Later graceful teardown must not affect this cut.
        let crashChats = try await storage.load(ownerID: profile.owner)
        try FileManager.default.copyItem(at: presentationURL, to: restartURL)
        XCTAssertEqual(crashChats.threads.first?.messages.filter { $0.role == .user }.count, 1)
        workspace.beginAgentRunStop()
        runtime.releaseCleanup()
        try await eventually { library.runtimeCleanupState(threadID: thread.id) == nil }
        _ = await workspace.finishNativeClose()?.value

        let restartedLibrary = NativeChatLibraryService(ownerID: profile.owner, profile: profile,
            storage: NativeChatThreadMemoryStorage(document: crashChats))
        await restartedLibrary.load()
        let restartedCoordinator = WorkspacePresentationCoordinator(ownerID: profile.owner,
            storage: WorkspacePresentationFileStorage(rootURL: restartURL))
        await restartedCoordinator.load()
        let restartedRuntime = SettlementRuntime(url: server.url, previous: .normal)
        restartedRuntime.releaseCleanup()
        let restarted = WorkspaceStore(makeChatRuntime: { restartedRuntime },
            presentationSession: restartedCoordinator.claim(sceneID: nil))
        restarted.nativeCloseIsProtected = { true }; restarted.nativeCompositionIsClear = { true }
        restarted.bindChatLibrary(restartedLibrary)
        let restored = try XCTUnwrap(restarted.chatStore(for: pane.paneID))
        XCTAssertEqual(restored.selectedThreadID, thread.id)
        XCTAssertEqual(Array(restored.draft.utf8), Array(raw.utf8))
        XCTAssertEqual(restored.composerAttachments, attachments)
        XCTAssertTrue(restartedRuntime.requests.isEmpty, "Recovery must not replay an unreceipted Send automatically")
        XCTAssertEqual(server.prompts, ["First turn"])
        try await eventually { restarted.canSubmitChat(from: restored.paneID) }
        restarted.sendChat(from: restored.paneID)
        try await eventually { server.prompts.count == 2 && restartedLibrary.canStartRun(threadID: thread.id) }
        XCTAssertEqual(server.prompts, ["First turn", raw.trimmingCharacters(in: .whitespacesAndNewlines)])
        XCTAssertEqual(restartedRuntime.requests.count, 1)
        XCTAssertEqual(restartedRuntime.requests.first?.attachments.map(\.bytes), [attachmentBytes])
        XCTAssertTrue(restored.draft.isEmpty)
        XCTAssertTrue(restored.composerAttachments.isEmpty)
        _ = await restarted.finishNativeClose()?.value
    }

    func testQueuedSendIsConsumedOnlyOnceEvenWithRepeatedClicks() async throws {
        let (workspace, pane, library, runtime, server, threadID) = try await makeFixture(previous: .normal)
        defer { server.stop(); runtime.releaseCleanup() }
        pane.draft = "First turn"; workspace.sendChat(from: pane.paneID)
        try await eventually { !pane.isRunning && library.runtimeCleanupState(threadID: threadID) == .pending }
        pane.draft = "Exactly once"
        workspace.sendChat(from: pane.paneID); workspace.sendChat(from: pane.paneID); workspace.sendChat(from: pane.paneID)
        XCTAssertTrue(workspace.hasActiveAgentRuns, "The queued explicit Send belongs to Stop All")
        runtime.releaseCleanup()
        try await eventually { server.prompts.count == 2 && library.canStartRun(threadID: threadID) }
        XCTAssertEqual(server.prompts, ["First turn", "Exactly once"])
        _ = await workspace.finishNativeClose()?.value
    }

    func testStopAllSynchronouslyRevokesQueuedSendEvenWhenStopFlagEndsBeforeCleanup() async throws {
        let (workspace, pane, library, runtime, server, threadID) = try await makeFixture(previous: .normal)
        defer { server.stop(); runtime.releaseCleanup() }
        pane.draft = "First turn"; workspace.sendChat(from: pane.paneID)
        try await eventually { !pane.isRunning && library.runtimeCleanupState(threadID: threadID) == .pending }
        pane.draft = "Canceled by Stop All"; workspace.sendChat(from: pane.paneID)
        workspace.beginAgentRunStop()
        workspace.endAgentRunStop() // no suspension: a polling-only fence would miss this transition
        runtime.releaseCleanup()
        try await eventually { library.runtimeCleanupState(threadID: threadID) == nil }
        workspace.endAgentRunStop()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(server.prompts, ["First turn"])
        XCTAssertEqual(pane.draft, "Canceled by Stop All")
        XCTAssertTrue(pane.queuedSendMessage?.contains("Stop All") == true)
        _ = await workspace.finishNativeClose()?.value
    }

    func testQueuedSendCancelsOnRouteOrAccessRevocationAndNeverQueuesUnknownOwnership() async throws {
        for change in ["route", "access", "unknown"] {
            var configuration = NativeModelConfiguration(provider: .developerDefault)
            let (workspace, pane, library, runtime, server, threadID) = try await makeFixture(previous: .normal,
                configuration: { configuration })
            defer { server.stop(); runtime.releaseCleanup() }
            pane.draft = "First turn"; workspace.sendChat(from: pane.paneID)
            try await eventually("\(change): initial terminal cleanup") { !pane.isRunning && library.runtimeCleanupState(threadID: threadID) == .pending }
            pane.draft = "Must not move to new authority"
            if change == "unknown" {
                runtime.setCleanupState(.ownershipUnknown)
                try await eventually("unknown: ownership refusal became visible") { library.runtimeCleanupState(threadID: threadID) == .ownershipUnknown }
            }
            workspace.sendChat(from: pane.paneID)
            if change == "route" {
                configuration = .init(provider: .init(kind: .custom, providerId: "changed", modelId: "changed", baseUrl: server.url.absoluteString))
            } else if change == "access" { workspace.agentAccess.disconnect() }
            try await Task.sleep(for: .milliseconds(50))
            runtime.releaseCleanup()
            if change == "unknown" {
                let drained = await library.drain(threadID: threadID)
                XCTAssertFalse(drained, "Unknown ownership stays terminally unknown even if the adapter later claims release")
                XCTAssertEqual(library.runtimeCleanupState(threadID: threadID), .ownershipUnknown)
                XCTAssertFalse(workspace.canSubmitChat(from: pane.paneID))
            } else {
                try await eventually("\(change): original cleanup released") { await library.drain(threadID: threadID) }
            }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(server.prompts, ["First turn"], change)
            XCTAssertEqual(pane.draft, "Must not move to new authority")
            if change != "unknown" { _ = await workspace.finishNativeClose()?.value }
        }
    }

    func testQueueConfigurationRefusalExplainsKeptDraftAndSelectionClearsOldStatus() async throws {
        var refuse = false
        let (workspace, pane, library, runtime, server, threadID) = try await makeFixture(previous: .normal,
            configuration: {
                if refuse { throw NativeModelConnectionError.notConfigured }
                return .init(provider: .developerDefault)
            })
        defer { server.stop(); runtime.releaseCleanup() }
        pane.draft = "First turn"; workspace.sendChat(from: pane.paneID)
        try await eventually { !pane.isRunning && library.runtimeCleanupState(threadID: threadID) == .pending }
        refuse = true
        pane.draft = "Kept prompt"; workspace.sendChat(from: pane.paneID)
        XCTAssertTrue(workspace.chatSendUnavailableReason(from: pane.paneID)?.contains("nothing was queued") == true)
        XCTAssertEqual(pane.draft, "Kept prompt")
        let other = try await library.createThread()
        workspace.selectChat(threadID: other.id)
        XCTAssertNil(workspace.chatStore(for: pane.paneID)?.queuedSendMessage)
        runtime.releaseCleanup()
        try await eventually { library.canStartRun(threadID: threadID) }
        XCTAssertEqual(server.prompts, ["First turn"])
        _ = await workspace.finishNativeClose()?.value
    }

    private func makeFixture(previous: SettlementRuntime.Previous, holdingFirstRequests: Int = 0,
        failsBeforeFirstAcceptance: Bool = false,
        configuration: (@MainActor () throws -> NativeModelConfiguration)? = nil) async throws
        -> (WorkspaceStore, NativeChatPaneStore, NativeChatLibraryService, SettlementRuntime, SettlementServer, UUID) {
        let profile = SettlementProfile()
        let library = NativeChatLibraryService(ownerID: profile.owner, profile: profile,
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let thread = try await library.createThread()
        let server = try await SettlementServer()
        let runtime = SettlementRuntime(url: server.url, previous: previous, holdingFirstRequests: holdingFirstRequests,
            failsBeforeFirstAcceptance: failsBeforeFirstAcceptance)
        let workspace = WorkspaceStore(makeChatRuntime: { runtime }, chatConfiguration: configuration)
        workspace.nativeCloseIsProtected = { true }; workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library); workspace.selectChat(threadID: thread.id)
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        return (workspace, try XCTUnwrap(workspace.chatStore(for: paneID)), library, runtime, server, thread.id)
    }

    private func eventually(_ label: String = "condition", timeout: Duration = .seconds(3),
                            file: StaticString = #filePath, line: UInt = #line,
                            _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for \(label)", file: file, line: line)
                throw NativeRuntimeError.timedOut
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private actor SettlementProfile: NativeDeviceProfileProviding {
    nonisolated let owner = LocalProfileID()
    private var sequence: UInt64 = 0
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1; return try .init(sequence: sequence)
    }
}

/// Product WorkspaceStore/PaneStore with a prepared fake that makes real loopback
/// POSTs. Only cleanup timing and prior tool/Stop events are synthetic.
private final class SettlementRuntime: NativeChatRuntime, @unchecked Sendable {
    enum Previous: String, CaseIterable { case normal, tool, stopped }
    private let lock = NSLock()
    private let url: URL
    private let previous: Previous
    private let holdingFirstRequests: Int
    private let failFirstToolRequest: Bool
    private let holdingSummaries: Bool
    private let failsBeforeFirstAcceptance: Bool
    private var capturedRequests: [NativeRuntimeGenerateRequest] = []
    var requests: [NativeRuntimeGenerateRequest] { lock.withLock { capturedRequests } }
    private var heldResponses: [String: (AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation, String)] = [:]
    var heldResponseCount: Int { lock.withLock { heldResponses.count } }
    private var sequence = 0
    private var projectRequests: [String: (String, NativeWorkspaceToolHandler)] = [:]
    private var cleanupState: NativeRuntimeCleanupState = .pending
    private var streams: [String: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation] = [:]
    init(url: URL, previous: Previous, holdingFirstRequests: Int = 0,
         failFirstToolRequest: Bool = false, holdingSummaries: Bool = false,
         failsBeforeFirstAcceptance: Bool = false) {
        self.url = url; self.previous = previous; self.holdingFirstRequests = holdingFirstRequests
        self.failFirstToolRequest = failFirstToolRequest; self.holdingSummaries = holdingSummaries
        self.failsBeforeFirstAcceptance = failsBeforeFirstAcceptance
    }
    func releaseHeldResponses() {
        let responses = lock.withLock { let values = Array(heldResponses.values); heldResponses.removeAll(); return values }
        for (stream, text) in responses {
            stream.yield(.completed(text: text, finishReason: "stop", usage: nil)); stream.finish()
        }
    }
    func workspaceGrant(for prompt: String) -> String? { lock.withLock { projectRequests[prompt]?.0 } }
    func readProject(for prompt: String, grantID: String) async throws -> NativeWorkspaceToolResult {
        guard let handle = lock.withLock({ projectRequests[prompt]?.1 }) else { throw NativeRuntimeError.unsafeCapabilities }
        return await handle(.init(callID: UUID().uuidString.lowercased(), grantID: grantID,
                                  toolName: "readFile", arguments: .init(path: "value.txt")), .unmanaged)
    }
    func releaseCleanup() { setCleanupState(.settled) }
    func setCleanupState(_ state: NativeRuntimeCleanupState) { lock.withLock { cleanupState = state } }
    func supportsPreparedRuns(for request: NativeRuntimeGenerateRequest) -> Bool { true }
    func prepareRun(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?,
                    subscriptionBinding: NativeSubscriptionRunBinding?, workspaceBinding: NativeWorkspaceRunBinding?) throws -> NativePreparedRuntimeRun {
        let number = lock.withLock {
            capturedRequests.append(request)
            if let grant = request.workspace?.grantId, let toolHandler {
                projectRequests[request.prompt] = (grant, toolHandler)
            }
            sequence += 1
            return sequence
        }
        let first = number == 1
        return NativePreparedRuntimeRun(requestID: request.requestID,
            start: { [self] in stream(request, first: first,
                hold: number <= holdingFirstRequests || (holdingSummaries && request.inferenceProfile == .contextSummary)) },
            cancel: { [self] in lock.withLock { streams.removeValue(forKey: request.requestID) }?.finish(throwing: NativeRuntimeError.cancelled) },
            cleanup: { [self] _ in lock.withLock { !first ? .settled : cleanupState } },
            acknowledge: { [self] in lock.withLock { !first || cleanupState == .settled } })
    }
    private func stream(_ request: NativeRuntimeGenerateRequest, first: Bool, hold: Bool) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            lock.withLock { streams[request.requestID] = continuation }
            Task {
                do {
                    if first && failsBeforeFirstAcceptance {
                        throw NativeRuntimeError.runtimeFailure(code: "fixture-refused",
                            message: "Synthetic refusal before acceptance")
                    }
                    continuation.yield(.accepted)
                    var post = URLRequest(url: url)
                    post.httpMethod = "POST"
                    post.httpBody = try JSONSerialization.data(withJSONObject: ["prompt": request.prompt])
                    post.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    let (bytes, _) = try await URLSession.shared.data(for: post)
                    if first && failFirstToolRequest {
                        continuation.yield(.delta(String(decoding: bytes, as: UTF8.self)))
                        throw NativeRuntimeError.runtimeFailure(code: "tool-call-invalid",
                            message: "Synthetic invalid tool request")
                    }
                    if hold {
                        let text = String(decoding: bytes, as: UTF8.self)
                        let delta = request.inferenceProfile == .contextSummary ? text : "Partial loopback answer"
                        continuation.yield(.delta(delta))
                        lock.withLock { heldResponses[request.requestID] = (continuation, text) }
                        return
                    }
                    if first && previous == .tool { continuation.yield(.workspaceToolActivity(toolName: "readFile", path: "fixture.txt", usedCalls: 1, remainingCalls: 9)) }
                    if first && previous == .stopped { continuation.yield(.delta("Partial")); return }
                    continuation.yield(.completed(text: String(decoding: bytes, as: UTF8.self), finishReason: "stop", usage: nil))
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
        }
    }
    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.unsafeCapabilities) }
    }
    func cancel(requestID: String) async { lock.withLock { streams.removeValue(forKey: requestID) }?.finish(throwing: NativeRuntimeError.cancelled) }
}

/// Adapted from RuntimeLocatorLoopbackServer; binds only IPv4 loopback and
/// records parsed POST bodies, not accepted TCP sockets.
private final class SettlementServer: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private var captured: [String] = []
    private let reply: @Sendable (String, Int) -> String
    private var port: UInt16 = 0
    var url: URL { URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")! }
    var prompts: [String] { lock.withLock { captured } }
    init(reply: @escaping @Sendable (String, Int) -> String = { _, _ in "Loopback answer" }) async throws {
        self.reply = reply
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: DispatchQueue(label: "fusion.tests.settlement.connection"))
            self?.read(connection, accumulated: Data())
        }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let ready = SettlementServerReady(continuation)
            listener.stateUpdateHandler = { state in
                if case .ready = state, let port = listener.port?.rawValue { ready.finish(.success(port)) }
                if case .failed(let error) = state { ready.finish(.failure(error)) }
            }
            listener.start(queue: DispatchQueue(label: "fusion.tests.settlement.listener"))
        }
        self.port = port
    }
    func stop() { listener.cancel() }
    private func read(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] chunk, _, complete, error in
            guard let self else { connection.cancel(); return }
            var bytes = accumulated; if let chunk { bytes.append(chunk) }
            guard error == nil, bytes.count <= 131_072 else { connection.cancel(); return }
            guard let end = bytes.range(of: Data("\r\n\r\n".utf8)) else {
                if complete { connection.cancel() } else { self.read(connection, accumulated: bytes) }; return
            }
            let head = String(decoding: bytes[..<end.lowerBound], as: UTF8.self)
            let length = head.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
            guard bytes.count - end.upperBound >= length else { self.read(connection, accumulated: bytes); return }
            guard head.hasPrefix("POST /v1/chat/completions "),
                  let body = try? JSONSerialization.jsonObject(with: bytes[end.upperBound..<(end.upperBound + length)]) as? [String: String],
                  let prompt = body["prompt"] else { connection.cancel(); return }
            let index = self.lock.withLock { self.captured.append(prompt); return self.captured.count }
            let reply = self.reply(prompt, index)
            let response = "HTTP/1.1 200 OK\r\nContent-Length: \(reply.utf8.count)\r\nConnection: close\r\n\r\n" + reply
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
private final class SettlementServerReady: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<UInt16, Error>?
    init(_ continuation: CheckedContinuation<UInt16, Error>) { self.continuation = continuation }
    func finish(_ result: Result<UInt16, Error>) {
        lock.withLock { let value = continuation; continuation = nil; return value }?.resume(with: result)
    }
}
