import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// Production composition above the account boundary with folder-backed chat history.
@MainActor
final class NativeClaudePreparedLibraryIntegrationTests: XCTestCase {
    func test75HAccountRejectedProjectRetryReusesSavedClaudeRouteAfterReconnect() async throws {
        let f = try await PerChatSelectionFixture.make()
        let root = URL(fileURLWithPath: "/private/tmp/claude-75h-retry-" + UUID().uuidString)
        let folder = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let project = try XCTUnwrap(NativeChatProjectReference.forFolder(folder, displayName: "Fixture project"))
        let thread = try await f.library.createThread(project: project)
        let key = f.key(thread.id)
        let client = ClaudeLibraryClient(firstGate: nil, firstFailure: NativeRuntimeError.runtimeFailure(
            code: "claude-workspace-account-rejected", message: "Synthetic rejection"))
        let claude = NativeClaudeSubscriptionStore(factory: { client }, openBrowser: { _ in
            XCTFail("No sign-in browser"); return false
        })
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeCodexTransportError.invalidRequest },
            openBrowser: { _ in XCTFail("No Codex sign-in"); return false })
        let workspace = WorkspaceStore(makeChatRuntime: { NativeRuntimeProcessSupervisor(locator: ClaudeLibraryNoLocalLaunch()) })
        workspace.nativeCloseIsProtected = { true }; workspace.nativeCompositionIsClear = { true }
        workspace.bindChatModels(f.selection, local: f.local, codex: codex, claude: claude)
        workspace.bindChatLibrary(f.library)
        let budget = ProjectResourceBudget()
        let projects = ProjectWindowStore(access: ProjectAccessService(
            storage: ProjectGrantStorage(rootURL: root.appendingPathComponent("grants"), budget: budget),
            bookmarks: WriteAccessBookmarks(), budget: budget, profileID: f.library.ownerID),
            reader: RecoveryReaderStub(label: "75h-retry", gates: RecoveryTestGates()), budget: budget)
        workspace.projects = projects
        projects.pickerCompleted(.success([folder]), request: try XCTUnwrap(projects.chooseFolder()))
        projects.confirmConsent()
        await projects.waitForOpening()
        addTeardownBlock {
            _ = await workspace.finishNativeClose()?.value
            await claude.disconnect()
        }
        claude.reconnectSavedAccount()
        try await wait { claude.hasLoadedModels && !claude.loadingModels }
        let firstTicket = try XCTUnwrap(claude.chatAdmissionID)
        try f.selection.initializeLibrary(f.library)
        try f.selection.updateCatalog(claude.models.map {
            .init(id: $0.id, displayName: $0.displayName, reasoningEfforts: $0.reasoningEfforts)
        }, for: .claude)
        try f.selection.selectProvider(.claude, for: key)
        try f.selection.selectModel("claude-opus-4-7[1m]", local: f.local, chat: key)
        workspace.selectChat(threadID: thread.id)
        let paneID = workspace.layout.workPanel.primaryPaneID
        workspace.focus(paneID)
        let pane = try XCTUnwrap(workspace.chatStore(for: paneID))
        pane.draft = "Read the fixture project"
        try await wait { pane.selectedThreadID == thread.id && workspace.canSubmitChat(from: paneID) }
        XCTAssertTrue(pane.send(), pane.errorMessage ?? "Send was refused")
        try await wait { pane.state == .failed && f.library.canStartRun(threadID: thread.id) }
        let firstRequests = await client.requests
        XCTAssertEqual(firstRequests.count, 1)
        XCTAssertEqual(firstRequests.first?.subscriptionConnectionID, firstTicket)
        XCTAssertEqual(f.library.thread(id: thread.id)?.executions.last?.failureCode, .providerFailure)

        await claude.disconnect()
        XCTAssertNil(claude.chatAdmissionID)
        XCTAssertEqual(f.selection.provider(for: key), .claude)
        XCTAssertEqual(f.selection.choice(for: key)?.modelID, "claude-opus-4-7[1m]")
        pane.requestRetry()
        XCTAssertEqual(pane.errorMessage, "Reconnect Claude Code in Models to use this chat's saved connection.")
        let beforeReconnect = await client.requests
        XCTAssertEqual(beforeReconnect.count, 1, "A disconnected account must not receive Retry")
        XCTAssertEqual(pane.selectedThreadID, thread.id)

        claude.reconnectSavedAccount()
        try await wait { claude.hasLoadedModels && !claude.loadingModels }
        let restoredTicket = try XCTUnwrap(claude.chatAdmissionID)
        XCTAssertNotEqual(restoredTicket, firstTicket)
        pane.requestRetry()
        try await wait { f.library.thread(id: thread.id)?.executions.last?.status == .complete }
        let requests = await client.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.map(\.prompt), ["Read the fixture project", "Read the fixture project"])
        XCTAssertEqual(requests.map(\.provider.kind), [.claude, .claude])
        XCTAssertEqual(requests.map(\.provider.modelId), ["claude-opus-4-7[1m]", "claude-opus-4-7[1m]"])
        XCTAssertEqual(requests.map(\.subscriptionConnectionID), [firstTicket, restoredTicket])
        XCTAssertEqual(pane.selectedThreadID, thread.id)
        XCTAssertEqual(f.library.threads.count, 3, "Retry stays in the original project chat")
    }

    func test75GClaudeRefreshWaiterJoinsBeforeReserveAndStopLeavesDiscoveryRunning() async throws {
        for cancel in [false, true] {
            let client = ClaudeLibraryClient(firstGate: nil)
            let store = NativeClaudeSubscriptionStore(factory: { client }, openBrowser: { _ in false })
            addTeardownBlock { await client.releaseCatalog(); await store.disconnect() }
            store.reconnectSavedAccount()
            try await wait { store.hasLoadedModels && !store.loadingModels }
            await client.holdCatalog()
            store.loadModels()
            try await wait { await client.catalogHeld }
            let request = try NativeRuntimeGenerateRequest(prompt: "Synthetic held catalog",
                provider: .init(kind: .claude, providerId: "claude", modelId: "claude-opus-4-7[1m]", baseUrl: ""),
                subscriptionConnectionID: XCTUnwrap(store.chatAdmissionID))
            let run = try store.makeChatRuntime().prepareRun(for: request, toolHandler: nil,
                subscriptionBinding: nil, workspaceBinding: nil)
            let consumer = Task { () -> Result<[NativeRuntimeEvent], Error> in
                do { var events: [NativeRuntimeEvent] = []; for try await event in run.events() { events.append(event) }; return .success(events) }
                catch { return .failure(error) }
            }
            try await Task.sleep(for: .milliseconds(25))
            let before = await client.requests
            XCTAssertTrue(before.isEmpty, "A turn must not race account catalog discovery")
            if cancel {
                run.requestCancellation()
                try await wait { await run.cleanup(.cancel) == .settled }
                XCTAssertTrue(store.loadingModels, "Stop must settle without cancelling or waiting for shared discovery")
                let held = await client.catalogHeld
                XCTAssertTrue(held)
            }
            await client.releaseCatalog()
            switch await consumer.value {
            case .success(let events):
                XCTAssertFalse(cancel)
                XCTAssertTrue(events.contains { if case .completed = $0 { return true }; return false })
            case .failure(let error): XCTAssertTrue(cancel, "Refresh waiter failed: \(error)")
            }
            try await wait { await run.cleanup(cancel ? .cancel : .finish) == .settled }
            XCTAssertTrue(run.acknowledgeCleanup())
            let after = await client.requests
            XCTAssertEqual(after.count, cancel ? 0 : 1)
            await store.disconnect()
        }
    }

    func test75MClaudeStopRetryQueuesOneSameChatAttempt() async throws {
        let f = try await PerChatSelectionFixture.make()
        defer { f.remove() }
        let gate = ClaudeLibraryGate()
        let client = ClaudeLibraryClient(firstGate: gate)
        let claude = NativeClaudeSubscriptionStore(factory: { client }, openBrowser: { _ in
            XCTFail("Synthetic test cannot open sign-in"); return false
        })
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeCodexTransportError.invalidRequest }, openBrowser: { _ in false })
        let workspace = WorkspaceStore(makeChatRuntime: { NativeRuntimeProcessSupervisor(locator: ClaudeLibraryNoLocalLaunch()) })
        workspace.nativeCloseIsProtected = { true }; workspace.nativeCompositionIsClear = { true }
        workspace.bindChatModels(f.selection, local: f.local, codex: codex, claude: claude)
        workspace.bindChatLibrary(f.library)
        addTeardownBlock {
            await gate.release()
            _ = await workspace.finishNativeClose()?.value
            await claude.disconnect()
        }
        claude.reconnectSavedAccount()
        try await wait { claude.hasLoadedModels && !claude.loadingModels }
        let ticket = try XCTUnwrap(claude.chatAdmissionID)
        try f.selection.initializeLibrary(f.library)
        try f.selection.updateCatalog(claude.models.map {
            .init(id: $0.id, displayName: $0.displayName, reasoningEfforts: $0.reasoningEfforts)
        }, for: .claude)
        try f.selection.selectProvider(.claude, for: f.key(f.a))
        try f.selection.selectModel("claude-opus-4-7[1m]", local: f.local, chat: f.key(f.a))
        workspace.selectChat(threadID: f.a)
        let paneID = workspace.layout.workPanel.primaryPaneID
        let pane = try XCTUnwrap(workspace.chatStore(for: paneID))
        pane.draft = "Synthetic stopped Claude question"
        try await wait { workspace.canSubmitChat(from: paneID) }
        workspace.sendChat(from: paneID)
        try await wait { await gate.entered }
        workspace.stopFocusedChat()
        XCTAssertTrue(pane.canRetryLastResponse)
        workspace.retryFocusedChat()
        workspace.retryFocusedChat()
        XCTAssertTrue(pane.queuedSendMessage?.contains("Retry") == true)
        // Cleanup belongs to the first exact receipt and can exceed Send's
        // short settlement grace period. Retry remains one explicit intent.
        try await Task.sleep(for: .milliseconds(3100))
        let held = await client.requests
        XCTAssertEqual(held.count, 1)
        await gate.release()
        try await wait { await client.requests.count == 2 }
        try await wait { !pane.isRunning && f.library.canStartRun(threadID: f.a) }
        let requests = await client.requests
        XCTAssertEqual(requests.map(\.prompt), ["Synthetic stopped Claude question", "Synthetic stopped Claude question"])
        XCTAssertEqual(requests.map(\.subscriptionConnectionID), [ticket, ticket])
        XCTAssertTrue(requests.allSatisfy { !$0.isSubscriptionSummary })
        XCTAssertEqual(pane.selectedThreadID, f.a)
        XCTAssertEqual(f.library.thread(id: f.a)?.executions.count, 2)
        XCTAssertEqual(f.library.thread(id: f.b)?.executions.count, 0)
    }

    func test75GNormalClaudeSendQueuesWhileKeepingSameAccountCatalog() async throws {
        let f = try await PerChatSelectionFixture.make()
        let gate = ClaudeLibraryGate()
        // A separate client ties the first accepted response to this exact gate.
        let heldClient = ClaudeLibraryClient(firstGate: gate)
        let claude = NativeClaudeSubscriptionStore(factory: { heldClient }, openBrowser: { _ in false })
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeCodexTransportError.invalidRequest }, openBrowser: { _ in false })
        let workspace = WorkspaceStore(makeChatRuntime: { NativeRuntimeProcessSupervisor(locator: ClaudeLibraryNoLocalLaunch()) })
        workspace.nativeCloseIsProtected = { true }; workspace.nativeCompositionIsClear = { true }
        workspace.bindChatModels(f.selection, local: f.local, codex: codex, claude: claude)
        workspace.bindChatLibrary(f.library)
        addTeardownBlock {
            await gate.release()
            _ = await workspace.finishNativeClose()?.value
            await claude.disconnect()
        }
        claude.reconnectSavedAccount()
        try await wait { claude.hasLoadedModels && !claude.loadingModels }
        let ticket = try XCTUnwrap(claude.chatAdmissionID)
        try f.selection.initializeLibrary(f.library)
        try f.selection.updateCatalog(claude.models.map {
            .init(id: $0.id, displayName: $0.displayName, reasoningEfforts: $0.reasoningEfforts)
        }, for: .claude)
        for (id, effort) in [(f.a, "high"), (f.b, "low")] {
            try f.selection.selectProvider(.claude, for: f.key(id))
            try f.selection.selectModel("claude-opus-4-7[1m]", local: f.local, chat: f.key(id))
            try f.selection.setReasoningEffort(effort, for: f.key(id))
        }
        workspace.selectChat(threadID: f.a)
        let paneID = workspace.layout.workPanel.primaryPaneID
        let first = try XCTUnwrap(workspace.chatStore(for: paneID))
        first.draft = "Synthetic Claude A"
        try await wait { workspace.canSubmitChat(from: paneID) }
        workspace.sendChat(from: paneID)
        try await wait { await gate.entered }
        workspace.selectChat(threadID: f.b)
        let second = try XCTUnwrap(workspace.chatStore(for: paneID))
        second.draft = "Synthetic Claude B"
        try await wait { workspace.canSubmitChat(from: paneID) }
        claude.refreshModelsIfStale(now: Date().addingTimeInterval(600))
        XCTAssertFalse(claude.loadingModels)
        XCTAssertEqual(claude.chatAdmissionID, ticket)
        XCTAssertEqual(try workspace.currentChatConfiguration(paneID: paneID).reasoningEffort, "low")
        workspace.sendChat(from: paneID)
        try await wait { second.connectionQueueMessage != nil }
        XCTAssertTrue(first.isRunning)
        let waitingRequests = await heldClient.requests
        XCTAssertEqual(waitingRequests.count, 1)
        await gate.release()
        try await wait { f.library.canStartRun(threadID: f.a) && f.library.canStartRun(threadID: f.b) }
        let requests = await heldClient.requests
        XCTAssertEqual(requests.map(\.reasoningEffort), ["high", "low"])
        XCTAssertEqual(requests.map(\.subscriptionConnectionID), [ticket, ticket])
        XCTAssertEqual(f.library.thread(id: f.a)?.executions.last?.status, .complete)
        XCTAssertEqual(f.library.thread(id: f.b)?.executions.last?.status, .complete)
    }

    func testPersistedChatEffortsReachClaudeWithoutChangingCapturedRequestOrSibling() async throws {
        let f = try await PerChatSelectionFixture.make(recovery: true)
        defer { f.remove() }
        let gate = ClaudeLibraryGate()
        let client = ClaudeLibraryClient(firstGate: gate)
        let claude = NativeClaudeSubscriptionStore(factory: { client },
            openBrowser: { _ in XCTFail("No sign-in"); return false })
        addTeardownBlock { await gate.release(); await claude.disconnect() }
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
            openBrowser: { _ in XCTFail("No sign-in"); return false })
        let workspace = WorkspaceStore(makeChatRuntime: { NativeRuntimeProcessSupervisor(locator: ClaudeLibraryNoLocalLaunch()) })
        workspace.nativeCloseIsProtected = { true }; workspace.nativeCompositionIsClear = { true }
        workspace.bindChatModels(f.selection, local: f.local, codex: codex, claude: claude)
        workspace.bindChatLibrary(f.library)
        claude.reconnectSavedAccount()
        try await wait { claude.hasLoadedModels && !claude.loadingModels }
        try f.selection.initializeLibrary(f.library)
        try f.selection.updateCatalog(claude.models.map {
            .init(id: $0.id, displayName: $0.displayName, reasoningEfforts: $0.reasoningEfforts)
        }, for: .claude)
        for (id, effort) in [(f.a, "high"), (f.b, "low")] {
            try f.selection.selectProvider(.claude, for: f.key(id))
            try f.selection.selectModel("claude-opus-4-7[1m]", local: f.local, chat: f.key(id))
            try f.selection.setReasoningEffort(effort, for: f.key(id))
        }
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        chat.select(threadID: f.a); workspace.focus(paneID)
        chat.draft = "Synthetic Claude A"
        try await wait { workspace.canSubmitChat(from: paneID) }
        XCTAssertTrue(workspace.canSubmitChat(from: paneID), chat.errorMessage ?? "Workspace rejected Send")
        workspace.sendChat(from: paneID)
        try await wait { await gate.entered }
        XCTAssertEqual(claude.connectionStatusText, "Connected · Claude Pro")
        try f.selection.setReasoningEffort(nil, for: f.key(f.a))
        var requests = await client.requests
        XCTAssertEqual(requests.map(\.reasoningEffort), ["high"])
        XCTAssertEqual(f.selection.reasoningEffort(for: f.key(f.b)), "low")
        await gate.release()
        try await wait { chat.state == .idle && f.library.canStartRun(threadID: f.a) }
        XCTAssertTrue(claude.hasVerifiedTurn)
        let originalA = try XCTUnwrap(f.library.thread(id: f.a))
        chat.select(threadID: f.b); chat.draft = "Synthetic Claude B"
        try await wait { workspace.canSubmitChat(from: paneID) }
        XCTAssertTrue(workspace.canSubmitChat(from: paneID), chat.errorMessage ?? "Workspace rejected Send")
        workspace.sendChat(from: paneID)
        try await wait { await client.requests.count == 2 }
        await gate.release()
        try await wait { chat.state == .idle && f.library.canStartRun(threadID: f.b) }
        XCTAssertEqual(f.library.thread(id: f.a), originalA)
        let originalB = try XCTUnwrap(f.library.thread(id: f.b))
        chat.select(threadID: f.a); chat.draft = "Synthetic Claude A default"
        try await wait { workspace.canSubmitChat(from: paneID) }
        XCTAssertTrue(workspace.canSubmitChat(from: paneID), chat.errorMessage ?? "Workspace rejected Send")
        workspace.sendChat(from: paneID)
        try await wait { await client.requests.count == 3 }
        await gate.release()
        try await wait { chat.state == .idle && f.library.canStartRun(threadID: f.a) }
        requests = await client.requests
        XCTAssertEqual(requests.map(\.reasoningEffort), ["high", "low", nil])
        XCTAssertEqual(requests.map(\.provider.modelId), Array(repeating: "claude-opus-4-7[1m]", count: 3))
        XCTAssertEqual(Set(requests.map(\.requestID)).count, 3)
        XCTAssertEqual(Set(requests.compactMap(\.subscriptionConnectionID)).count, 1)
        XCTAssertTrue(requests.allSatisfy { $0.workspace == nil && $0.fileAssistance == nil })
        XCTAssertEqual(f.library.thread(id: f.b), originalB)
        XCTAssertTrue(f.library.supportsResponseCheckpoints)
        XCTAssertEqual(f.library.threads.flatMap(\.executions).count, 3)
        XCTAssertFalse(f.library.threads.flatMap(\.executions).contains { $0.status == .running })
        XCTAssertTrue(f.library.threads.allSatisfy { $0.toolHistory?.records.isEmpty != false })
        _ = await workspace.finishNativeClose()?.value
        await claude.disconnect()
    }

    func testTextCompletionPersistsExactExecutionThroughProductionRouterAndStore() async throws {
        try await completed(workspace: false)
    }
    func testWorkspaceCompletionPersistsExactExecutionThroughProductionRouterAndStore() async throws {
        try await completed(workspace: true)
    }
    func testMissingClaudeCapabilityPersistsFixedReplyOnceThenRoutesPlainChat() async throws {
        let fixture = try await fixture(workspace: true,
            firstFailure: NativeClaudeWorkspaceCapabilityUnavailable(version: "2.1.319"),
            firstFailureBeforeEvents: true, fallbackToChat: true)
        fixture.pane.draft = "List files"
        XCTAssertTrue(fixture.pane.send())
        try await wait { fixture.pane.state == .idle }
        let fixed = "Agent mode isn't available with Claude Code 2.1.319 yet. This chat will continue in chat mode."
        let first = try XCTUnwrap(fixture.library.thread(id: fixture.threadID))
        XCTAssertEqual(first.messages.map(\.content), ["List files", fixed])
        XCTAssertEqual(first.executions.map(\.status), [.complete])
        XCTAssertNil(fixture.pane.errorMessage)
        var snapshot = await fixture.client.snapshot()
        XCTAssertEqual(snapshot.workspaceReservations, 1)
        XCTAssertEqual(snapshot.textReservations, 0)
        XCTAssertEqual(snapshot.runs, 1)

        fixture.pane.draft = "Continue"
        XCTAssertTrue(fixture.pane.send())
        try await wait { fixture.pane.state == .idle }
        let saved = try XCTUnwrap(fixture.library.thread(id: fixture.threadID))
        XCTAssertEqual(saved.messages.map(\.content), ["List files", fixed, "Continue", ClaudeLibraryReceipt.prefix])
        XCTAssertEqual(saved.executions.map(\.status), [.complete, .complete])
        snapshot = await fixture.client.snapshot()
        XCTAssertEqual(snapshot.workspaceReservations, 1)
        XCTAssertEqual(snapshot.textReservations, 1)
        XCTAssertEqual(snapshot.runs, 2)
        try await close(fixture)
    }
    // Added after the line 101 product fix to exercise retained cleanup explicitly.
    func testClaudeCapabilityFallbackWaitsForCleanupBeforePlainChatIsReady() async throws {
        let cleanup = ClaudeLibraryAcknowledgmentGate()
        addTeardownBlock { cleanup.release() }
        let fixture = try await fixture(workspace: true,
            firstFailure: NativeClaudeWorkspaceCapabilityUnavailable(version: "2.1.319"),
            firstFailureBeforeEvents: true, fallbackToChat: true, firstAcknowledgmentGate: cleanup)
        fixture.pane.draft = "List files"
        XCTAssertTrue(fixture.pane.send())
        try await wait { cleanup.entered }
        XCTAssertEqual(fixture.library.thread(id: fixture.threadID)?.executions.map(\.status), [.complete])
        XCTAssertTrue(fixture.pane.isRunning)
        fixture.pane.draft = "Continue"
        XCTAssertFalse(fixture.pane.canSend)
        XCTAssertEqual(fixture.library.runtimeCleanupState(threadID: fixture.threadID), .pending)
        cleanup.release()
        try await wait { fixture.pane.state == .idle }
        XCTAssertTrue(fixture.library.canStartRun(threadID: fixture.threadID))
        XCTAssertTrue(fixture.pane.send())
        try await wait { fixture.pane.state == .idle }
        let snapshot = await fixture.client.snapshot()
        XCTAssertEqual(snapshot.workspaceReservations, 1)
        XCTAssertEqual(snapshot.textReservations, 1)
        XCTAssertEqual(snapshot.runs, 2)
        try await close(fixture)
    }

    func testStopAfterClaudeFallbackCommitStillRoutesNextSendToPlainChat() async throws {
        let cleanup = ClaudeLibraryAcknowledgmentGate()
        addTeardownBlock { cleanup.release() }
        let fixture = try await fixture(workspace: true,
            firstFailure: NativeClaudeWorkspaceCapabilityUnavailable(version: "2.1.319"),
            firstFailureBeforeEvents: true, fallbackToChat: true, firstAcknowledgmentGate: cleanup)
        fixture.pane.draft = "List files"
        XCTAssertTrue(fixture.pane.send())
        try await wait { cleanup.entered }
        fixture.pane.cancel()
        try await wait { fixture.pane.state == .idle }
        fixture.pane.draft = "Continue"
        XCTAssertFalse(fixture.pane.canSend)
        cleanup.release()
        try await wait { fixture.library.canStartRun(threadID: fixture.threadID) }
        XCTAssertTrue(fixture.pane.send())
        try await wait { fixture.pane.state == .idle }
        let snapshot = await fixture.client.snapshot()
        XCTAssertEqual(snapshot.workspaceReservations, 1)
        XCTAssertEqual(snapshot.textReservations, 1)
        XCTAssertEqual(fixture.library.thread(id: fixture.threadID)?.executions.map(\.status), [.complete, .complete])
        try await close(fixture)
    }

    func testClaudeCapabilityFallbackReleaseDoesNotChangeAnotherSelectedThread() async throws {
        let cleanup = ClaudeLibraryAcknowledgmentGate()
        addTeardownBlock { cleanup.release() }
        let fixture = try await fixture(workspace: true,
            firstFailure: NativeClaudeWorkspaceCapabilityUnavailable(version: "2.1.319"),
            firstFailureBeforeEvents: true, fallbackToChat: true, firstAcknowledgmentGate: cleanup)
        let second = try await fixture.library.createThread()
        fixture.pane.draft = "List files"
        XCTAssertTrue(fixture.pane.send())
        try await wait { cleanup.entered }
        fixture.pane.select(threadID: second.id)
        fixture.pane.draft = "Other thread"
        cleanup.release()
        try await wait { fixture.library.canStartRun(threadID: fixture.threadID) }
        XCTAssertEqual(fixture.pane.selectedThreadID, second.id)
        XCTAssertEqual(fixture.pane.draft, "Other thread")
        XCTAssertTrue(fixture.library.thread(id: second.id)?.messages.isEmpty == true)
        try await wait { fixture.pane.canSend }
        XCTAssertTrue(fixture.pane.send())
        try await wait { fixture.pane.state == .idle }
        let snapshot = await fixture.client.snapshot()
        XCTAssertEqual(snapshot.workspaceReservations, 2, "The released owner cannot change another chat's mode")
        XCTAssertEqual(snapshot.textReservations, 0)
        try await close(fixture)
    }

    private func completed(workspace: Bool) async throws {
        let fixture = try await fixture(workspace: workspace)
        fixture.pane.draft = "Explain this project"
        XCTAssertTrue(fixture.pane.send())
        try await wait { fixture.pane.state == .idle }
        try await wait { try await drain(fixture.library, threadID: fixture.threadID) }
        XCTAssertNil(fixture.pane.errorMessage)
        XCTAssertNil(fixture.pane.runtimeCleanupMessage)
        let saved = try XCTUnwrap(fixture.library.thread(id: fixture.threadID))
        XCTAssertEqual(saved.messages.map(\.content), ["Explain this project", ClaudeLibraryReceipt.prefix])
        XCTAssertEqual(saved.executions.map(\.status), [.complete])
        XCTAssertTrue(saved.responseStates.isEmpty)
        let requests = await fixture.client.requests
        let request = try XCTUnwrap(requests.first)
        let execution = try XCTUnwrap(saved.executions.first)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(execution.executionID, request.requestID)
        XCTAssertEqual(execution.userMessageID, saved.messages.first?.id)
        XCTAssertEqual(execution.assistantMessageID, saved.messages.last?.id)
        XCTAssertEqual(execution.providerKind, "claude")
        XCTAssertEqual(execution.modelID, "sonnet")
        let snapshot = await fixture.client.snapshot()
        XCTAssertEqual(snapshot.textReservations, workspace ? 0 : 1)
        XCTAssertEqual(snapshot.workspaceReservations, workspace ? 1 : 0)
        XCTAssertEqual(snapshot.runs, 1)
        XCTAssertEqual(snapshot.acknowledgments, 1)
        XCTAssertEqual(snapshot.cancellations, 0)
        XCTAssertEqual(snapshot.disconnects, 0)
        let reloaded = try await reload(fixture)
        XCTAssertEqual(reloaded.thread(id: fixture.threadID), saved)
        XCTAssertTrue(fixture.store.isConnected)
        try await close(fixture)
    }

    func testStopPersistsExactPartialWhileOriginalReceiptIsPendingThenAllowsFreshSend() async throws {
        let gate = ClaudeLibraryGate()
        addTeardownBlock { await gate.release() }
        let fixture = try await fixture(firstGate: gate)
        fixture.pane.draft = "Start the held answer"
        XCTAssertTrue(fixture.pane.send())
        try await wait { await gate.entered && fixture.pane.streamingResponse == ClaudeLibraryReceipt.prefix }
        let originalRequests = await fixture.client.requests
        let original = try XCTUnwrap(originalRequests.first)
        fixture.pane.cancel()
        try await wait { fixture.pane.state == .idle }
        try await wait { await fixture.client.snapshot().cancellations == 1 }
        let saved = try XCTUnwrap(fixture.library.thread(id: fixture.threadID))
        XCTAssertEqual(saved.executions.map(\.status), [.cancelled])
        XCTAssertEqual(saved.messages.map(\.content), ["Start the held answer"])
        XCTAssertEqual(saved.responseStates.last?.executionID, original.requestID)
        XCTAssertEqual(Data(try XCTUnwrap(saved.responseStates.last?.content).utf8), Data(ClaudeLibraryReceipt.prefix.utf8))
        XCTAssertEqual(fixture.library.runtimeCleanupState(threadID: fixture.threadID), .pending)
        let beforeRelease = try await drain(fixture.library, threadID: fixture.threadID)
        XCTAssertFalse(beforeRelease)
        fixture.pane.draft = "Continue after cleanup"
        XCTAssertFalse(fixture.pane.canSend)
        let pending = await fixture.client.snapshot()
        XCTAssertEqual(pending.runs, 1)
        XCTAssertEqual(pending.acknowledgments, 0)
        let pendingReload = try await reload(fixture)
        XCTAssertEqual(pendingReload.thread(id: fixture.threadID)?.responseStates, saved.responseStates)

        await gate.release()
        try await wait { try await drain(fixture.library, threadID: fixture.threadID) }
        XCTAssertTrue(fixture.store.isConnected)
        XCTAssertTrue(fixture.pane.canSend)
        XCTAssertTrue(fixture.pane.send())
        try await wait { fixture.pane.state == .idle }
        try await wait { try await drain(fixture.library, threadID: fixture.threadID) }
        let finished = try XCTUnwrap(fixture.library.thread(id: fixture.threadID))
        XCTAssertEqual(finished.executions.map(\.status), [.cancelled, .complete])
        XCTAssertEqual(finished.messages.map(\.content), ["Start the held answer", "Continue after cleanup", ClaudeLibraryReceipt.prefix])
        XCTAssertEqual(finished.responseStates, saved.responseStates)
        let requests = await fixture.client.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.first?.requestID, original.requestID)
        XCTAssertNotEqual(requests.last?.requestID, original.requestID)
        let final = await fixture.client.snapshot()
        XCTAssertEqual(final.runs, 2)
        XCTAssertEqual(final.acknowledgments, 2)
        XCTAssertEqual(final.cancellations, 1)
        XCTAssertEqual(final.disconnects, 0)
        let reloaded = try await reload(fixture)
        XCTAssertEqual(reloaded.thread(id: fixture.threadID), finished)
        try await close(fixture)
    }

    func testSelectionAndRetirePreserveOriginalPartialWithoutCrossThreadPublication() async throws {
        let gate = ClaudeLibraryGate()
        addTeardownBlock { await gate.release() }
        let fixture = try await fixture(firstGate: gate, workspace: true)
        let second = try await fixture.library.createThread()
        fixture.pane.draft = "Keep this original partial"
        XCTAssertTrue(fixture.pane.send())
        try await wait { await gate.entered && fixture.pane.streamingResponse == ClaudeLibraryReceipt.prefix }
        fixture.pane.select(threadID: second.id)
        XCTAssertEqual(fixture.pane.selectedThreadID, second.id)
        XCTAssertTrue(fixture.pane.streamingResponse.isEmpty)
        try await join { await fixture.pane.retire().value }
        XCTAssertEqual(fixture.pane.state, .closed)
        try await wait { fixture.library.thread(id: fixture.threadID)?.executions.last?.status == .cancelled }
        XCTAssertEqual(fixture.library.runtimeCleanupState(threadID: fixture.threadID), .pending)
        XCTAssertTrue(fixture.library.thread(id: second.id)?.messages.isEmpty == true)
        XCTAssertTrue(fixture.library.thread(id: second.id)?.responseStates.isEmpty == true)
        XCTAssertEqual(fixture.library.thread(id: fixture.threadID)?.responseStates.last?.content, ClaudeLibraryReceipt.prefix)
        let before = await fixture.client.snapshot()
        XCTAssertEqual(before.runs, 1)
        XCTAssertEqual(before.acknowledgments, 0)
        await gate.release()
        try await wait { try await drain(fixture.library, threadID: fixture.threadID) }
        let reloaded = try await reload(fixture)
        XCTAssertEqual(reloaded.thread(id: fixture.threadID)?.responseStates.last?.content, ClaudeLibraryReceipt.prefix)
        XCTAssertEqual(reloaded.thread(id: second.id), second)
        let after = await fixture.client.snapshot()
        XCTAssertEqual(after.runs, 1)
        XCTAssertEqual(after.acknowledgments, 1)
        XCTAssertEqual(after.cancellations, 1)
        try await close(fixture)
    }

    func testMalformedDiagnosticPreservesPartialCleanupAndFreshSubscriptionTurn() async throws {
        let cases: [(NativeRuntimeError, String)] = [
            (.malformedResponse, "Fusion could not read the Claude Code response."),
            (.claudeMalformedResponse(.messageDelta), NativeClaudeMalformedDiagnostic.messageDelta.message)
        ]
        for (failure, message) in cases {
            let fixture = try await fixture(firstFailure: failure)
            fixture.pane.draft = "Start the response"
            XCTAssertTrue(fixture.pane.send())
            try await wait { fixture.pane.state == .failed }
            try await wait { try await drain(fixture.library, threadID: fixture.threadID) }
            let saved = try XCTUnwrap(fixture.library.thread(id: fixture.threadID))
            XCTAssertEqual(saved.executions.last?.status, .error)
            XCTAssertEqual(saved.executions.last?.failureCode, .protocolFailure)
            XCTAssertEqual(saved.messages.map(\.content), ["Start the response"])
            XCTAssertEqual(Data(try XCTUnwrap(saved.responseStates.last?.content).utf8),
                           Data(ClaudeLibraryReceipt.prefix.utf8))
            XCTAssertEqual(fixture.pane.errorMessage, message)
            XCTAssertTrue(fixture.store.isConnected)
            let snapshot = await fixture.client.snapshot()
            XCTAssertEqual(snapshot.runs, 1)
            XCTAssertEqual(snapshot.cancellations, 1)
            XCTAssertEqual(snapshot.acknowledgments, 1)
            XCTAssertEqual(snapshot.disconnects, 0)
            let reloaded = try await reload(fixture)
            XCTAssertEqual(reloaded.thread(id: fixture.threadID), saved)

            fixture.pane.draft = "Fresh response after cleanup"
            XCTAssertTrue(fixture.pane.send())
            try await wait { fixture.pane.state == .idle }
            try await wait { try await drain(fixture.library, threadID: fixture.threadID) }
            let final = try XCTUnwrap(fixture.library.thread(id: fixture.threadID))
            XCTAssertEqual(final.executions.map(\.status), [.error, .complete])
            XCTAssertEqual(final.responseStates, saved.responseStates)
            let finalSnapshot = await fixture.client.snapshot()
            XCTAssertEqual(finalSnapshot.acknowledgments, 2)
            XCTAssertEqual(finalSnapshot.disconnects, 0)
            try await close(fixture)
        }
    }

    func testChildExitKeepsExactPartialAndMarksInterruptedWithoutLeakingFailurePayload() async throws {
        let privateFailurePayload = "Bearer fake-token; Cookie: fake-cookie; qa@example.invalid"
        let failure = NativeRuntimeError.runtimeFailure(code: "claude-text-process-exit",
                                                        message: privateFailurePayload)
        let fixture = try await fixture(firstFailure: failure)
        fixture.pane.draft = "Start the response"
        XCTAssertTrue(fixture.pane.send())
        try await wait { fixture.pane.state == .failed }
        try await wait { try await drain(fixture.library, threadID: fixture.threadID) }

        let saved = try XCTUnwrap(fixture.library.thread(id: fixture.threadID))
        let execution = try XCTUnwrap(saved.executions.last)
        let snapshot = try XCTUnwrap(saved.responseStates.last)
        XCTAssertEqual(execution.status, .error, "Keep the existing terminal receipt kind")
        XCTAssertEqual(execution.failureCode, .childExit)
        XCTAssertEqual(ChatUnfinishedResponsePresentation(execution: execution, snapshot: snapshot,
                                                          isRetryEligible: true)?.title, "Interrupted")
        XCTAssertEqual(saved.messages.map(\.content), ["Start the response"])
        XCTAssertEqual(Data(try XCTUnwrap(saved.responseStates.last?.content).utf8),
                       Data(ClaudeLibraryReceipt.prefix.utf8))
        XCTAssertEqual(fixture.pane.errorMessage, failure.errorDescription)
        let receipt = await fixture.client.snapshot()
        XCTAssertEqual(receipt.runs, 1)
        for decoded in [failure.errorDescription ?? "", fixture.pane.errorMessage ?? "",
                        String(reflecting: saved), String(reflecting: receipt)] {
            XCTAssertFalse(decoded.contains(privateFailurePayload))
            XCTAssertFalse(decoded.contains("fake-token"))
            XCTAssertFalse(decoded.contains("fake-cookie"))
            XCTAssertFalse(decoded.contains("qa@example.invalid"))
        }
        let reloaded = try await reload(fixture)
        XCTAssertEqual(reloaded.thread(id: fixture.threadID), saved)
        try await close(fixture)
    }

    func testWorkspaceParserFailureHasClosedVisibleMessageAndDurableProtocolClassification() async throws {
        let cases: [(any Error & Sendable, NativeChatExecutionFailureCode)] = [
            (NativeClaudeWorkspaceProtocolFailure(), .protocolFailure),
            (NativeSubscriptionToolError.invalidJSON, .responseFailure),
            (NativeChatLibraryError.unavailable, .storageFailure),
        ]
        for (failure, expectedCode) in cases {
            try await assertWorkspaceFailure(failure, code: expectedCode, beforeEvents: true)
        }
    }

    func testQueuedWorkspaceEventsDoNotTurnProtocolFailureIntoCancellation() async throws {
        try await assertWorkspaceFailure(NativeClaudeWorkspaceProtocolFailure(),
                                         code: .protocolFailure, beforeEvents: false)
    }

    func testQueuedWorkspaceLegacyRouterAlsoPreservesProtocolFailure() async throws {
        try await assertWorkspaceFailure(NativeClaudeWorkspaceProtocolFailure(),
                                         code: .protocolFailure, beforeEvents: false, prepared: false)
    }

    func testRevokedQueuedEventsPreserveTypedFailureWithoutPublishingPartialText() async throws {
        let fixture = try await queuedFenceFixture(mode: .typedFailure)
        fixture.pane.draft = "Original owner only"
        XCTAssertTrue(fixture.pane.send())
        try await wait { fixture.pane.state == .failed }
        try await wait { try await drain(fixture.library, threadID: fixture.threadID) }
        let saved = try XCTUnwrap(fixture.library.thread(id: fixture.threadID))
        XCTAssertEqual(saved.executions.last?.status, .error)
        XCTAssertEqual(saved.executions.last?.failureCode, .protocolFailure)
        XCTAssertEqual(saved.messages.map(\.content), ["Original owner only"])
        XCTAssertTrue(saved.responseStates.isEmpty)
        XCTAssertTrue(fixture.pane.streamingResponse.isEmpty)
        XCTAssertEqual(fixture.pane.errorMessage,
            "Fusion could not read Claude's workspace response. The agent run stopped. [claude-workspace-protocol]")
        XCTAssertFalse(fixture.binding.publicationFence.authorize(grantID: fixture.binding.configuration.grantId))
        let nativeCalls = await fixture.nativeCalls.count
        XCTAssertEqual(nativeCalls, 0)
        let other = try await fixture.library.createThread()
        fixture.pane.select(threadID: other.id)
        XCTAssertTrue(fixture.library.thread(id: other.id)?.messages.isEmpty == true)
        let reloaded = try await reload(fixture.library, profile: fixture.profile, storage: fixture.storage)
        XCTAssertEqual(reloaded.thread(id: fixture.threadID), saved)
        XCTAssertTrue(reloaded.thread(id: other.id)?.messages.isEmpty == true)
    }

    func testRevokedQueuedEventsWithNormalEndPersistCancellationWithoutPartialText() async throws {
        let fixture = try await queuedFenceFixture(mode: .normalEnd)
        fixture.pane.draft = "Original owner only"
        XCTAssertTrue(fixture.pane.send())
        try await wait { fixture.pane.state == .idle &&
            fixture.library.thread(id: fixture.threadID)?.executions.last?.status == .cancelled }
        try await wait { try await drain(fixture.library, threadID: fixture.threadID) }
        let saved = try XCTUnwrap(fixture.library.thread(id: fixture.threadID))
        XCTAssertEqual(saved.executions.last?.status, .cancelled)
        XCTAssertNil(saved.executions.last?.failureCode)
        XCTAssertEqual(saved.messages.map(\.content), ["Original owner only"])
        XCTAssertTrue(saved.responseStates.isEmpty)
        XCTAssertTrue(fixture.pane.streamingResponse.isEmpty)
        let nativeCalls = await fixture.nativeCalls.count
        XCTAssertEqual(nativeCalls, 0)
    }

    func testRevokedQueuedEventsPreserveStorageFailurePrecedenceWithoutPartialText() async throws {
        let fixture = try await queuedFenceFixture(mode: .storageFailure)
        fixture.pane.draft = "Original owner only"
        XCTAssertTrue(fixture.pane.send())
        try await wait { fixture.pane.state == .failed }
        try await wait { try await drain(fixture.library, threadID: fixture.threadID) }
        let saved = try XCTUnwrap(fixture.library.thread(id: fixture.threadID))
        XCTAssertEqual(saved.executions.last?.status, .error)
        XCTAssertEqual(saved.executions.last?.failureCode, .storageFailure)
        XCTAssertEqual(saved.messages.map(\.content), ["Original owner only"])
        XCTAssertTrue(saved.responseStates.isEmpty)
        XCTAssertTrue(fixture.pane.streamingResponse.isEmpty)
        let nativeCalls = await fixture.nativeCalls.count
        XCTAssertEqual(nativeCalls, 0)
    }

    func testExplicitStopDuringRevokedStreamDrainRemainsCancellation() async throws {
        let fixture = try await queuedFenceFixture(mode: .held)
        fixture.pane.draft = "Original owner only"
        XCTAssertTrue(fixture.pane.send())
        try await wait { fixture.runtime.hasHeldStream }
        fixture.pane.cancel()
        fixture.runtime.finishHeld(throwing: NativeClaudeWorkspaceProtocolFailure())
        try await wait { fixture.pane.state == .idle &&
            fixture.library.thread(id: fixture.threadID)?.executions.last?.status == .cancelled }
        try await wait { try await drain(fixture.library, threadID: fixture.threadID) }
        let saved = try XCTUnwrap(fixture.library.thread(id: fixture.threadID))
        XCTAssertEqual(saved.executions.last?.status, .cancelled)
        XCTAssertEqual(saved.executions.last?.failureCode, .userStopped)
        XCTAssertEqual(saved.messages.map(\.content), ["Original owner only"])
        XCTAssertTrue(saved.responseStates.isEmpty)
        XCTAssertTrue(fixture.pane.streamingResponse.isEmpty)
        let nativeCalls = await fixture.nativeCalls.count
        XCTAssertEqual(nativeCalls, 0)
    }

    func testSelectingNewOwnerDuringRevokedStreamDrainCannotPublishOldEvents() async throws {
        let fixture = try await queuedFenceFixture(mode: .held)
        let other = try await fixture.library.createThread()
        fixture.pane.draft = "Original owner only"
        XCTAssertTrue(fixture.pane.send())
        try await wait { fixture.runtime.hasHeldStream }
        fixture.pane.select(threadID: other.id)
        fixture.runtime.finishHeld(throwing: NativeClaudeWorkspaceProtocolFailure())
        try await wait { fixture.library.thread(id: fixture.threadID)?.executions.last?.status == .cancelled }
        try await wait { try await drain(fixture.library, threadID: fixture.threadID) }
        XCTAssertEqual(fixture.pane.selectedThreadID, other.id)
        let original = try XCTUnwrap(fixture.library.thread(id: fixture.threadID))
        XCTAssertEqual(original.executions.last?.status, .cancelled)
        XCTAssertNil(original.executions.last?.failureCode)
        XCTAssertEqual(original.messages.map(\.content), ["Original owner only"])
        XCTAssertTrue(original.responseStates.isEmpty)
        let next = try XCTUnwrap(fixture.library.thread(id: other.id))
        XCTAssertTrue(next.messages.isEmpty)
        XCTAssertTrue(next.responseStates.isEmpty)
        XCTAssertTrue(next.toolHistory?.records.isEmpty != false)
        let nativeCalls = await fixture.nativeCalls.count
        XCTAssertEqual(nativeCalls, 0)
        let reloaded = try await reload(fixture.library, profile: fixture.profile, storage: fixture.storage)
        XCTAssertEqual(reloaded.thread(id: fixture.threadID), original)
        XCTAssertEqual(reloaded.thread(id: other.id), next)
    }

    private func assertWorkspaceFailure(_ failure: any Error & Sendable, code expectedCode: NativeChatExecutionFailureCode,
                                        beforeEvents: Bool, prepared: Bool = true) async throws {
        let fixture = try await fixture(workspace: true, firstFailure: failure,
                                        firstFailureBeforeEvents: beforeEvents, prepared: prepared)
        fixture.pane.draft = "Synthetic workspace request"
        XCTAssertTrue(fixture.pane.send())
        do { try await wait { fixture.pane.state == .failed } }
        catch {
            let snapshot = await fixture.client.snapshot()
            let execution = fixture.library.thread(id: fixture.threadID)?.executions.last
            XCTFail("\(expectedCode.rawValue), beforeEvents=\(beforeEvents), prepared=\(prepared): pane did not fail; " +
                "state=\(fixture.pane.state), status=\(String(describing: execution?.status)), " +
                "savedCode=\(String(describing: execution?.failureCode)), " +
                "runs=\(snapshot.runs), acknowledgments=\(snapshot.acknowledgments)")
            throw error
        }
        do { try await wait { try await drain(fixture.library, threadID: fixture.threadID) } }
        catch {
            let snapshot = await fixture.client.snapshot()
            let execution = fixture.library.thread(id: fixture.threadID)?.executions.last
            XCTFail("\(expectedCode.rawValue), beforeEvents=\(beforeEvents), prepared=\(prepared): persisted run did not drain; " +
                "status=\(String(describing: execution?.status)), " +
                "savedCode=\(String(describing: execution?.failureCode)), " +
                "runs=\(snapshot.runs), acknowledgments=\(snapshot.acknowledgments)")
            throw error
        }
        let saved = try XCTUnwrap(fixture.library.thread(id: fixture.threadID))
        XCTAssertEqual(saved.executions.last?.status, .error)
        XCTAssertEqual(saved.executions.last?.failureCode, expectedCode)
        XCTAssertEqual(saved.messages.map(\.content), ["Synthetic workspace request"])
        if expectedCode == .protocolFailure {
            XCTAssertEqual(fixture.pane.errorMessage,
                "Fusion could not read Claude's workspace response. The agent run stopped. [claude-workspace-protocol]")
        }
        let reloaded = try await reload(fixture)
        XCTAssertEqual(reloaded.thread(id: fixture.threadID), saved)
        try await close(fixture)
    }

    // MARK: 57B2

    private static let secretText = "SYNTHETIC_SECRET token=fake-token Cookie: fake-cookie Authorization: Bearer fake account@example.invalid"
    private static let secretMarkers = ["SYNTHETIC_SECRET", "fake-token", "fake-cookie", "Bearer fake", "Authorization", "account@example.invalid"]

    func testAuthenticationFailureShowsSignInAgainInSettingsAndNotConnectedInThePicker() async throws {
        let failure = NativeRuntimeError.runtimeFailure(
            code: "claude-text-assistant-error-reported-authentication-failed", message: Self.secretText)
        let fixture = try await fixture(firstFailure: failure, firstFailureBeforeEvents: true)
        fixture.pane.draft = "Start the response"
        XCTAssertTrue(fixture.pane.send())
        try await wait { fixture.pane.state == .failed }
        try await wait { if case .failed = fixture.store.state { return true }; return false }
        // Settings shows the failed state's message; the picker reads isConnected.
        guard case .failed(let status) = fixture.store.state else { return XCTFail("Claude must leave Connected") }
        XCTAssertEqual(status, "Signed out — sign in again")
        XCTAssertFalse(fixture.store.isConnected)
        XCTAssertNil(fixture.store.chatAdmissionID)
        let picker = ChatModelChooserPresentation(provider: .claude, connection: nil, chosen: "sonnet", catalog: nil,
            loading: false, error: nil, connected: fixture.store.isConnected, credentialPending: false, credentialFailed: false)
        XCTAssertEqual(picker.status, "Not connected")
        XCTAssertEqual(fixture.pane.errorMessage, failure.errorDescription)
        XCTAssertTrue(try XCTUnwrap(fixture.pane.errorMessage).contains("Models settings"))
        let snapshot = await fixture.client.snapshot()
        XCTAssertEqual(snapshot.runs, 1, "No automatic resend after an authentication failure")
        for text in [status, fixture.pane.errorMessage ?? "", String(reflecting: fixture.store.state)] {
            XCTAssertFalse(Self.secretMarkers.contains(where: text.contains))
        }
        // A new Send is refused until the user signs in again; nothing reaches the account.
        fixture.pane.draft = "Second attempt"
        _ = fixture.pane.send()
        try await Task.sleep(for: .milliseconds(150))
        let after = await fixture.client.snapshot()
        XCTAssertEqual(after.runs, 1)
    }

    /// 57B3: the error shape the real client produces for a reported authentication
    /// failure (proved in NativeClaudeProtocolProfileTests) must also leave Connected.
    func testRealClientAuthenticationRejectionShowsSignInAgainAndNotConnected() async throws {
        let failure = NativeRuntimeError.claudeTextProtocolRejected(.assistantReportedAuthenticationFailed)
        let fixture = try await fixture(firstFailure: failure, firstFailureBeforeEvents: true)
        fixture.pane.draft = "Start the response"
        XCTAssertTrue(fixture.pane.send())
        try await wait { fixture.pane.state == .failed }
        try await wait { if case .failed = fixture.store.state { return true }; return false }
        guard case .failed(let status) = fixture.store.state else { return XCTFail("Claude must leave Connected") }
        XCTAssertEqual(status, "Signed out — sign in again")
        XCTAssertFalse(fixture.store.isConnected)
        XCTAssertNil(fixture.store.chatAdmissionID)
        let picker = ChatModelChooserPresentation(provider: .claude, connection: nil, chosen: "sonnet", catalog: nil,
            loading: false, error: nil, connected: fixture.store.isConnected, credentialPending: false, credentialFailed: false)
        XCTAssertEqual(picker.status, "Not connected")
        XCTAssertTrue(try XCTUnwrap(fixture.pane.errorMessage).contains("Models settings"))
        let runs = await fixture.client.snapshot().runs
        XCTAssertEqual(runs, 1, "No automatic resend after an authentication failure")
    }

    /// Other reported labels in the same form must not change the connection.
    func testRealClientRateLimitRejectionKeepsTheConnection() async throws {
        let fixture = try await fixture(firstFailure: NativeRuntimeError.claudeTextProtocolRejected(.assistantReportedRateLimit),
                                        firstFailureBeforeEvents: true)
        fixture.pane.draft = "Start the response"
        XCTAssertTrue(fixture.pane.send())
        try await wait { fixture.pane.state == .failed }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(fixture.store.isConnected)
        try await close(fixture)
    }

    /// The Claude half of the saved-receipt column. Each failure carries the
    /// synthetic secret in its message, which must never be shown or saved.
    func testSecretTableClaudeRouteSavedReceiptsForSevenCases() async throws {
        let general = "Fusion stopped this turn because the model request failed."
        let cases: [(label: String, failure: any Error & Sendable, code: NativeChatExecutionFailureCode, title: String, message: String?)] = [
            ("signed out", NativeRuntimeError.runtimeFailure(code: "claude-text-assistant-error-reported-authentication-failed", message: Self.secretText), .providerFailure, "Failed", nil),
            ("usage limit", NativeRuntimeError.runtimeFailure(code: "claude-text-assistant-error-reported-rate-limit", message: Self.secretText), .providerFailure, "Failed", nil),
            ("unknown model", NativeRuntimeError.runtimeFailure(code: "claude-text-assistant-error-reported-model-not-found", message: Self.secretText), .providerFailure, "Failed", nil),
            ("unclassified failure", NativeRuntimeError.runtimeFailure(code: "claude-text-assistant-error-reported-unknown", message: Self.secretText), .providerFailure, "Failed", general),
            ("child exit", NativeRuntimeError.runtimeFailure(code: "claude-text-process-exit", message: Self.secretText), .childExit, "Interrupted", nil),
            ("dropped connection", NativeRuntimeError.runtimeFailure(code: "claude-text-missing-result", message: Self.secretText), .childExit, "Interrupted", nil),
            ("malformed event", NativeRuntimeError.claudeMalformedResponse(.messageDelta), .protocolFailure, "Failed", nil),
        ]
        for (label, failure, code, title, message) in cases {
            let fixture = try await fixture(firstFailure: failure)
            fixture.pane.draft = "Start the response"
            XCTAssertTrue(fixture.pane.send())
            try await wait { fixture.pane.state == .failed }
            try await wait { try await drain(fixture.library, threadID: fixture.threadID) }
            let saved = try XCTUnwrap(fixture.library.thread(id: fixture.threadID))
            let execution = try XCTUnwrap(saved.executions.last), snapshot = try XCTUnwrap(saved.responseStates.last)
            XCTAssertEqual(execution.status, .error, label)
            XCTAssertEqual(execution.failureCode, code, label)
            XCTAssertEqual(ChatUnfinishedResponsePresentation(execution: execution, snapshot: snapshot, isRetryEligible: true)?.title, title, label)
            XCTAssertEqual(Data(snapshot.content.utf8), Data(ClaudeLibraryReceipt.prefix.utf8), "The partial answer is kept: " + label)
            // The failure stays visible in the chat and is saved.
            let shown = try XCTUnwrap(fixture.pane.errorMessage, label)
            XCTAssertEqual(shown, (failure as? NativeRuntimeError)?.errorDescription, label)
            if let message { XCTAssertEqual(shown, message, label) }
            let document = try await fixture.storage.load(ownerID: fixture.library.ownerID)
            let reloaded = try await reload(fixture)
            XCTAssertEqual(reloaded.thread(id: fixture.threadID), saved, "The saved failure survives a reload: " + label)
            let receipt = String(reflecting: saved) + String(reflecting: document) + String(reflecting: reloaded.thread(id: fixture.threadID))
            XCTAssertFalse(Self.secretMarkers.contains(where: receipt.contains), "saved receipt: " + label)
            XCTAssertFalse(Self.secretMarkers.contains(where: shown.contains), "shown failure: " + label)
            let runs = await fixture.client.snapshot().runs
            XCTAssertEqual(runs, 1, "No automatic resend: " + label)
            print("SECRET-TABLE route=claude case=\"\(label)\" receipt=\(Self.secretMarkers.contains(where: receipt.contains) ? "LEAK" : "clean") shown=\(Self.secretMarkers.contains(where: shown.contains) ? "LEAK" : "clean") saved=\(code.rawValue) title=\(title)")
            try await close(fixture)
        }
    }

    private func fixture(firstGate: ClaudeLibraryGate? = nil, workspace: Bool = false,
                         firstFailure: (any Error & Sendable)? = nil,
                         firstFailureBeforeEvents: Bool = false, prepared: Bool = true,
                         fallbackToChat: Bool = false, firstAcknowledgmentGate: ClaudeLibraryAcknowledgmentGate? = nil) async throws -> ClaudeLibraryFixture {
        let client = ClaudeLibraryClient(firstGate: firstGate, firstFailure: firstFailure,
                                         firstFailureBeforeEvents: firstFailureBeforeEvents)
        let store = NativeClaudeSubscriptionStore(factory: { client }, openBrowser: { _ in XCTFail("No browser"); return false })
        store.reconnectSavedAccount()
        try await wait { store.isConnected }
        let router = NativeProviderRoutingRuntime(local: NativeRuntimeProcessSupervisor(locator: ClaudeLibraryNoLocalLaunch()),
            preparedSubscriptions: prepared ? [.claude] : []) { kind, _ in
                guard kind == .claude else { XCTFail("Unexpected provider"); return nil }
                return store.makeChatRuntime()
            }
        let runtime: any NativeChatRuntime
        if let gate = firstAcknowledgmentGate {
            runtime = ClaudeLibraryAcknowledgmentRuntime(base: router, gate: gate)
        } else { runtime = router }
        let history = try ProjectDirectoryFixture()
        addTeardownBlock { try? history.remove() }
        let profile = NativeDeviceProfileStore(rootURL: history.root)
        let owner = try await profile.bootstrap()
        let storage = NativeChatFolderThreadStorage(rootURL: history.root, owner: owner)
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread()
        let provider = NativeLocalModelProvider(kind: .claude, providerId: "claude", modelId: "sonnet", baseUrl: "")
        var agentEnabled = workspace
        let workspaceGrantID = UUID().uuidString.lowercased()
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: provider,
            configuration: {
                NativeModelConfiguration(provider: provider, subscriptionConnectionID: store.chatAdmissionID,
                    supportsSubscriptionWorkspaceReads: workspace && store.workspaceReadsAvailable)
            }, workspaceBinding: {
                guard agentEnabled else { return nil }
                return try NativeWorkspaceRunBinding(configuration: .init(grantID: workspaceGrantID,
                    tools: NativeSubscriptionToolCatalog.readNames)) { _, _ in
                        XCTFail("The account fixture never invokes native tools")
                        return .init(success: false, output: "unused")
                    }
            }, claudeAgentFallback: { _, _ in
                if fallbackToChat { agentEnabled = false }
            }, library: library, requiresDurableLibrary: true)
        pane.select(threadID: thread.id)
        pane.draft = "Wait for folder hydration"
        try await wait { pane.canSend }
        pane.draft = ""
        addTeardownBlock { await MainActor.run { pane.cancel() } }
        return .init(store: store, client: client, pane: pane, library: library, profile: profile, storage: storage, threadID: thread.id)
    }

    private func queuedFenceFixture(mode: QueuedClaudeFenceRuntime.Mode) async throws -> QueuedClaudeFenceFixture {
        let history = try ProjectDirectoryFixture()
        addTeardownBlock { try? history.remove() }
        let profile = NativeDeviceProfileStore(rootURL: history.root)
        let owner = try await profile.bootstrap()
        let storage = NativeChatFolderThreadStorage(rootURL: history.root, owner: owner)
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread()
        let provider = NativeLocalModelProvider(kind: .claude, providerId: "claude", modelId: "sonnet", baseUrl: "")
        let ticket = UUID().uuidString
        let runtime = QueuedClaudeFenceRuntime(mode: mode)
        let nativeCalls = ClaudeNativeCallCounter()
        let binding = try NativeWorkspaceRunBinding(configuration: .init(grantID: UUID().uuidString.lowercased(),
            tools: NativeSubscriptionToolCatalog.readNames)) { _, _ in
            await nativeCalls.record()
            return .init(success: false, output: "No synthetic native call is authorized")
        }
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: provider,
            configuration: {
                NativeModelConfiguration(provider: provider, subscriptionConnectionID: ticket,
                    supportsSubscriptionWorkspaceReads: true)
            }, workspaceBinding: { binding }, library: library, requiresDurableLibrary: true)
        pane.select(threadID: thread.id)
        pane.draft = "Wait for folder hydration"
        try await wait { pane.canSend }
        pane.draft = ""
        addTeardownBlock {
            runtime.finishHeld(throwing: NativeRuntimeError.cancelled)
            await MainActor.run { pane.cancel() }
        }
        return .init(pane: pane, library: library, profile: profile, storage: storage, threadID: thread.id,
                     runtime: runtime, binding: binding, nativeCalls: nativeCalls)
    }
    private func reload(_ fixture: ClaudeLibraryFixture) async throws -> NativeChatLibraryService {
        try await reload(fixture.library, profile: fixture.profile, storage: fixture.storage)
    }
    private func reload(_ library: NativeChatLibraryService, profile: NativeDeviceProfileStore,
                        storage: NativeChatFolderThreadStorage) async throws -> NativeChatLibraryService {
        let reloaded = NativeChatLibraryService(ownerID: library.ownerID, profile: profile, storage: storage)
        await reloaded.load()
        return reloaded
    }
    private func close(_ fixture: ClaudeLibraryFixture) async throws {
        try await join { await fixture.pane.retire().value }
        try await join { await fixture.store.disconnect() }
    }
    private func join(_ body: @escaping @MainActor () async -> Void) async throws {
        let marker = ClaudeLibraryMarker()
        let task = Task { await body(); marker.done = true }
        addTeardownBlock { task.cancel() }
        try await wait { marker.done }
        await task.value
    }
    private func drain(_ library: NativeChatLibraryService, threadID: UUID) async throws -> Bool {
        let marker = ClaudeLibraryMarker()
        let task = Task { marker.value = await library.drain(threadID: threadID); marker.done = true }
        addTeardownBlock { task.cancel() }
        try await wait { marker.done }
        await task.value
        return marker.value
    }
    private func wait(_ predicate: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(try await predicate()) {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            await Task.yield()
        }
    }
}

@MainActor private struct ClaudeLibraryFixture {
    let store: NativeClaudeSubscriptionStore
    let client: ClaudeLibraryClient
    let pane: NativeChatPaneStore
    let library: NativeChatLibraryService
    let profile: NativeDeviceProfileStore
    let storage: NativeChatFolderThreadStorage
    let threadID: UUID
}
@MainActor private struct QueuedClaudeFenceFixture {
    let pane: NativeChatPaneStore
    let library: NativeChatLibraryService
    let profile: NativeDeviceProfileStore
    let storage: NativeChatFolderThreadStorage
    let threadID: UUID
    let runtime: QueuedClaudeFenceRuntime
    let binding: NativeWorkspaceRunBinding
    let nativeCalls: ClaudeNativeCallCounter
}
private actor ClaudeNativeCallCounter {
    private(set) var count = 0
    func record() { count += 1 }
}
/// The original publication fence is revoked before the pane can read any
/// queued event. This removes scheduler timing from the failure/Stop contract.
private final class QueuedClaudeFenceRuntime: LegacyPreparedTestRuntime, @unchecked Sendable {
    enum Mode: Sendable { case typedFailure, storageFailure, normalEnd, held }
    private let mode: Mode
    private let lock = NSLock()
    private var held: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation?
    init(mode: Mode) { self.mode = mode }

    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.unsafeCapabilities) }
    }
    func events(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?,
                subscriptionBinding: NativeSubscriptionRunBinding?) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        guard let binding = subscriptionBinding else {
            return AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.unsafeCapabilities) }
        }
        return AsyncThrowingStream { continuation in
            continuation.yield(.accepted)
            continuation.yield(.delta("QUEUE-ONLY-PARTIAL-DO-NOT-PUBLISH"))
            binding.workspace.publicationFence.revoke()
            switch mode {
            case .typedFailure: continuation.finish(throwing: NativeClaudeWorkspaceProtocolFailure())
            case .storageFailure: continuation.finish(throwing: NativeChatLibraryError.unavailable)
            case .normalEnd: continuation.finish()
            case .held: lock.withLock { held = continuation }
            }
        }
    }
    var hasHeldStream: Bool { lock.withLock { held != nil } }
    func finishHeld(throwing error: Error) {
        let original = lock.withLock { let original = held; held = nil; return original }
        original?.finish(throwing: error)
    }
    func cancel(requestID: String) async {}
    func cleanup(requestID: String, mode: NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState { .settled }
}
@MainActor private final class ClaudeLibraryMarker { var done = false; var value = false }
private struct ClaudeLibraryNoLocalLaunch: NativeRuntimeExecutableLocating {
    func locate() throws -> NativeRuntimeExecutableLocation { XCTFail("Subscription routing must not launch a local runtime"); throw NativeRuntimeError.launchFailed }
}
private actor ClaudeLibraryGate {
    private(set) var entered = false
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func hold() async { entered = true; if !released { await withCheckedContinuation { waiters.append($0) } } }
    func release() { released = true; let original = waiters; waiters.removeAll(); original.forEach { $0.resume() } }
}
/// The runtime settles native cleanup before publishing a terminal error. Hold
/// its final acknowledgment to exercise ownership after fallback persistence.
private final class ClaudeLibraryAcknowledgmentGate: @unchecked Sendable {
    private let lock = NSLock()
    private var enteredValue = false
    private var released = false
    var entered: Bool { lock.withLock { enteredValue } }
    func allowAcknowledgment() -> Bool {
        lock.withLock { enteredValue = true; return released }
    }
    func release() { lock.withLock { released = true } }
}
private struct ClaudeLibraryAcknowledgmentRuntime: NativeChatRuntime {
    let base: any NativeChatRuntime
    let gate: ClaudeLibraryAcknowledgmentGate
    func supportsPreparedRuns(for request: NativeRuntimeGenerateRequest) -> Bool {
        base.supportsPreparedRuns(for: request)
    }
    func prepareRun(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?,
                    subscriptionBinding: NativeSubscriptionRunBinding?,
                    workspaceBinding: NativeWorkspaceRunBinding?) throws -> NativePreparedRuntimeRun {
        let original = try base.prepareRun(for: request, toolHandler: toolHandler,
            subscriptionBinding: subscriptionBinding, workspaceBinding: workspaceBinding)
        return NativePreparedRuntimeRun(requestID: original.requestID,
            start: { original.events() }, cancel: { original.requestCancellation() },
            cleanup: { await original.cleanup($0) },
            acknowledge: { gate.allowAcknowledgment() && original.acknowledgeCleanup() },
            contextAccounting: { original.contextAccountingSnapshot() })
    }
    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        XCTFail("The held acknowledgment fixture requires the production prepared route")
        return AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.unsafeCapabilities) }
    }
    func cancel(requestID: String) async { await base.cancel(requestID: requestID) }
    func cleanup(requestID: String, mode: NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState {
        await base.cleanup(requestID: requestID, mode: mode)
    }
}
private actor ClaudeLibraryReceipt {
    static let prefix = "e\u{301} 👩🏽‍💻\nOriginal partial"
    let request: NativeRuntimeGenerateRequest
    private let gate: ClaudeLibraryGate?
    private let failure: (any Error & Sendable)?
    private let failureBeforeEvents: Bool
    private var started = false, returned = false, cancelled = false, acknowledged = false
    private var joins: [CheckedContinuation<Void, Never>] = []
    init(_ request: NativeRuntimeGenerateRequest, gate: ClaudeLibraryGate?, failure: (any Error & Sendable)? = nil,
         failureBeforeEvents: Bool = false) {
        self.request = request; self.gate = gate; self.failure = failure
        self.failureBeforeEvents = failureBeforeEvents
    }
    func run(_ sink: @Sendable (NativeRuntimeEvent) async throws -> Void) async throws {
        guard !started, !cancelled else { throw NativeRuntimeError.cancelled }
        started = true
        do {
            if failureBeforeEvents, let failure { throw failure }
            try await sink(.accepted)
            try await sink(.delta(Self.prefix))
            await gate?.hold()
            guard !cancelled else { throw NativeRuntimeError.cancelled }
            if let failure { throw failure }
            try await sink(.completed(text: Self.prefix, finishReason: "stop", usage: nil))
            didReturn()
        } catch { didReturn(); throw error }
    }
    private func didReturn() { returned = true; let pending = joins; joins.removeAll(); pending.forEach { $0.resume() } }
    func cleanup(_ mode: NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState {
        if acknowledged { return .settled }
        if mode == .cancel { cancelled = true }
        if !started { didReturn() }
        if !returned { await withCheckedContinuation { joins.append($0) } }
        return .settled
    }
    func acknowledge() -> Bool { guard returned else { return false }; acknowledged = true; return true }
    func snapshot() -> (runs: Int, cancellations: Int, acknowledgments: Int) {
        (started ? 1 : 0, cancelled ? 1 : 0, acknowledged ? 1 : 0)
    }
}
private actor ClaudeLibraryClient: NativeClaudeAccountConnecting {
    struct Snapshot { let textReservations: Int; let workspaceReservations: Int; let runs: Int; let cancellations: Int; let acknowledgments: Int; let disconnects: Int }
    nonisolated let supportsWorkspaceReads = true
    private var holdCatalogValue = false
    private(set) var catalogHeld = false
    private var catalogContinuation: CheckedContinuation<Void, Never>?
    func holdCatalog() { holdCatalogValue = true }
    func releaseCatalog() { holdCatalogValue = false; catalogHeld = false; catalogContinuation?.resume(); catalogContinuation = nil }
    private let firstGate: ClaudeLibraryGate?
    private let firstFailure: (any Error & Sendable)?
    private let firstFailureBeforeEvents: Bool
    private var receipts: [ClaudeLibraryReceipt] = []
    private var active: ClaudeLibraryReceipt?
    private(set) var requests: [NativeRuntimeGenerateRequest] = []
    private var textReservations = 0, workspaceReservations = 0, disconnects = 0
    init(firstGate: ClaudeLibraryGate?, firstFailure: (any Error & Sendable)? = nil,
         firstFailureBeforeEvents: Bool = false) {
        self.firstGate = firstGate; self.firstFailure = firstFailure
        self.firstFailureBeforeEvents = firstFailureBeforeEvents
    }
    private func reserve(_ request: NativeRuntimeGenerateRequest) throws -> ClaudeLibraryReceipt {
        guard active == nil, !catalogHeld else { throw NativeRuntimeError.busy }
        let receipt = ClaudeLibraryReceipt(request, gate: receipts.isEmpty ? firstGate : nil,
            failure: receipts.isEmpty ? firstFailure : nil,
            failureBeforeEvents: receipts.isEmpty && firstFailureBeforeEvents)
        active = receipt; receipts.append(receipt); requests.append(request)
        return receipt
    }
    func reserveText(_ request: NativeRuntimeGenerateRequest) async throws -> NativeClaudePreparedTextReservation {
        let receipt = try reserve(request); textReservations += 1
        return .init(run: { sink in try await receipt.run(sink) }, cleanup: { mode in await receipt.cleanup(mode) },
            acknowledge: { [self] in await acknowledge(receipt) })
    }
    func reserveWorkspace(_ request: NativeRuntimeGenerateRequest, binding: NativeSubscriptionRunBinding) async throws -> NativeClaudeWorkspaceReservation {
        guard request.requestID == binding.requestID, request.subscriptionConnectionID == binding.subscriptionConnectionID else { throw NativeRuntimeError.unsafeCapabilities }
        let receipt = try reserve(request); workspaceReservations += 1
        return .init(run: { sink in try await receipt.run { try sink($0) } }, cleanup: { mode in await receipt.cleanup(mode) },
            acknowledge: { [self] in await acknowledge(receipt) })
    }
    private func acknowledge(_ receipt: ClaudeLibraryReceipt) async -> Bool {
        guard await receipt.acknowledge() else { return false }
        if active === receipt { active = nil }
        return true
    }
    func models() async throws -> [NativeClaudeModel] {
        if holdCatalogValue { catalogHeld = true; await withCheckedContinuation { catalogContinuation = $0 } }
        return [.init(id: "claude-opus-4-7[1m]", displayName: "Synthetic Opus",
            reasoningEfforts: ["low", "high"].map { .init(effort: $0, description: "Synthetic") })]
    }
    func readAccount() async throws -> NativeClaudeAccountSummary? { .init(authMethod: "claude.ai", subscriptionType: "pro") }
    func login(subscription: Bool, onChallenge: @escaping @Sendable (NativeClaudeLoginChallenge) async -> Void) async throws { XCTFail("No authentication"); throw NativeClaudeAccountError.invalidRequest }
    func generateText(_ request: NativeRuntimeGenerateRequest, onEvent: @escaping @Sendable (NativeRuntimeEvent) async throws -> Void) async throws { XCTFail("No legacy text fallback"); throw NativeRuntimeError.unsafeCapabilities }
    func generateWorkspace(_ request: NativeRuntimeGenerateRequest, binding: NativeSubscriptionRunBinding, onEvent: @escaping @Sendable (NativeRuntimeEvent) throws -> Void) async throws { XCTFail("No legacy workspace fallback"); throw NativeRuntimeError.unsafeCapabilities }
    func cancelText(requestID: String) async { XCTFail("No legacy string cancellation") }
    func cancelWorkspace(requestID: String) async { XCTFail("No legacy string cancellation") }
    var cleanupState: NativeRuntimeCleanupState { disconnects > 0 && active == nil ? .settled : .pending }
    func disconnectState() async -> NativeRuntimeCleanupState {
        disconnects += 1
        if let active { _ = await active.cleanup(.cancel); _ = await acknowledge(active) }
        return .settled
    }
    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState { await disconnectState() }
    func disconnect() async -> Bool { await disconnectState() == .settled }
    func snapshot() async -> Snapshot {
        var runs = 0, cancellations = 0, acknowledgments = 0
        for receipt in receipts {
            let state = await receipt.snapshot()
            runs += state.runs; cancellations += state.cancellations; acknowledgments += state.acknowledgments
        }
        return .init(textReservations: textReservations, workspaceReservations: workspaceReservations,
            runs: runs, cancellations: cancellations, acknowledgments: acknowledgments, disconnects: disconnects)
    }
}
