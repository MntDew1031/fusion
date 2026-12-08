import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeCodexWorkspaceStoreTests: XCTestCase {
    func testWorkspaceConfigurationDefaultsClosedAndAdmitsExplicitSubscriptionReads() {
        let codex = NativeLocalModelProvider(kind: .codex, providerId: "codex", modelId: "choice", baseUrl: "")
        let claude = NativeLocalModelProvider(kind: .claude, providerId: "claude", modelId: "choice", baseUrl: "")
        XCTAssertFalse(NativeModelConfiguration(provider: codex).admitsWorkspaceBinding)
        XCTAssertTrue(NativeModelConfiguration(provider: codex, supportsSubscriptionWorkspaceReads: true).admitsWorkspaceBinding)
        XCTAssertTrue(NativeModelConfiguration(provider: claude, supportsSubscriptionWorkspaceReads: true).admitsWorkspaceBinding)
        XCTAssertTrue(NativeModelConfiguration(provider: .developerDefault).admitsWorkspaceBinding)
        XCTAssertFalse(NativeModelConfiguration(provider: codex, supportsSubscriptionWorkspaceReads: true,
            supportsSubscriptionWorkspaceMutations: true).supportsSubscriptionWorkspaceCommands)
        XCTAssertTrue(NativeModelConfiguration(provider: codex, supportsSubscriptionWorkspaceReads: true,
            supportsSubscriptionWorkspaceMutations: true,
            supportsSubscriptionWorkspaceCommands: true).supportsSubscriptionWorkspaceCommands)
        XCTAssertFalse(NativeModelConfiguration(provider: claude, supportsSubscriptionWorkspaceReads: true,
            supportsSubscriptionWorkspaceMutations: true).supportsSubscriptionWorkspaceCommands)
        XCTAssertTrue(NativeModelConfiguration(provider: claude, supportsSubscriptionWorkspaceReads: true,
            supportsSubscriptionWorkspaceMutations: true,
            supportsSubscriptionWorkspaceCommands: true).supportsSubscriptionWorkspaceCommands)
    }

    func testPaneCapturesAdmittedProjectForSendDurableSendAndRetry() async throws {
        for durable in [false, true] {
            let client = WorkspaceAccountFixture(), store = try await connected(client)
            let owner = LocalProfileID(), profile = WorkspacePaneProfile(owner)
            let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage())
            await library.load()
            let project = try XCTUnwrap(NativeChatProjectReference.forFolder(URL(fileURLWithPath: "/private/tmp/admitted-project"), displayName: "Admitted project"))
            let thread = try await library.createThread(project: project)
            let provider = NativeLocalModelProvider(kind: .codex, providerId: "codex", modelId: "selected-choice", baseUrl: "")
            var captured: [NativeWorkspaceRunBinding] = []
            let pane = NativeChatPaneStore(paneID: UUID(), runtime: store.makeChatRuntime(), provider: provider,
                configuration: { NativeModelConfiguration(provider: provider, subscriptionConnectionID: store.chatAdmissionID,
                    supportsSubscriptionWorkspaceReads: store.workspaceReadsAvailable) },
                workspaceBinding: { let binding = try self.workspace(); captured.append(binding); return binding },
                library: durable ? library : nil)
            if durable { pane.select(threadID: thread.id) }
            pane.draft = "Read value.txt"
            XCTAssertTrue(pane.send())
            try await wait { !pane.isRunning }
            XCTAssertNil(pane.errorMessage)
            XCTAssertEqual(captured.count, 1)
            var snapshot = await client.snapshot()
            XCTAssertTrue(snapshot.binding?.workspace.publicationFence === captured.first?.publicationFence)
            XCTAssertTrue(snapshot.textModels.isEmpty)
            if durable {
                try await wait { pane.canRetryLastResponse }
                XCTAssertNil(library.runtimeCleanupState(threadID: thread.id))
                XCTAssertTrue(library.canStartRun(threadID: thread.id))
                let confirmation = try XCTUnwrap(pane.makeRetryConfirmation())
                XCTAssertTrue(pane.confirmBranch(confirmation))
                try await wait { captured.count == 2 && !pane.isRunning }
                let branchID = try XCTUnwrap(pane.selectedThreadID)
                XCTAssertNotEqual(branchID, thread.id)
                try await wait { library.canStartRun(threadID: branchID) }
                XCTAssertNil(library.runtimeCleanupState(threadID: branchID))
                XCTAssertNil(pane.errorMessage)
                XCTAssertEqual(captured.count, 2)
                snapshot = await client.snapshot()
                XCTAssertTrue(snapshot.binding?.workspace.publicationFence === captured.last?.publicationFence)
            }
            XCTAssertEqual(snapshot.workspaceModels.count, durable ? 2 : 1)
            await store.disconnect()
        }
    }

    func testAdmittedProviderWithoutProjectStillUsesTextPath() async throws {
        let client = WorkspaceAccountFixture(), store = try await connected(client)
        let provider = NativeLocalModelProvider(kind: .codex, providerId: "codex", modelId: "selected-choice", baseUrl: "")
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: store.makeChatRuntime(), provider: provider,
            configuration: { NativeModelConfiguration(provider: provider, subscriptionConnectionID: store.chatAdmissionID,
                supportsSubscriptionWorkspaceReads: store.workspaceReadsAvailable) }, workspaceBinding: { nil })
        pane.draft = "Hello"
        XCTAssertTrue(pane.send())
        try await wait { !pane.isRunning }
        XCTAssertNil(pane.errorMessage)
        let snapshot = await client.snapshot()
        XCTAssertEqual(snapshot.textModels, ["current-wire-model"])
        XCTAssertTrue(snapshot.workspaceModels.isEmpty)
        await store.disconnect()
    }

    func testAdmittedWorkspaceUsesCurrentCatalogModelAndOriginalAuthority() async throws {
        let client = WorkspaceAccountFixture()
        let store = try await connected(client)
        XCTAssertTrue(store.workspaceReadsAvailable)
        let request = try request(store), binding = try binding(request)
        var events: [NativeRuntimeEvent] = []
        for try await event in store.makeChatRuntime().events(for: request, toolHandler: nil, subscriptionBinding: binding) { events.append(event) }
        XCTAssertEqual(events, [.accepted, .delta("Workspace reply"), .completed(text: "Workspace reply", finishReason: "stop", usage: nil)])
        let snapshot = await client.snapshot()
        XCTAssertEqual(snapshot.workspaceModels, ["current-wire-model"])
        XCTAssertTrue(snapshot.textModels.isEmpty)
        let received = try XCTUnwrap(snapshot.binding)
        XCTAssertEqual(received.requestID, request.requestID)
        XCTAssertEqual(received.subscriptionConnectionID, binding.subscriptionConnectionID)
        XCTAssertEqual(received.workspace.configuration, binding.workspace.configuration)
        XCTAssertTrue(received.workspace.publicationFence === binding.workspace.publicationFence)
        XCTAssertEqual(snapshot.handlerOutput, "original native handler")
        let currentAfterCompletion = await received.isCurrent()
        XCTAssertFalse(currentAfterCompletion) // No further tools may run.
        XCTAssertTrue(binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId))
        await store.disconnect()
        XCTAssertFalse(binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId))
    }

    func testAccountChangeRevokesQueuedSuccessfulWorkspacePublication() async throws {
        let client = WorkspaceAccountFixture(), store = try await connected(client)
        let request = try request(store), binding = try binding(request)
        let stream = store.makeChatRuntime().events(for: request, toolHandler: nil, subscriptionBinding: binding)
        // Leave all output buffered while the actual store producer finishes.
        try await wait {
            let snapshot = await client.snapshot()
            return !snapshot.workspaceModels.isEmpty && store.activeChatRequestID == nil
        }
        XCTAssertTrue(binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId))
        await client.accountChanged()
        try await wait {
            !binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId)
        }
        await store.disconnect()
        withExtendedLifetime(stream) {}
    }

    func testUnsupportedClientRejectsExplicitBindingButKeepsTextChat() async throws {
        let client = WorkspaceAccountFixture(supports: false)
        let store = try await connected(client)
        XCTAssertFalse(store.workspaceReadsAvailable)
        let request = try request(store), binding = try binding(request)
        do {
            for try await _ in store.makeChatRuntime().events(for: request, toolHandler: nil, subscriptionBinding: binding) {}
            XCTFail("Unsupported client admitted workspace")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .unsafeCapabilities) }
        for try await _ in store.makeChatRuntime().events(for: try self.request(store)) {}
        let snapshot = await client.snapshot()
        XCTAssertTrue(snapshot.workspaceModels.isEmpty)
        XCTAssertEqual(snapshot.textModels, ["current-wire-model"])
        await store.disconnect()
    }

    func testMismatchedOrRevokedBindingNeverReachesClient() async throws {
        for defect in ["request", "account", "revoked", "stale"] {
            let client = WorkspaceAccountFixture(), store = try await connected(client)
            try await wait { store.hasLoadedModels && !store.loadingModels }
            let initial = await client.snapshot()
            XCTAssertEqual(initial.catalogCalls, 1, "Connect must complete exactly one automatic catalog discovery")
            XCTAssertTrue(initial.workspaceModels.isEmpty); XCTAssertTrue(initial.textModels.isEmpty)
            XCTAssertNil(initial.handlerOutput)
            let request = try request(store), workspace = try workspace()
            if defect == "revoked" { workspace.publicationFence.revoke() }
            let binding = NativeSubscriptionRunBinding(requestID: defect == "request" ? "different" : request.requestID,
                subscriptionConnectionID: defect == "account" ? "different" : request.subscriptionConnectionID!,
                workspace: workspace, isCurrent: { defect != "stale" })
            do {
                for try await _ in store.makeChatRuntime().events(for: request, toolHandler: nil, subscriptionBinding: binding) {}
                XCTFail("Invalid binding accepted: \(defect)")
            } catch {}
            let snapshot = await client.snapshot()
            XCTAssertTrue(snapshot.workspaceModels.isEmpty); XCTAssertTrue(snapshot.textModels.isEmpty)
            XCTAssertEqual(snapshot.catalogCalls, initial.catalogCalls, "Invalid binding must not query models: \(defect)")
            XCTAssertNil(snapshot.handlerOutput)
            await store.disconnect()
        }
    }

    func testCurrentnessIsRecheckedAfterHeldCatalogAndNoModelIsSubstituted() async throws {
        for defect in ["stale", "model"] {
            let gate = WorkspaceFixtureGate(), current = WorkspaceBindingCurrentness()
            let client = WorkspaceAccountFixture(catalogGate: gate, missingModel: defect == "model")
            let store = try await connected(client)
            let initial = await client.snapshot()
            XCTAssertEqual(initial.catalogCalls, 1)
            XCTAssertEqual(store.models.map(\.id), ["selected-choice"])
            let request = try request(store), binding = try binding(request, isCurrent: { await current.value })
            let run = Task {
                for try await _ in store.makeChatRuntime().events(for: request, toolHandler: nil, subscriptionBinding: binding) {}
            }
            try await wait { await gate.entered }
            XCTAssertEqual(store.activeChatRequestID, request.requestID)
            let held = await client.snapshot()
            XCTAssertEqual(held.catalogCalls, 2)
            if defect == "stale" { await current.invalidate() }
            await gate.release()
            do { try await run.value; XCTFail("Changed admission accepted") }
            catch {
                let expected: NativeRuntimeError = defect == "stale" ? .cancelled :
                    .runtimeFailure(code: "codex-text-model-unavailable", message: "")
                XCTAssertEqual(error as? NativeRuntimeError, expected)
            }
            let snapshot = await client.snapshot()
            XCTAssertTrue(snapshot.workspaceModels.isEmpty); XCTAssertTrue(snapshot.textModels.isEmpty)
            XCTAssertEqual(snapshot.catalogCalls, 2)
            XCTAssertNil(snapshot.handlerOutput)
            if defect == "model" { XCTAssertEqual(store.models.map(\.id), ["different-choice"]) }
            await store.disconnect()
        }
    }

    func testHiddenCodexModelIsNeitherOfferedNorAdmitted() async throws {
        let client = WorkspaceAccountFixture(hiddenModel: true)
        let store = try await connected(client)
        XCTAssertEqual(store.models.map(\.id), ["selected-choice"])
        let retired = try NativeRuntimeGenerateRequest(requestID: UUID().uuidString, prompt: "Hello",
            provider: .init(kind: .codex, providerId: "codex", modelId: "retired-hidden", baseUrl: ""),
            subscriptionConnectionID: store.chatAdmissionID)
        do {
            for try await _ in store.makeChatRuntime().events(for: retired) {}
            XCTFail("Hidden model reached inference")
        } catch {
            XCTAssertEqual(error as? NativeRuntimeError,
                .runtimeFailure(code: "codex-text-model-unavailable", message: ""))
        }
        let beforeVisible = await client.snapshot()
        XCTAssertTrue(beforeVisible.textModels.isEmpty)
        let request = try request(store)
        for try await _ in store.makeChatRuntime().events(for: request) {}
        let snapshot = await client.snapshot()
        XCTAssertEqual(snapshot.textModels, ["current-wire-model"])
        await store.disconnect()
    }

    func testClosedListenerCannotReplaceReportedAuthenticationFailureWithConnectionEnded() async throws {
        let listener = WorkspaceFixtureGate(), cleanup = WorkspaceFixtureGate()
        let client = WorkspaceAccountFixture(heldReply: true, disconnectGate: cleanup)
        let store = NativeCodexSubscriptionStore(factory: { client }, openBrowser: { _ in XCTFail(); return false },
            taskDidReturnBody: { role in if role == .listener { await listener.hold() } })
        store.reconnectSavedAccount()
        try await wait { store.isConnected && store.hasLoadedModels }
        let request = try request(store)
        let run = Task {
            for try await _ in store.makeChatRuntime().events(for: request) {}
        }
        try await wait { await client.isStreaming }
        await client.endAccountEvents()
        try await wait { await listener.entered }
        await client.finishReplySignedOut()
        await listener.release()
        await cleanup.release()
        do { try await run.value; XCTFail("Authentication failure completed") }
        catch {
            XCTAssertEqual(error as? NativeRuntimeError,
                .runtimeFailure(code: NativeCodexChatRuntime.signedOutCode, message: ""))
        }
        try await wait { if case .failed = store.state { return true }; return false }
        XCTAssertEqual(store.state, .failed("Codex reported that you are signed out. Sign in again to use this subscription."))
    }

    func testStopAndAccountChangeRevokeOriginalFenceBeforeDisconnectCompletes() async throws {
        for action in ["stop", "account"] {
            let drainGate = WorkspaceFixtureGate()
            let client = WorkspaceAccountFixture(heldReply: true, disconnectGate: drainGate)
            let store = try await connected(client)
            let request = try request(store), binding = try binding(request)
            let run = Task {
                for try await _ in store.makeChatRuntime().events(for: request, toolHandler: nil, subscriptionBinding: binding) {}
            }
            try await wait { await client.isStreaming }
            let stop: Task<Void, Never>?
            if action == "stop" { stop = Task { await store.cancelChat(requestID: request.requestID) } }
            else { stop = nil; await client.accountChanged() }
            try await wait { await drainGate.entered }
            XCTAssertFalse(binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId))
            XCTAssertFalse(store.workspaceReadsAvailable)
            let snapshot = await client.snapshot()
            let current = await snapshot.binding?.isCurrent()
            XCTAssertEqual(current, false)
            await drainGate.release()
            await stop?.value
            do { try await run.value; XCTFail("Revoked run completed") } catch {}
            await store.disconnect()
        }
    }

    func testQuitFreezeRevokesWorkspaceFenceImmediately() async throws {
        let client = WorkspaceAccountFixture(heldReply: true), store = try await connected(client)
        let request = try request(store), binding = try binding(request)
        let run = Task { for try await _ in store.makeChatRuntime().events(for: request, toolHandler: nil, subscriptionBinding: binding) {} }
        try await wait { await client.isStreaming }
        let preparation = try XCTUnwrap(store.prepareForNativeQuit())
        XCTAssertTrue(preparation.freeze())
        XCTAssertFalse(binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId))
        XCTAssertFalse(store.workspaceReadsAvailable)
        let drained = await preparation.drain()
        XCTAssertTrue(drained)
        do { try await run.value; XCTFail("Quit allowed stale completion") } catch {}
    }

    private func connected(_ client: WorkspaceAccountFixture) async throws -> NativeCodexSubscriptionStore {
        let store = NativeCodexSubscriptionStore(factory: { client }, openBrowser: { _ in XCTFail("No browser expected"); return false })
        store.reconnectSavedAccount()
        try await wait { store.isConnected && store.hasLoadedModels && !store.loadingModels }
        return store
    }
    private func request(_ store: NativeCodexSubscriptionStore) throws -> NativeRuntimeGenerateRequest {
        try .init(requestID: UUID().uuidString, prompt: "Inspect the project", provider: .init(kind: .codex,
            providerId: "codex", modelId: "selected-choice", baseUrl: ""), subscriptionConnectionID: store.chatAdmissionID)
    }
    private func workspace() throws -> NativeWorkspaceRunBinding {
        try .init(configuration: NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: ["readFile"], projectName: "project")) { _, _ in
            .init(success: true, output: "original native handler")
        }
    }
    private func binding(_ request: NativeRuntimeGenerateRequest, isCurrent: @escaping @Sendable () async -> Bool = { true }) throws -> NativeSubscriptionRunBinding {
        try .init(requestID: request.requestID, subscriptionConnectionID: request.subscriptionConnectionID!,
            workspace: workspace(), isCurrent: isCurrent)
    }
    private func wait(_ predicate: () async -> Bool) async throws {
        for _ in 0..<1000 { if await predicate() { return }; try await Task.sleep(for: .milliseconds(2)) }
        XCTFail("Workspace store fixture did not settle")
        throw NativeRuntimeError.timedOut
    }
}

private actor WorkspacePaneProfile: NativeDeviceProfileProviding {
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

private actor WorkspaceBindingCurrentness {
    private(set) var value = true
    func invalidate() { value = false }
}
private actor WorkspaceFixtureGate {
    private(set) var entered = false
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    func hold() async { entered = true; if !released { await withCheckedContinuation { waiter = $0 } } }
    func release() { released = true; waiter?.resume(); waiter = nil }
}
private actor WorkspaceAccountFixture: NativeCodexAccountConnecting {
    nonisolated let supportsWorkspaceReads: Bool
    let catalogGate: WorkspaceFixtureGate?, disconnectGate: WorkspaceFixtureGate?
    let heldReply: Bool, missingModel: Bool, hiddenModel: Bool
    private let pair = AsyncStream<NativeCodexAccountEvent>.makeStream()
    private var reply: AsyncThrowingStream<NativeCodexTextEvent, Error>.Continuation?
    private var workspaceModels: [String] = [], textModels: [String] = []
    private var received: NativeSubscriptionRunBinding?
    private var handlerOutput: String?
    private var catalogCalls = 0
    private var cleanup: NativeRuntimeCleanupState = .pending
    private var disconnectAttempt: Task<NativeRuntimeCleanupState, Never>?
    var isStreaming: Bool { reply != nil }
    init(supports: Bool = true, catalogGate: WorkspaceFixtureGate? = nil, missingModel: Bool = false, hiddenModel: Bool = false,
         heldReply: Bool = false, disconnectGate: WorkspaceFixtureGate? = nil) {
        supportsWorkspaceReads = supports; self.catalogGate = catalogGate; self.missingModel = missingModel
        self.hiddenModel = hiddenModel; self.heldReply = heldReply; self.disconnectGate = disconnectGate
    }
    func prepare() {}
    func events() -> AsyncStream<NativeCodexAccountEvent> { pair.stream }
    func readAccount() -> NativeCodexAccountSummary? { .init(plan: "pro") }
    func login() throws -> NativeCodexLoginChallenge { throw NativeCodexTransportError.invalidRequest }
    func cancelLogin(id: String) {}
    func models() async -> [NativeCodexModel] {
        catalogCalls += 1
        let call = catalogCalls
        // Startup discovery must settle before the held turn revalidation.
        if call == 2 { await catalogGate?.hold() }
        let selected = NativeCodexModel(id: missingModel && call == 2 ? "different-choice" : "selected-choice",
            displayName: "Friendly name", model: "current-wire-model")
        return hiddenModel ? [selected, .init(id: "retired-hidden", displayName: "Retired hidden", isHidden: true)] : [selected]
    }
    func textEvents(model: String, reasoningEffort: String? = nil, transcript: String, timeout: Duration) -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        textModels.append(model); return response()
    }
    func preparedTextEvents(model: String, reasoningEffort: String? = nil, transcript: String, timeout: Duration,
        admission: NativeCodexPreparedNativeAdmission) async throws -> NativeCodexPreparedAccountRun {
        try admission.check()
        guard !heldReply else { throw NativeCodexTransportError.capabilityNotAdmitted }
        textModels.append(model)
        let events = response()
        // This inert fixture constructs all output synchronously and owns no
        // native process. Held native settlement is covered by ownership tests.
        return .init(events: events, waitForSettlement: { .settled })
    }
    func preparedWorkspaceEvents(model: String, reasoningEffort: String? = nil, transcript: String, binding: NativeSubscriptionRunBinding,
        timeout: Duration, admission: NativeCodexPreparedNativeAdmission) async throws -> NativeCodexPreparedAccountRun {
        try admission.check()
        guard !heldReply else { throw NativeCodexTransportError.capabilityNotAdmitted }
        let events = await workspaceReadEvents(model: model, reasoningEffort: reasoningEffort, transcript: transcript, binding: binding, timeout: timeout)
        try admission.check()
        return .init(events: events, waitForSettlement: { .settled })
    }
    func workspaceReadEvents(model: String, reasoningEffort: String? = nil, transcript: String, binding: NativeSubscriptionRunBinding,
                             timeout: Duration) async -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        workspaceModels.append(model); received = binding
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: binding.workspace.configuration.grantId,
            toolName: "readFile", arguments: .init(path: "value.txt"))
        let result = await binding.workspace.handler(call, .unmanaged)
        handlerOutput = result.output
        return response()
    }
    private func response() -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        let output = AsyncThrowingStream<NativeCodexTextEvent, Error>.makeStream(); reply = output.continuation
        output.continuation.yield(.accepted)
        if !heldReply { output.continuation.yield(.delta("Workspace reply")); output.continuation.yield(.completed("Workspace reply")); output.continuation.finish() }
        return output.stream
    }
    func accountChanged() { pair.continuation.yield(.accountChanged) }
    func endAccountEvents() { pair.continuation.finish() }
    func finishReplySignedOut() { reply?.finish(throwing: NativeCodexTransportError.signedOut); reply = nil }
    private func beginDisconnect() -> Task<NativeRuntimeCleanupState, Never> {
        if let disconnectAttempt { return disconnectAttempt }
        cleanup = .pending
        let attempt = Task<NativeRuntimeCleanupState, Never> { [weak self] in
            guard let self else { return .ownershipUnknown }
            return await self.completeDisconnect()
        }
        disconnectAttempt = attempt
        return attempt
    }
    private func completeDisconnect() async -> NativeRuntimeCleanupState {
        await disconnectGate?.hold()
        reply?.finish(throwing: NativeCodexTransportError.cancelled); reply = nil
        cleanup = .settled
        return cleanup
    }
    func disconnect() async -> Bool { await disconnectState() == .settled }
    var cleanupState: NativeRuntimeCleanupState { cleanup }
    func disconnectState() async -> NativeRuntimeCleanupState {
        await beginDisconnect().value
    }
    func observeDisconnectCleanup() -> NativeRuntimeCleanupState {
        _ = beginDisconnect()
        return cleanup
    }
    func snapshot() -> (workspaceModels: [String], textModels: [String], binding: NativeSubscriptionRunBinding?, handlerOutput: String?, catalogCalls: Int) {
        (workspaceModels, textModels, received, handlerOutput, catalogCalls)
    }
}
