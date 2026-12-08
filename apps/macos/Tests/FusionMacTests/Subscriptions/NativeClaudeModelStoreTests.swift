import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class NativeClaudeModelStoreTests: XCTestCase {
    func testConnectDiscoversOnceAndExplicitRefreshCoalesces() async throws {
        let client = ModelAccountFixture(held: true)
        let store = makeStore(client)
        store.reconnectSavedAccount()
        try await wait { store.isConnected && store.loadingModels }
        let ticket = try XCTUnwrap(store.chatAdmissionID)
        XCTAssertFalse(store.hasLoadedModels)
        try await waitAsync { await client.modelCalls == 1 }
        store.loadModels(); store.loadModels()
        let calls = await client.modelCalls
        XCTAssertEqual(calls, 1)
        await client.release()
        try await wait { !store.loadingModels }
        XCTAssertEqual(store.chatAdmissionID, ticket)
        XCTAssertTrue(store.hasLoadedModels)
        XCTAssertEqual(store.models.map(\.id), ["opus", "opus[1m]", "claude-opus-4-7[1m]"])
        XCTAssertEqual(store.models[0].reasoningEfforts?.map(\.effort), ["low", "max"])
        XCTAssertEqual(store.models[1].reasoningEfforts?.map(\.effort), ["high", "xhigh"])
        XCTAssertNil(store.models[0].defaultReasoningEffort)
        XCTAssertNil(store.modelStatus)
        XCTAssertTrue(store.modelWarning?.contains("unsupported") == true)
        XCTAssertTrue(store.modelWarning?.contains("usage-credit approval") == true)
        await store.disconnect()
        XCTAssertTrue(store.models.isEmpty)
        XCTAssertFalse(store.hasLoadedModels)
        XCTAssertNil(store.modelWarning)
    }

    func testOfflineRefreshPreservesSameAccountChoicesAndReportsFailure() async throws {
        let client = ModelAccountFixture()
        let store = makeStore(client)
        store.reconnectSavedAccount()
        try await wait { !store.models.isEmpty && !store.loadingModels }
        let original = store.models
        XCTAssertNotNil(store.modelWarning)
        XCTAssertNil(store.modelStatus)
        await client.failRefresh()
        store.loadModels()
        try await wait { !store.loadingModels }
        XCTAssertEqual(store.models, original)
        XCTAssertTrue(store.hasLoadedModels)
        XCTAssertTrue(store.modelStatus?.contains("retry") == true)
        XCTAssertNil(store.modelWarning)
        XCTAssertTrue(store.isConnected)
        await client.allowRefresh()
        store.loadModels()
        try await wait { !store.loadingModels }
        XCTAssertEqual(store.models, original)
        XCTAssertNil(store.modelStatus)
        XCTAssertNotNil(store.modelWarning)
        await store.disconnect()
        XCTAssertNil(store.modelStatus)
        XCTAssertNil(store.modelWarning)
    }

    func testEmptySuccessfulCatalogIsLoadedAndDoesNotReplaceAdmission() async throws {
        let client = ModelAccountFixture(empty: true)
        let store = makeStore(client)
        store.reconnectSavedAccount()
        try await wait { store.hasLoadedModels }
        XCTAssertTrue(store.models.isEmpty)
        XCTAssertNil(store.modelStatus)
        let ticket = store.chatAdmissionID
        store.loadModels()
        try await wait { !store.loadingModels }
        XCTAssertEqual(store.chatAdmissionID, ticket)
        await store.disconnect()
    }

    func testAllFilteredCatalogIsSuccessfulWithWarning() async throws {
        let store = makeStore(ModelAccountFixture(unsupportedOnly: true))
        store.reconnectSavedAccount()
        try await wait { store.hasLoadedModels && !store.loadingModels }
        XCTAssertTrue(store.models.isEmpty)
        XCTAssertNil(store.modelStatus)
        XCTAssertNotNil(store.modelWarning)
        await store.disconnect()
        XCTAssertNil(store.modelWarning)
    }

    func testRefreshDuringResponseIsSkippedWithoutRevokingAdmission() async throws {
        let client = ModelAccountFixture()
        let store = makeStore(client)
        store.reconnectSavedAccount()
        try await wait { store.hasLoadedModels && !store.loadingModels }
        let ticket = try XCTUnwrap(store.chatAdmissionID)
        let runtime = store.makeChatRuntime()
        let request = try NativeRuntimeGenerateRequest(prompt: "fixture",
            provider: .init(kind: .claude, providerId: "claude", modelId: "claude-opus-4-7[1m]", baseUrl: ""),
            subscriptionConnectionID: ticket)
        let response = Task { for try await _ in runtime.events(for: request) {} }
        try await waitAsync { await client.textStarted }
        let now = Date(timeIntervalSince1970: 4_102_444_800)
        store.refreshModelsIfStale(now: now)
        XCTAssertFalse(store.loadingModels)
        XCTAssertEqual(store.chatAdmissionID, ticket)
        let calls = await client.modelCalls
        XCTAssertEqual(calls, 1)
        await client.releaseText()
        try await response.value
        try await wait {
            store.refreshModelsIfStale(now: now)
            return store.loadingModels
        }
        try await wait { !store.loadingModels }
        let refreshedCalls = await client.modelCalls
        XCTAssertEqual(refreshedCalls, 2) // Busy skip did not consume the interval.
        XCTAssertEqual(store.chatAdmissionID, ticket)
        await store.disconnect()
    }

    func testDisconnectDiscardsHeldDiscoveryAndQuitBlocksRefresh() async throws {
        let client = ModelAccountFixture(held: true)
        let store = makeStore(client)
        store.reconnectSavedAccount()
        try await waitAsync { await client.modelCalls == 1 }
        let quit = try XCTUnwrap(store.prepareForNativeQuit())
        XCTAssertTrue(quit.freeze())
        store.refreshModelsIfStale(now: .distantFuture)
        store.loadModels()
        let calls = await client.modelCalls
        XCTAssertEqual(calls, 1)
        let drained = await quit.drain()
        XCTAssertTrue(drained)
        XCTAssertTrue(store.models.isEmpty)
        XCTAssertFalse(store.loadingModels)
        XCTAssertNil(store.modelStatus)
        XCTAssertFalse(store.isConnected)
    }

    func testActivationRefreshThrottlesFailuresAndRetriesAtFiveMinutes() async throws {
        let client = ModelAccountFixture()
        let store = makeStore(client)
        let now = Date(timeIntervalSince1970: 4_102_444_800)
        store.refreshModelsIfStale(now: now) // Disconnected attempts must not consume the interval.
        store.reconnectSavedAccount()
        try await wait { store.hasLoadedModels && !store.loadingModels }
        await client.failRefresh()
        store.refreshModelsIfStale(now: now)
        try await wait { !store.loadingModels }
        var calls = await client.modelCalls
        XCTAssertEqual(calls, 2)
        XCTAssertNotNil(store.modelStatus)
        store.refreshModelsIfStale(now: now.addingTimeInterval(299))
        XCTAssertFalse(store.loadingModels)
        calls = await client.modelCalls
        XCTAssertEqual(calls, 2)
        await client.allowRefresh()
        store.refreshModelsIfStale(now: now.addingTimeInterval(300))
        try await wait { !store.loadingModels }
        calls = await client.modelCalls
        XCTAssertEqual(calls, 3)
        XCTAssertTrue(store.hasLoadedModels)
        await store.disconnect()
        store.reconnectSavedAccount()
        try await wait { store.hasLoadedModels && !store.loadingModels }
        store.refreshModelsIfStale(now: now)
        try await wait { !store.loadingModels }
        calls = await client.modelCalls
        XCTAssertEqual(calls, 5) // Reconnect resets the previous future-dated attempt.
        await store.disconnect()
    }

    func test75FFirstSendWaitsForCurrentCatalogAndDispatchesOnce() async throws {
        let f = try await PerChatSelectionFixture.make()
        let client = ModelAccountFixture(held: true)
        let claude = makeStore(client)
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in XCTFail(); return false })
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }; workspace.nativeCompositionIsClear = { true }
        workspace.bindChatModels(f.selection, local: f.local, codex: codex, claude: claude)
        workspace.bindChatLibrary(f.library)
        try f.selection.initializeLibrary(f.library)
        try f.selection.updateCatalog([.init(id: "claude-opus-4-7[1m]", displayName: "Remembered Opus")], for: .claude)
        try f.selection.selectProvider(.claude, for: f.key(f.a))
        try f.selection.selectModel("claude-opus-4-7[1m]", local: f.local, chat: f.key(f.a))
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        chat.select(threadID: f.a); workspace.focus(paneID)
        chat.draft = "Synthetic catalog admission request"
        claude.reconnectSavedAccount()
        try await waitAsync { await client.modelCalls == 1 }
        let ticket = try XCTUnwrap(claude.chatAdmissionID)
        XCTAssertTrue(claude.loadingModels)
        XCTAssertTrue(workspace.canSubmitChat(from: paneID))
        XCTAssertThrowsError(try workspace.currentChatConfiguration(paneID: paneID))
        workspace.sendChat(from: paneID)
        workspace.sendChat(from: paneID)
        XCTAssertTrue(chat.isRunning, "A pending Send can be stopped before any provider request")
        XCTAssertTrue(chat.queuedSendMessage?.contains("Connecting…") == true)
        XCTAssertEqual(chat.draft, "Synthetic catalog admission request")
        var calls = await client.textCalls
        XCTAssertEqual(calls, 0)
        await client.release()
        try await wait { claude.hasLoadedModels && !claude.loadingModels }
        try await waitAsync { await client.textCalls == 1 }
        calls = await client.textCalls
        XCTAssertEqual(calls, 1, "queue=\(chat.queuedSendMessage ?? "none"); chatError=\(chat.errorMessage ?? "none")")
        let configuration = try workspace.currentChatConfiguration(paneID: paneID)
        XCTAssertEqual(configuration.provider.modelId, "claude-opus-4-7[1m]")
        XCTAssertEqual(configuration.subscriptionConnectionID, ticket)
        XCTAssertEqual(claude.chatAdmissionID, ticket)
        await client.releaseText()
        try await wait { !chat.isRunning }
        _ = await workspace.finishNativeClose()?.value
        await claude.disconnect()
    }

    func test75GConnectingSendContinuesAfterSwitchingChats() async throws {
        try await checkConnectingSendAfterSwitchingChats(stop: false)
    }

    func test75GStopCancelsConnectingSendAndKeepsOriginalDraft() async throws {
        try await checkConnectingSendAfterSwitchingChats(stop: true)
    }

    private func checkConnectingSendAfterSwitchingChats(stop: Bool) async throws {
        let f = try await PerChatSelectionFixture.make()
        let client = ModelAccountFixture(held: true)
        let claude = makeStore(client)
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in XCTFail(); return false })
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }; workspace.nativeCompositionIsClear = { true }
        workspace.bindChatModels(f.selection, local: f.local, codex: codex, claude: claude)
        workspace.bindChatLibrary(f.library)
        try f.selection.initializeLibrary(f.library)
        try f.selection.updateCatalog([.init(id: "claude-opus-4-7[1m]", displayName: "Remembered Opus")], for: .claude)
        try f.selection.selectProvider(.claude, for: f.key(f.a))
        try f.selection.selectModel("claude-opus-4-7[1m]", local: f.local, chat: f.key(f.a))
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        chat.select(threadID: f.a); workspace.focus(paneID)
        chat.draft = "Synthetic catalog admission request"
        claude.reconnectSavedAccount()
        try await waitAsync { await client.modelCalls == 1 }
        XCTAssertTrue(claude.loadingModels)
        XCTAssertTrue(workspace.canSubmitChat(from: paneID))
        XCTAssertThrowsError(try workspace.currentChatConfiguration(paneID: paneID))
        workspace.sendChat(from: paneID)
        workspace.sendChat(from: paneID)
        XCTAssertTrue(chat.isRunning, "A pending Send can be stopped before any provider request")
        XCTAssertTrue(chat.queuedSendMessage?.contains("Connecting…") == true)
        XCTAssertEqual(chat.draft, "Synthetic catalog admission request")
        var calls = await client.textCalls
        XCTAssertEqual(calls, 0)
        workspace.selectChat(threadID: f.b)
        XCTAssertEqual(workspace.focusedChatThreadID, f.b)
        if stop {
            workspace.selectChat(threadID: f.a)
            XCTAssertTrue(workspace.canStopFocusedChat)
            workspace.stopFocusedChat()
            XCTAssertEqual(workspace.chatStore(for: paneID)?.draft, "Synthetic catalog admission request")
            workspace.selectChat(threadID: f.b)
        }
        await client.release()
        try await wait { claude.hasLoadedModels && !claude.loadingModels }
        if stop {
            try await wait { !chat.isRunning }
            calls = await client.textCalls
            XCTAssertEqual(calls, 0)
            XCTAssertEqual(f.library.thread(id: f.a)?.messages.count, 0)
            workspace.selectChat(threadID: f.a)
            XCTAssertEqual(workspace.chatStore(for: paneID)?.draft, "Synthetic catalog admission request")
            _ = await workspace.finishNativeClose()?.value
            await claude.disconnect()
            return
        }
        try await waitAsync { await client.textCalls == 1 }
        calls = await client.textCalls
        XCTAssertEqual(calls, 1, "queue=\(chat.queuedSendMessage ?? "none"); chatError=\(chat.errorMessage ?? "none")")
        await client.releaseText()
        try await wait {
            f.library.thread(id: f.a)?.messages.last?.role == .assistant
        }
        XCTAssertEqual(f.library.thread(id: f.a)?.messages.filter { $0.role == .user }.count, 1)
        XCTAssertEqual(f.library.thread(id: f.b)?.messages.count, 0)
        XCTAssertEqual(workspace.focusedChatThreadID, f.b)
        workspace.selectChat(threadID: f.a)
        XCTAssertEqual(workspace.chatStore(for: paneID)?.draft, "")
        _ = await workspace.finishNativeClose()?.value
        await claude.disconnect()
    }

    func test75FFirstSendWaitsForSavedAccountStatusThenCatalog() async throws {
        let f = try await PerChatSelectionFixture.make()
        let client = ModelAccountFixture(held: true, holdStatus: true)
        let claude = makeStore(client)
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
                                                  openBrowser: { _ in XCTFail(); return false })
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }; workspace.nativeCompositionIsClear = { true }
        workspace.bindChatModels(f.selection, local: f.local, codex: codex, claude: claude)
        workspace.bindChatLibrary(f.library)
        try f.selection.initializeLibrary(f.library)
        try f.selection.updateCatalog([.init(id: "claude-opus-4-7[1m]", displayName: "Remembered Opus")], for: .claude)
        try f.selection.selectProvider(.claude, for: f.key(f.a))
        try f.selection.selectModel("claude-opus-4-7[1m]", local: f.local, chat: f.key(f.a))
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        chat.select(threadID: f.a); workspace.focus(paneID)
        chat.draft = "Prompt sent during saved status"
        claude.reconnectSavedAccount()
        try await waitAsync { await client.statusCalls == 1 }
        XCTAssertTrue(claude.isConnecting)
        XCTAssertTrue(workspace.canSubmitChat(from: paneID))
        workspace.sendChat(from: paneID)
        workspace.sendChat(from: paneID)
        XCTAssertTrue(chat.queuedSendMessage?.contains("Connecting…") == true)
        XCTAssertEqual(chat.draft, "Prompt sent during saved status")
        var calls = await client.textCalls
        XCTAssertEqual(calls, 0)
        await client.releaseStatus()
        try await waitAsync { await client.modelCalls == 1 }
        calls = await client.textCalls
        XCTAssertEqual(calls, 0)
        await client.release()
        try await waitAsync { await client.textCalls == 1 }
        calls = await client.textCalls
        XCTAssertEqual(calls, 1, "queue=\(chat.queuedSendMessage ?? "none"); chatError=\(chat.errorMessage ?? "none")")
        await client.releaseText()
        try await wait { !chat.isRunning }
        _ = await workspace.finishNativeClose()?.value
        await claude.disconnect()
    }

    func test75FFirstNewChatSendWaitsForCatalogWithoutRetargeting() async throws {
        let f = try await PerChatSelectionFixture.make()
        let client = ModelAccountFixture(held: true)
        let claude = makeStore(client)
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
                                                  openBrowser: { _ in XCTFail(); return false })
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }; workspace.nativeCompositionIsClear = { true }
        workspace.bindChatModels(f.selection, local: f.local, codex: codex, claude: claude)
        workspace.bindChatLibrary(f.library)
        try f.selection.initializeLibrary(f.library)
        try f.selection.updateCatalog([.init(id: "claude-opus-4-7[1m]", displayName: "Remembered Opus")], for: .claude)
        try f.selection.selectProvider(.claude)
        try f.selection.selectModel("claude-opus-4-7[1m]", local: f.local)
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        chat.select(threadID: nil); workspace.focus(paneID)
        chat.draft = "First prompt in a new chat"
        claude.reconnectSavedAccount()
        try await waitAsync { await client.modelCalls == 1 }
        XCTAssertTrue(workspace.canSubmitChat(from: paneID))
        workspace.sendChat(from: paneID)
        workspace.sendChat(from: paneID)
        XCTAssertTrue(chat.queuedSendMessage?.contains("Connecting…") == true)
        await client.release()
        try await waitAsync { await client.textCalls == 1 }
        let calls = await client.textCalls
        XCTAssertEqual(calls, 1, "queue=\(chat.queuedSendMessage ?? "none"); chatError=\(chat.errorMessage ?? "none")")
        XCTAssertNotNil(chat.selectedThreadID)
        await client.releaseText()
        try await wait { !chat.isRunning }
        _ = await workspace.finishNativeClose()?.value
        await claude.disconnect()
    }

    func test75FEditedAndRestoredDraftCannotConsumePendingFirstSend() async throws {
        try await checkRestoredSelectionCannotConsumePendingFirstSend(editedModel: false)
    }

    func test75FChangedAndRestoredModelCannotConsumePendingFirstSend() async throws {
        try await checkRestoredSelectionCannotConsumePendingFirstSend(editedModel: true)
    }

    private func checkRestoredSelectionCannotConsumePendingFirstSend(editedModel: Bool) async throws {
        let f = try await PerChatSelectionFixture.make()
        let client = ModelAccountFixture(held: true)
        let claude = makeStore(client)
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
                                                  openBrowser: { _ in XCTFail(); return false })
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }; workspace.nativeCompositionIsClear = { true }
        workspace.bindChatModels(f.selection, local: f.local, codex: codex, claude: claude)
        workspace.bindChatLibrary(f.library)
        try f.selection.initializeLibrary(f.library)
        try f.selection.updateCatalog([
            .init(id: "claude-opus-4-7[1m]", displayName: "Remembered Opus"),
            .init(id: "claude-sonnet-4-6", displayName: "Synthetic Sonnet")
        ], for: .claude)
        try f.selection.selectProvider(.claude, for: f.key(f.a))
        try f.selection.selectModel("claude-opus-4-7[1m]", local: f.local, chat: f.key(f.a))
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        chat.select(threadID: f.a); workspace.focus(paneID)
        let original = "Keep this exact draft"
        chat.draft = original
        claude.reconnectSavedAccount()
        try await waitAsync { await client.modelCalls == 1 }
        workspace.sendChat(from: paneID)
        XCTAssertTrue(chat.queuedSendMessage?.contains("Connecting…") == true)
        if editedModel {
            try f.selection.selectModel("claude-sonnet-4-6", local: f.local, chat: f.key(f.a))
            try f.selection.selectModel("claude-opus-4-7[1m]", local: f.local, chat: f.key(f.a))
        } else {
            chat.draft = "Changed while connecting"
            chat.draft = original
        }
        await client.release()
        try await wait { claude.hasLoadedModels && !claude.loadingModels }
        try await wait { chat.queuedSendMessage?.contains("canceled") == true }
        XCTAssertEqual(chat.draft, original)
        let calls = await client.textCalls
        XCTAssertEqual(calls, 0)
        _ = await workspace.finishNativeClose()?.value
        await claude.disconnect()
    }

    func test75HExplicitClaudeStatusCheckRetainsConnectedLabelAcrossCatalogRefresh() async throws {
        let client = ModelAccountFixture()
        let store = makeStore(client)
        store.reconnectSavedAccount()
        try await wait { store.hasLoadedModels && !store.loadingModels }
        XCTAssertEqual(store.connectionStatusText, "Connected · Claude Pro")
        var statusCalls = await client.statusCalls
        XCTAssertEqual(statusCalls, 1)

        store.loadModels()
        try await wait { !store.loadingModels }
        statusCalls = await client.statusCalls
        XCTAssertEqual(statusCalls, 2, "An explicit check must read current account status, not infer it from models")
        XCTAssertFalse(store.hasVerifiedTurn, "A status/catalog check is distinct from a completed response")
        XCTAssertEqual(store.connectionStatusText, "Connected · Claude Pro")
        await store.disconnect()
    }

    func test75HStatusFailureIsUnverifiedButCatalogFailureKeepsSuccessfulStatus() async throws {
        for failedStatus in [true, false] {
            let client = ModelAccountFixture()
            let store = makeStore(client)
            store.reconnectSavedAccount()
            try await wait { store.hasLoadedModels && !store.loadingModels }
            if failedStatus { await client.failStatusCheck() }
            else { await client.failRefresh() }

            store.loadModels()
            try await wait { !store.loadingModels }
            let statusCalls = await client.statusCalls
            let modelCalls = await client.modelCalls
            XCTAssertEqual(statusCalls, 2)
            XCTAssertEqual(modelCalls, failedStatus ? 1 : 2,
                "A failed status check must not proceed to catalog discovery")
            XCTAssertEqual(store.connectionStatusText, failedStatus ? "Signed in (not checked yet)" : "Connected · Claude Pro")
            XCTAssertFalse(store.hasVerifiedTurn)
            await store.disconnect()
        }
    }

    func test75FChangedClaudeAccountRevokesTicketInsteadOfCheckingOldConnection() async throws {
        let client = ModelAccountFixture()
        let store = makeStore(client)
        store.reconnectSavedAccount()
        try await wait { store.hasLoadedModels && !store.loadingModels }
        XCTAssertNotNil(store.chatAdmissionID)
        await client.changeAccount()
        store.loadModels()
        try await wait { store.chatAdmissionID == nil }
        XCTAssertFalse(store.hasLoadedModels)
        XCTAssertFalse(store.hasCheckedConnection)
        let calls = await client.modelCalls
        XCTAssertEqual(calls, 1, "A changed account must not publish another catalog under the old ticket")
        await store.disconnect()
    }

    private func makeStore(_ client: ModelAccountFixture) -> NativeClaudeSubscriptionStore {
        NativeClaudeSubscriptionStore(factory: { client }, openBrowser: { _ in XCTFail("No login for catalog refresh"); return false })
    }
    private func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<300 { if predicate() { return }; try await Task.sleep(for: .milliseconds(5)) }
        XCTFail("Catalog state did not settle")
    }
    private func waitAsync(_ predicate: () async -> Bool) async throws {
        for _ in 0..<300 { if await predicate() { return }; try await Task.sleep(for: .milliseconds(5)) }
        XCTFail("Catalog operation did not start")
    }
}

private actor ModelAccountFixture: NativeClaudeAccountConnecting {
    private var held: Bool
    private var holdStatus: Bool
    private let empty: Bool
    private let unsupportedOnly: Bool
    private var fail = false
    private var failStatus = false
    private var changedAccount = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var statusWaiter: CheckedContinuation<Void, Never>?
    private var textWaiter: CheckedContinuation<Void, Never>?
    private(set) var textStarted = false
    private(set) var textCalls = 0
    private(set) var statusCalls = 0
    private(set) var modelCalls = 0
    init(held: Bool = false, holdStatus: Bool = false, empty: Bool = false, unsupportedOnly: Bool = false) {
        self.held = held; self.holdStatus = holdStatus; self.empty = empty; self.unsupportedOnly = unsupportedOnly
    }
    func readAccount() async throws -> NativeClaudeAccountSummary? {
        statusCalls += 1
        if holdStatus { await withCheckedContinuation { statusWaiter = $0 } }
        if failStatus { throw NativeClaudeAccountError.timedOut }
        return changedAccount
            ? .init(authMethod: "console", subscriptionType: "team")
            : .init(authMethod: "claude.ai", subscriptionType: "pro")
    }
    func models() async throws -> [NativeClaudeModel] {
        modelCalls += 1
        if held { await withCheckedContinuation { waiter = $0 } }
        if fail { throw NativeClaudeAccountError.timedOut }
        if empty { return [] }
        if unsupportedOnly { return [.init(id: "claude-fable-5-1", displayName: "Fable 5.1")] }
        return [.init(id: "opus", displayName: "Opus", reasoningEfforts: ["low", "max"].map { .init(effort: $0, description: "") }),
                .init(id: "opus[1m]", displayName: "Opus (1M context)", reasoningEfforts: ["high", "xhigh"].map { .init(effort: $0, description: "") }),
                .init(id: "claude-opus-4-7[1m]", displayName: "Opus 4.7 (1M context)"),
                .init(id: "claude-fable-5-1", displayName: "Fable 5.1"),
                .init(id: "default", displayName: "Default", resolvedModel: "claude-fable-5-1"),
                .init(id: "future-alias", displayName: "Future")]
    }
    func failRefresh() { fail = true }
    func failStatusCheck() { failStatus = true }
    func changeAccount() { changedAccount = true }
    func allowRefresh() { fail = false }
    func release() { held = false; waiter?.resume(); waiter = nil }
    func releaseStatus() { holdStatus = false; statusWaiter?.resume(); statusWaiter = nil }
    func generateText(_ request: NativeRuntimeGenerateRequest,
                      onEvent: @escaping @Sendable (NativeRuntimeEvent) async throws -> Void) async throws {
        textStarted = true
        textCalls += 1
        await withCheckedContinuation { textWaiter = $0 }
        try await onEvent(.accepted)
        try await onEvent(.completed(text: "Fixture", finishReason: "stop", usage: nil))
    }
    func reserveText(_ request: NativeRuntimeGenerateRequest) async throws -> NativeClaudePreparedTextReservation {
        NativeClaudePreparedTextReservation(run: { [self] onEvent in
            try await self.generateText(request, onEvent: onEvent)
        }, cleanup: { [self] _ in
            await self.releaseText()
            return .settled
        }, acknowledge: { true })
    }
    func releaseText() { textWaiter?.resume(); textWaiter = nil }
    func login(subscription: Bool, onChallenge: @escaping @Sendable (NativeClaudeLoginChallenge) async -> Void) async throws {
        XCTFail("Catalog must not initiate login")
    }
    func disconnect() async -> Bool { releaseStatus(); release(); releaseText(); return true }
    func disconnectState() async -> NativeRuntimeCleanupState { releaseStatus(); release(); releaseText(); return .settled }
}
