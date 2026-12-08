import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// Production composition with an inert account boundary. No CLI, credentials or network.
@MainActor
final class NativeCodexPreparedLibraryIntegrationTests: XCTestCase {
    func testPersistedChatEffortsReachPreparedAccountWithoutRetargetingActiveTurn() async throws {
        let gate = CodexLibraryGate(), account = CodexLibraryAccount()
        let fixture = try await makeFixture(account, nativeGate: gate)
        addTeardownBlock { await gate.release(); await fixture.store.disconnect() }
        try await eventually { fixture.store.hasLoadedModels && !fixture.store.loadingModels }
        try fixture.selection.initializeLibrary(fixture.library)
        let b = try await fixture.library.createThread(initializeSelection:
            fixture.selection.prepareNewChat(ownerID: fixture.owner))
        let aKey = NativeChatModelSelectionKey(ownerID: fixture.owner, threadID: fixture.thread.id)
        let bKey = NativeChatModelSelectionKey(ownerID: fixture.owner, threadID: b.id)
        let options = await account.models()
        try fixture.selection.updateCatalog(options.map {
            .init(id: $0.id, displayName: $0.displayName, reasoningEfforts: $0.reasoningEfforts)
        }, for: .codex)
        try fixture.selection.setReasoningEffort("high", for: aKey)
        try fixture.selection.setReasoningEffort("low", for: bKey)
        fixture.pane.draft = "Synthetic chat A"
        XCTAssertTrue(fixture.pane.send())
        try await eventually { await gate.entered }
        try fixture.selection.setReasoningEffort(nil, for: aKey)
        var captured = await account.capturedEfforts
        XCTAssertEqual(captured, ["high"], "Editing the saved choice cannot retarget an active request")
        XCTAssertEqual(fixture.selection.reasoningEffort(for: bKey), "low")
        await gate.release()
        try await eventually { fixture.pane.state == .idle && fixture.library.canStartRun(threadID: fixture.thread.id) }
        let originalA = try XCTUnwrap(fixture.library.thread(id: fixture.thread.id))

        fixture.pane.select(threadID: b.id)
        fixture.pane.draft = "Synthetic chat B"
        try await eventually { fixture.pane.canSend }
        XCTAssertTrue(fixture.pane.send())
        try await eventually { fixture.pane.state == .idle && fixture.library.canStartRun(threadID: b.id) }
        XCTAssertEqual(fixture.library.thread(id: fixture.thread.id), originalA)
        let originalB = try XCTUnwrap(fixture.library.thread(id: b.id))
        fixture.pane.select(threadID: fixture.thread.id)
        fixture.pane.draft = "Synthetic chat A with provider default"
        try await eventually { fixture.pane.canSend }
        XCTAssertTrue(fixture.pane.send())
        try await eventually { fixture.pane.state == .idle && fixture.library.canStartRun(threadID: fixture.thread.id) }
        captured = await account.capturedEfforts
        XCTAssertEqual(captured, ["high", "low", nil])
        XCTAssertEqual(fixture.library.thread(id: b.id), originalB)
        let models = await account.capturedModels
        XCTAssertEqual(models, ["prepared", "prepared", "prepared"])
        let durable = try await fixture.storage.load(ownerID: fixture.owner)
        XCTAssertEqual(durable.threads.flatMap(\.executions).count, 3)
        XCTAssertTrue(durable.threads.allSatisfy { $0.toolHistory?.records.isEmpty != false })
        XCTAssertFalse(durable.threads.flatMap(\.executions).contains { $0.status == .running })

        // Cached chooser metadata must not override the account's fresh admission check.
        try fixture.selection.setReasoningEffort("high", for: bKey)
        await account.removeHighEffort()
        fixture.pane.select(threadID: b.id)
        fixture.pane.draft = "Synthetic stale effort"
        try await eventually { fixture.pane.canSend }
        XCTAssertTrue(fixture.pane.send())
        try await eventually { fixture.pane.state == .failed && fixture.library.canStartRun(threadID: b.id) }
        captured = await account.capturedEfforts
        XCTAssertEqual(captured, ["high", "low", nil], "Stale effort must fail before account generation")
        XCTAssertEqual(fixture.selection.reasoningEffort(for: bKey), "high", "Do not silently substitute a default")
        await fixture.store.disconnect()
    }

    func testPaneCreatedBeforeModelBindingUsesPreparedCodexAndPersistsJoinedAnswer() async throws {
        let gate = CodexLibraryGate(), original = CodexLibraryAccount()
        let fixture = try await makeFixture(original, nativeGate: gate)
        addTeardownBlock { await gate.release() }
        fixture.pane.draft = "Question"
        XCTAssertTrue(fixture.pane.send(), fixture.pane.errorMessage ?? "send rejected")
        try await eventually { await gate.entered && fixture.pane.streamingResponse == "partial 🧪\n" }
        XCTAssertEqual(fixture.library.thread(id: fixture.thread.id)?.executions.map(\.status), [.running])
        XCTAssertFalse(fixture.library.canStartRun(threadID: fixture.thread.id))
        let before = await original.calls
        XCTAssertEqual(before.prepared, 1)
        XCTAssertEqual(before.legacy, 0)
        await gate.release()
        try await eventually { fixture.pane.state == .idle && fixture.library.canStartRun(threadID: fixture.thread.id) }
        XCTAssertEqual(fixture.library.thread(id: fixture.thread.id)?.messages.map(\.content), ["Question", "partial 🧪\n"])
        XCTAssertEqual(fixture.library.thread(id: fixture.thread.id)?.executions.map(\.status), [.complete])
        XCTAssertTrue(fixture.store.isConnected)
        fixture.pane.draft = "Next"
        XCTAssertTrue(fixture.pane.send(), fixture.pane.errorMessage ?? "healthy account unavailable")
        try await eventually { fixture.pane.state == .idle && fixture.library.canStartRun(threadID: fixture.thread.id) }
        let after = await original.calls
        XCTAssertEqual(after.prepared, 2)
        XCTAssertEqual(after.legacy, 0)
        XCTAssertEqual(after.disconnects, 0, "Normal completion must keep the healthy account")
        await fixture.store.disconnect()
    }

    func testStopPersistsExactPartialAndKeepsAdmissionBlockedUntilOriginalNativeJoin() async throws {
        let gate = CodexLibraryGate(), original = CodexLibraryAccount()
        let fixture = try await makeFixture(original, nativeGate: gate)
        addTeardownBlock { await gate.release() }
        fixture.pane.draft = "Stop this"
        XCTAssertTrue(fixture.pane.send())
        try await eventually { await gate.entered && fixture.pane.streamingResponse == "partial 🧪\n" }
        fixture.pane.cancel()
        try await eventually {
            let calls = await original.calls
            return fixture.pane.state == .idle && calls.disconnects > 0
        }
        XCTAssertEqual(fixture.library.thread(id: fixture.thread.id)?.executions.map(\.status), [.cancelled])
        XCTAssertEqual(fixture.library.thread(id: fixture.thread.id)?.responseStates.last?.content, "partial 🧪\n")
        let durable = try await fixture.storage.load(ownerID: fixture.owner)
        XCTAssertEqual(durable.threads.first(where: { $0.id == fixture.thread.id })?.responseStates.last?.content, "partial 🧪\n")
        XCTAssertFalse(fixture.library.canStartRun(threadID: fixture.thread.id))
        let pending = await fixture.library.drain(threadID: fixture.thread.id)
        XCTAssertFalse(pending)
        XCTAssertNotNil(fixture.pane.runtimeCleanupMessage)
        await gate.release()
        try await eventually { await fixture.library.drain(threadID: fixture.thread.id) && fixture.store.isConnected }
        XCTAssertEqual(fixture.library.thread(id: fixture.thread.id)?.executions.last?.status, .cancelled)
        XCTAssertEqual(fixture.library.thread(id: fixture.thread.id)?.responseStates.last?.content, "partial 🧪\n")
        let beforeSuccessor = await fixture.successor.calls
        XCTAssertEqual(beforeSuccessor.prepared, 0)
        let calls = await original.calls
        XCTAssertEqual(calls.prepared, 1, "Cleanup cannot replay the turn")
        XCTAssertEqual(calls.legacy, 0)
        fixture.pane.draft = "After Stop"
        XCTAssertTrue(fixture.pane.send(), fixture.pane.errorMessage ?? "reconnected account unavailable")
        try await eventually { fixture.pane.state == .idle && fixture.library.canStartRun(threadID: fixture.thread.id) }
        let successorCalls = await fixture.successor.calls
        XCTAssertEqual(successorCalls.prepared, 1)
        XCTAssertEqual(successorCalls.disconnects, 0)
        await fixture.store.disconnect()
    }

    func testSelectingAnotherThreadRetainsOriginalPartialAndDoesNotWriteIntoNewThread() async throws {
        let gate = CodexLibraryGate(), original = CodexLibraryAccount()
        let fixture = try await makeFixture(original, nativeGate: gate)
        addTeardownBlock { await gate.release() }
        let next = try await fixture.library.createThread()
        fixture.pane.draft = "Original question"
        XCTAssertTrue(fixture.pane.send())
        try await eventually { await gate.entered && fixture.pane.streamingResponse == "partial 🧪\n" }
        fixture.pane.select(threadID: next.id)
        XCTAssertEqual(fixture.pane.selectedThreadID, next.id)
        try await eventually { fixture.library.thread(id: fixture.thread.id)?.executions.last?.status == .cancelled }
        XCTAssertEqual(fixture.library.thread(id: fixture.thread.id)?.responseStates.last?.content, "partial 🧪\n")
        XCTAssertTrue(fixture.library.thread(id: next.id)?.messages.isEmpty == true)
        let pending = await fixture.library.drain(threadID: fixture.thread.id)
        XCTAssertFalse(pending)
        await gate.release()
        try await eventually { await fixture.library.drain(threadID: fixture.thread.id) && fixture.store.isConnected }
        XCTAssertTrue(fixture.library.thread(id: next.id)?.messages.isEmpty == true)
        XCTAssertEqual(fixture.library.thread(id: fixture.thread.id)?.executions.last?.status, .cancelled)
        XCTAssertEqual(fixture.library.thread(id: fixture.thread.id)?.responseStates.last?.content, "partial 🧪\n")
        let successorCalls = await fixture.successor.calls
        XCTAssertEqual(successorCalls.prepared, 0)
        await fixture.store.disconnect()
    }

    func testDeleteRefusesPendingOriginalReceiptThenDeletesWithoutReplaying() async throws {
        let gate = CodexLibraryGate(), original = CodexLibraryAccount()
        let fixture = try await makeFixture(original, nativeGate: gate)
        addTeardownBlock { await gate.release() }
        fixture.pane.draft = "Delete this turn"
        XCTAssertTrue(fixture.pane.send())
        try await eventually { await gate.entered && fixture.pane.streamingResponse == "partial 🧪\n" }
        let confirmation = try XCTUnwrap(fixture.library.makeDeleteConfirmation(threadID: fixture.thread.id))
        do {
            try await fixture.library.delete(confirmation)
            XCTFail("Delete must retain a thread with pending native cleanup")
        } catch {
            XCTAssertEqual(error as? NativeChatLibraryServiceError, .runtimeCleanupPending)
        }
        XCTAssertNotNil(fixture.library.thread(id: fixture.thread.id))
        XCTAssertEqual(fixture.library.thread(id: fixture.thread.id)?.responseStates.last?.content, "partial 🧪\n")
        await gate.release()
        try await eventually { await fixture.library.drain(threadID: fixture.thread.id) }
        let retry = try XCTUnwrap(fixture.library.makeDeleteConfirmation(threadID: fixture.thread.id))
        try await fixture.library.delete(retry)
        XCTAssertNil(fixture.library.thread(id: fixture.thread.id))
        let durable = try await fixture.storage.load(ownerID: fixture.owner)
        XCTAssertFalse(durable.threads.contains(where: { $0.id == fixture.thread.id }))
        let calls = await original.calls
        XCTAssertEqual(calls.prepared, 1)
        XCTAssertEqual(calls.legacy, 0)
        await fixture.store.disconnect()
    }

    func testWorkspaceConfirmedDeleteWaitsForOriginalNativeReceiptAndClearsProgress() async throws {
        let gate = CodexLibraryGate(), original = CodexLibraryAccount()
        let fixture = try await makeFixture(original, nativeGate: gate)
        addTeardownBlock { await gate.release() }
        fixture.pane.draft = "Delete after cleanup"
        XCTAssertTrue(fixture.pane.send())
        try await eventually { await gate.entered && fixture.pane.streamingResponse == "partial 🧪\n" }
        fixture.workspace.errorMessage = "An unrelated workspace issue"
        fixture.workspace.requestChatDelete(threadID: fixture.thread.id)
        let confirmation = try XCTUnwrap(fixture.workspace.pendingChatDelete)
        fixture.workspace.confirmChatDelete(confirmation.id)
        XCTAssertNotNil(fixture.workspace.chatDeletionProgress)
        try await eventually {
            fixture.library.thread(id: fixture.thread.id)?.executions.last?.status == .cancelled
        }
        XCTAssertNotNil(fixture.library.thread(id: fixture.thread.id))
        XCTAssertNotNil(fixture.workspace.chatDeletionProgress)
        XCTAssertNil(fixture.library.makeDeleteConfirmation(threadID: fixture.thread.id))
        XCTAssertEqual(fixture.library.thread(id: fixture.thread.id)?.responseStates.last?.content, "partial 🧪\n")
        await gate.release()
        try await eventually {
            fixture.library.thread(id: fixture.thread.id) == nil && fixture.workspace.chatDeletionProgress == nil
        }
        XCTAssertNil(fixture.workspace.chatDeletionError)
        XCTAssertEqual(fixture.workspace.errorMessage, "An unrelated workspace issue")
        let durable = try await fixture.storage.load(ownerID: fixture.owner)
        XCTAssertFalse(durable.threads.contains { $0.id == fixture.thread.id })
        let chats = fixture.root.appendingPathComponent("chats-v2", isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: chats.appendingPathComponent(fixture.thread.id.uuidString).path))
        let trash = chats.appendingPathComponent(".trash", isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: trash.path))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: trash.path).isEmpty)
        XCTAssertNil(fixture.library.makeDeleteConfirmation(threadID: fixture.thread.id))
        let calls = await original.calls
        XCTAssertEqual(calls.prepared, 1)
        XCTAssertEqual(calls.legacy, 0)
        await fixture.store.disconnect()
    }

    // MARK: 57B2

    private static let secretText = "SYNTHETIC_SECRET token=fake-token Cookie: fake-cookie Authorization: Bearer fake account@example.invalid"
    private static let secretMarkers = ["SYNTHETIC_SECRET", "fake-token", "fake-cookie", "Bearer fake", "Authorization", "account@example.invalid"]
    private static let general = "Codex could not complete this reply. Any answer received so far is kept. Check the selected model and subscription usage in Models settings, then retry."

    private func failedFixture(_ failure: (any Error & Sendable)?, withoutModel: Bool = false) async throws -> (Fixture, CodexLibraryAccount) {
        let gate = CodexLibraryGate(), account = CodexLibraryAccount()
        await gate.release()
        if let failure { await account.setFailure(failure) }
        let fixture = try await makeFixture(account, nativeGate: gate)
        if withoutModel { await account.removeModel() }
        fixture.pane.draft = "Start the response"
        XCTAssertTrue(fixture.pane.send())
        try await eventually { fixture.pane.state == .failed }
        try await eventually { await fixture.library.drain(threadID: fixture.thread.id) }
        return (fixture, account)
    }

    func testSignedOutFailureShowsSignInAgainInSettingsAndNotConnectedInThePicker() async throws {
        let failure = NativeRuntimeError.runtimeFailure(code: "codex-text-signed-out", message: Self.secretText)
        let (fixture, account) = try await failedFixture(failure)
        try await eventually { if case .failed = fixture.store.state { return true }; return false }
        let status = NativeSubscriptionSettingsSection.connectionStatus(for: fixture.store.state)
        XCTAssertTrue(status.contains("Sign in again"), status)
        XCTAssertFalse(fixture.store.isConnected)
        XCTAssertNil(fixture.store.chatAdmissionID)
        let picker = ChatModelChooserPresentation(provider: .codex, connection: nil, chosen: "prepared", catalog: nil,
            loading: false, error: nil, connected: fixture.store.isConnected, credentialPending: false, credentialFailed: false)
        XCTAssertEqual(picker.status, "Not connected")
        let shown = try XCTUnwrap(fixture.pane.errorMessage)
        XCTAssertTrue(shown.contains("Sign in again in Models settings"), shown)
        for text in [status, shown, String(reflecting: fixture.store.state)] {
            XCTAssertFalse(Self.secretMarkers.contains(where: text.contains))
        }
        let calls = await account.calls
        XCTAssertEqual(calls.prepared, 1, "No automatic resend after an authentication failure")
        let successor = await fixture.successor.calls
        XCTAssertEqual(successor.prepared, 0, "No automatic reconnect or resend on another connection")
    }

    func testChildExitPartialSurvivesReloadAndShowsInterrupted() async throws {
        let (fixture, _) = try await failedFixture(NativeCodexTransportError.childExited)
        let saved = try XCTUnwrap(fixture.library.thread(id: fixture.thread.id))
        let execution = try XCTUnwrap(saved.executions.last), snapshot = try XCTUnwrap(saved.responseStates.last)
        XCTAssertEqual(execution.status, .error)
        XCTAssertEqual(execution.failureCode, .childExit)
        XCTAssertEqual(snapshot.content, "partial 🧪\n")
        let reloaded = try await reload(fixture)
        let restored = try XCTUnwrap(reloaded.thread(id: fixture.thread.id))
        XCTAssertEqual(restored, saved)
        let restoredExecution = try XCTUnwrap(restored.executions.last), restoredSnapshot = try XCTUnwrap(restored.responseStates.last)
        XCTAssertEqual(Data(restoredSnapshot.content.utf8), Data("partial 🧪\n".utf8))
        let presentation = try XCTUnwrap(ChatUnfinishedResponsePresentation(execution: restoredExecution, snapshot: restoredSnapshot, isRetryEligible: true))
        XCTAssertEqual(presentation.title, "Interrupted")
        XCTAssertEqual(presentation.content, "partial 🧪\n")
        XCTAssertTrue(try XCTUnwrap(fixture.pane.errorMessage).contains("[codex-text-process-exit]"))
    }

    /// The Codex half of the saved-receipt column.
    func testSecretTableCodexRouteSavedReceiptsForSevenCases() async throws {
        let cases: [(label: String, failure: (any Error & Sendable)?, code: NativeChatExecutionFailureCode, title: String?, message: String?)] = [
            ("signed out", NativeRuntimeError.runtimeFailure(code: "codex-text-signed-out", message: Self.secretText), .providerFailure, "Failed", nil),
            ("usage limit", NativeRuntimeError.runtimeFailure(code: "codex-text-usage-limit", message: Self.secretText), .providerFailure, "Failed", nil),
            // The store rechecks the live catalog before each turn; a withdrawn model never reaches the child.
            ("unknown model", nil, .providerFailure, nil, "This Codex model is no longer available. Choose a model from the current subscription catalog."),
            ("unclassified failure", NativeCodexTransportError.remoteFailure, .providerFailure, "Failed", Self.general),
            ("child exit", NativeCodexTransportError.childExited, .childExit, "Interrupted", nil),
            ("dropped connection", NativeRuntimeError.runtimeFailure(code: "codex-text-connection-dropped", message: Self.secretText), .childExit, "Interrupted", nil),
            ("malformed event", NativeCodexTransportError.textProtocolRejected(.unknownNotification), .providerFailure, "Failed", nil),
        ]
        for (label, failure, code, title, message) in cases {
            let (fixture, account) = try await failedFixture(failure, withoutModel: failure == nil)
            let saved = try XCTUnwrap(fixture.library.thread(id: fixture.thread.id))
            let execution = try XCTUnwrap(saved.executions.last)
            XCTAssertEqual(execution.status, .error, label)
            XCTAssertEqual(execution.failureCode, code, label)
            if let title {
                let snapshot = try XCTUnwrap(saved.responseStates.last, label)
                XCTAssertEqual(snapshot.content, "partial 🧪\n", "The partial answer is kept: " + label)
                XCTAssertEqual(ChatUnfinishedResponsePresentation(execution: execution, snapshot: snapshot, isRetryEligible: true)?.title, title, label)
            }
            // The failure stays visible in the chat and is saved.
            let shown = try XCTUnwrap(fixture.pane.errorMessage, label)
            if let message { XCTAssertEqual(shown, message, label) }
            let document = try await fixture.storage.load(ownerID: fixture.owner)
            let reloaded = try await reload(fixture)
            XCTAssertEqual(reloaded.thread(id: fixture.thread.id), saved, "The saved failure survives a reload: " + label)
            let receipt = String(reflecting: saved) + String(reflecting: document) + String(reflecting: reloaded.thread(id: fixture.thread.id))
            XCTAssertFalse(Self.secretMarkers.contains(where: receipt.contains), "saved receipt: " + label)
            XCTAssertFalse(Self.secretMarkers.contains(where: shown.contains), "shown failure: " + label)
            let calls = await account.calls
            XCTAssertEqual(calls.prepared, failure == nil ? 0 : 1, "No automatic resend: " + label)
            print("SECRET-TABLE route=codex case=\"\(label)\" receipt=\(Self.secretMarkers.contains(where: receipt.contains) ? "LEAK" : "clean") shown=\(Self.secretMarkers.contains(where: shown.contains) ? "LEAK" : "clean") saved=\(code.rawValue) title=\(title ?? "no partial")")
            await fixture.store.disconnect()
        }
    }

    private func reload(_ fixture: Fixture) async throws -> NativeChatLibraryService {
        let reloaded = NativeChatLibraryService(ownerID: fixture.owner, profile: fixture.profile, storage: fixture.storage)
        await reloaded.load()
        return reloaded
    }

    private struct Fixture {
        let workspace: WorkspaceStore
        let pane: NativeChatPaneStore
        let library: NativeChatLibraryService
        let profile: CodexLibraryProfile
        let storage: NativeChatFolderThreadStorage
        let root: URL
        let owner: LocalProfileID
        let thread: NativeChatThreadRecord
        let store: NativeCodexSubscriptionStore
        let successor: CodexLibraryAccount
        let selection: NativeChatModelSelectionStore
    }

    private func makeFixture(_ account: CodexLibraryAccount, nativeGate: CodexLibraryGate) async throws -> Fixture {
        // Construct the actual pane/router before model stores are bound, as app startup does.
        let workspace = WorkspaceStore(makeChatRuntime: { CodexLibraryUnusedLocal() })
        let paneID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        let pane = try XCTUnwrap(workspace.chatStore(for: paneID))
        await account.setGate(nativeGate)
        let successor = CodexLibraryAccount(), factory = CodexLibraryFactory([account, successor])
        let store = NativeCodexSubscriptionStore(factory: { await factory.make() }, openBrowser: { _ in
            XCTFail("Integration fixture must never open sign-in"); return false
        })
        store.reconnectSavedAccount()
        try await eventually { store.isConnected }
        let suite = "FusionCodexLibrary-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let local = NativeModelConnectionStore(preferences: UserDefaultsNativeModelPreferences(defaults: defaults), vault: CodexLibraryVault())
        await local.load()
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        selection.load(local: local)
        try selection.selectProvider(.codex)
        try selection.updateCatalog([.init(id: "prepared", displayName: "Prepared")], for: .codex)
        workspace.bindChatModels(selection, local: local, codex: store, claude: NativeClaudeSubscriptionStore())
        let owner = LocalProfileID()
        let history = try ProjectDirectoryFixture()
        addTeardownBlock { try? history.remove() }
        let profile = CodexLibraryProfile(owner)
        let storage = NativeChatFolderThreadStorage(rootURL: history.root, owner: owner)
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let thread = try await library.createThread()
        workspace.bindChatLibrary(library)
        XCTAssertTrue(workspace.chatStore(for: paneID) === pane)
        XCTAssertEqual(pane.selectedThreadID, thread.id)
        pane.draft = "Wait for folder hydration"
        try await eventually { pane.canSend }
        pane.draft = ""
        return Fixture(workspace: workspace, pane: pane, library: library, profile: profile, storage: storage, root: history.root, owner: owner, thread: thread, store: store, successor: successor, selection: selection)
    }

    private func eventually(file: StaticString = #filePath, line: UInt = #line, _ condition: @escaping @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await condition()) {
            guard ContinuousClock.now < deadline else {
                XCTFail("Integration condition did not become true", file: file, line: line)
                throw NativeRuntimeError.timedOut
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private struct CodexLibraryUnusedLocal: NativeChatRuntime {
    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        XCTFail("Subscription must not fall back to local inference")
        return AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.unsafeCapabilities) }
    }
    func cancel(requestID: String) async { XCTFail("Subscription cleanup must not cancel local inference") }
}

private actor CodexLibraryGate {
    private(set) var entered = false
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func hold() async {
        entered = true
        guard !released else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        released = true
        let current = waiters; waiters = []
        current.forEach { $0.resume() }
    }
}

private actor CodexLibraryFactory {
    private let accounts: [CodexLibraryAccount]
    private var index = 0
    init(_ accounts: [CodexLibraryAccount]) { self.accounts = accounts }
    func make() -> any NativeCodexAccountConnecting {
        let result = accounts[min(index, accounts.count - 1)]
        index += 1
        return result
    }
}

private actor CodexLibraryAccount: NativeCodexAccountConnecting {
    nonisolated let supportsWorkspaceReads = false
    struct Calls: Sendable { var prepared = 0; var legacy = 0; var disconnects = 0 }
    private(set) var calls = Calls()
    private(set) var capturedEfforts: [String?] = []
    private(set) var capturedModels: [String] = []
    private var highEffortAvailable = true
    private var modelAvailable = true
    private var failure: (any Error & Sendable)?
    func setFailure(_ failure: any Error & Sendable) { self.failure = failure }
    func removeModel() { modelAvailable = false }
    private let accountEvents = AsyncStream<NativeCodexAccountEvent>.makeStream()
    private var gate: CodexLibraryGate?
    private var state: NativeRuntimeCleanupState = .pending
    private var nativeID: UUID?
    private var nativeTask: Task<Void, Never>?
    private var nativeContinuation: AsyncThrowingStream<NativeCodexTextEvent, Error>.Continuation?
    private var nativeJoined = true
    private var disconnecting = false
    func setGate(_ gate: CodexLibraryGate) { self.gate = gate }
    func prepare() async throws {}
    func events() async -> AsyncStream<NativeCodexAccountEvent> { accountEvents.stream }
    func readAccount() async throws -> NativeCodexAccountSummary? { .init(plan: "plus") }
    func login() async throws -> NativeCodexLoginChallenge { throw NativeCodexTransportError.cancelled }
    func cancelLogin(id: String) async {}
    func models() -> [NativeCodexModel] {
        [.init(id: modelAvailable ? "prepared" : "successor-only", displayName: "Prepared", model: "prepared", reasoningEfforts:
            (highEffortAvailable ? ["low", "high"] : ["low"]).map { .init(effort: $0, description: "Synthetic") })]
    }
    func removeHighEffort() { highEffortAvailable = false }
    func textEvents(model: String, reasoningEffort: String? = nil, transcript: String, timeout: Duration) async throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        calls.legacy += 1
        throw NativeCodexTransportError.capabilityNotAdmitted
    }
    func workspaceReadEvents(model: String, reasoningEffort: String? = nil, transcript: String, binding: NativeSubscriptionRunBinding, timeout: Duration) async throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        throw NativeCodexTransportError.capabilityNotAdmitted
    }
    func preparedTextEvents(model: String, reasoningEffort: String? = nil, transcript: String, timeout: Duration, admission: NativeCodexPreparedNativeAdmission) async throws -> NativeCodexPreparedAccountRun {
        try admission.check()
        calls.prepared += 1
        capturedModels.append(model)
        capturedEfforts.append(reasoningEffort)
        let pair = AsyncThrowingStream<NativeCodexTextEvent, Error>.makeStream()
        pair.continuation.yield(.accepted)
        pair.continuation.yield(.delta("partial 🧪\n"))
        let id = UUID()
        nativeID = id; nativeJoined = false
        let producer = Task { [gate, failure] in
            await gate?.hold()
            guard !Task.isCancelled else { return }
            if let failure { pair.continuation.finish(throwing: failure); return }
            pair.continuation.yield(.completed("partial 🧪\n"))
            pair.continuation.finish()
        }
        nativeTask = producer; nativeContinuation = pair.continuation
        admission.install(.operation) {
            producer.cancel()
            pair.continuation.finish(throwing: NativeRuntimeError.cancelled)
        }
        Task.detached { [self, producer] in
            await producer.value
            await didJoin(id)
        }
        return .init(events: pair.stream, waitForSettlement: { [self, producer] in
            await producer.value
            await didJoin(id)
            return .settled
        })
    }
    var cleanupState: NativeRuntimeCleanupState { get async { state } }
    func disconnect() async -> Bool { await disconnectState() == .settled }
    func disconnectState() async -> NativeRuntimeCleanupState {
        calls.disconnects += 1
        disconnecting = true
        nativeTask?.cancel()
        nativeContinuation?.finish(throwing: NativeRuntimeError.cancelled)
        state = nativeJoined ? .settled : .pending
        accountEvents.continuation.finish()
        return state
    }
    private func didJoin(_ id: UUID) {
        guard nativeID == id else { return }
        nativeJoined = true
        nativeTask = nil; nativeContinuation = nil
        if disconnecting { state = .settled }
    }
    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState { state }
}

private actor CodexLibraryProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    private var sequence: UInt64 = 0
    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }
}

private struct CodexLibraryVault: NativeModelCredentialVault {
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { nil }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {
        XCTFail("Fixture must not write credentials")
    }
}
