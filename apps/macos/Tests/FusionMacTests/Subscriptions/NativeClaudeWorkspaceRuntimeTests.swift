import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeClaudeWorkspaceRuntimeTests: XCTestCase {
    func testCapabilityFallbackCompletesOnceAndNextSendUsesPlainChat() async throws {
        let client = ClaudeWorkspaceRuntimeFixture(fallbackVersion: "2.1.319")
        let store = try await connected(client)
        let provider = claudeProvider()
        var agentEnabled = true
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: store.makeChatRuntime(), provider: provider,
            configuration: { .init(provider: provider, subscriptionConnectionID: store.chatAdmissionID,
                                   supportsSubscriptionWorkspaceReads: store.workspaceReadsAvailable) },
            workspaceBinding: { agentEnabled ? try self.workspace() : nil },
            claudeAgentFallback: { _, _ in agentEnabled = false })
        pane.draft = "List files"
        XCTAssertTrue(pane.send())
        try await wait { !pane.isRunning }
        XCTAssertNil(pane.errorMessage)
        XCTAssertFalse(agentEnabled)
        XCTAssertEqual(pane.messages.map(\.content), ["List files",
            "Agent mode isn't available with Claude Code 2.1.319 yet. This chat will continue in chat mode."])
        pane.draft = "Continue"
        XCTAssertTrue(pane.send())
        try await wait { !pane.isRunning }
        XCTAssertEqual(pane.messages.map(\.content), ["List files",
            "Agent mode isn't available with Claude Code 2.1.319 yet. This chat will continue in chat mode.",
            "Continue", "Text reply"])
        let snapshot = await client.snapshot()
        XCTAssertEqual(snapshot.workspaceCalls, 1)
        XCTAssertEqual(snapshot.textCalls, 1)
        await store.disconnect()
    }

    func testPaneCapturesOriginalClaudeBindingsAndPublishesSuccessfulRead() async throws {
        let client = ClaudeWorkspaceRuntimeFixture()
        let store = try await connected(client)
        let provider = claudeProvider()
        let page = LocalPreviewSession(paneID: UUID())
        defer { page.tearDown() }
        let url = URL(string: "http://localhost/claude-workspace-browser-fixture")!
        page.webView.loadHTMLString("<main>Governed browser fixture</main>", baseURL: url)
        try await wait { page.webView.url == url && page.browserAuthority.documentID != nil }
        try page.allowBrowserAgentOnCurrentSite()
        let browserGrant = try XCTUnwrap(page.browserAuthority.grant)
        var captured: NativeWorkspaceRunBinding?
        let pane = NativeChatPaneStore(
            paneID: UUID(),
            runtime: store.makeChatRuntime(),
            provider: provider,
            configuration: {
                NativeModelConfiguration(
                    provider: provider,
                    subscriptionConnectionID: store.chatAdmissionID,
                    supportsSubscriptionWorkspaceReads: store.workspaceReadsAvailable
                )
            },
            workspaceBinding: {
                let binding = try self.workspace()
                captured = binding
                return binding
            },
            browserBinding: { try NativeBrowserSendTarget(session: page) }
        )

        XCTAssertTrue(store.workspaceReadsAvailable)
        pane.draft = "Read value.txt"
        XCTAssertTrue(pane.send())
        try await wait { !pane.isRunning }

        XCTAssertNil(pane.errorMessage)
        XCTAssertEqual(pane.messages.map(\.content), ["Read value.txt", "Workspace reply"])
        let original = try XCTUnwrap(captured)
        let snapshot = await client.snapshot()
        let received = try XCTUnwrap(snapshot.binding)
        XCTAssertEqual(snapshot.workspaceCalls, 1)
        XCTAssertEqual(snapshot.textCalls, 0)
        XCTAssertEqual(snapshot.handlerOutput, "original native handler")
        XCTAssertTrue(received.workspace.publicationFence === original.publicationFence)
        XCTAssertEqual(received.workspace.configuration, original.configuration)
        XCTAssertEqual(received.browser?.configuration.grantId, browserGrant.id.uuidString.lowercased())
        XCTAssertTrue(snapshot.requestBrowser === received.browser)
        XCTAssertFalse(original.publicationFence.authorize(grantID: original.configuration.grantId))
        await store.disconnect()
    }

    func testInvalidWorkspaceBindingsFailBeforeClientOrNativeHandler() async throws {
        for defect in ["injected", "request", "account", "stale", "revoked"] {
            let client = ClaudeWorkspaceRuntimeFixture()
            let store = try await connected(client)
            let request = try request(store)
            let handlerMarker = ClaudeWorkspaceMarker()
            let workspace = try self.workspace(marker: handlerMarker)
            if defect == "revoked" { workspace.publicationFence.revoke() }
            let binding = NativeSubscriptionRunBinding(
                requestID: defect == "request" ? UUID().uuidString : request.requestID,
                subscriptionConnectionID: defect == "account" ? UUID().uuidString : request.subscriptionConnectionID!,
                workspace: workspace,
                isCurrent: { defect != "stale" }
            )
            let injected: NativeWorkspaceToolHandler?
            if defect == "injected" {
                injected = { _, _ in
                    await handlerMarker.mark()
                    return NativeWorkspaceToolResult(success: true, output: "injected")
                }
            } else { injected = nil }

            do {
                _ = try await collect(store.makeChatRuntime(), request: request, handler: injected, binding: binding)
                XCTFail("Invalid Claude workspace binding was admitted: \(defect)")
            } catch {}

            let snapshot = await client.snapshot()
            let handlerEntered = await handlerMarker.value
            XCTAssertEqual(snapshot.workspaceCalls, 0, defect)
            XCTAssertEqual(snapshot.textCalls, 0, defect)
            XCTAssertFalse(handlerEntered, defect)
            XCTAssertFalse(workspace.publicationFence.authorize(grantID: workspace.configuration.grantId), defect)
            await store.disconnect()
        }
    }

    func testStopRevokesFenceKeepsBusyUntilHandlerDrainsAndAllowsFreshRun() async throws {
        let client = ClaudeWorkspaceRuntimeFixture()
        let store = try await connected(client)
        let runtime = store.makeChatRuntime()
        let handlerGate = ClaudeWorkspaceGate()
        let firstRequest = try request(store)
        let firstBinding = try binding(firstRequest, workspace: workspace(gate: handlerGate))
        let first = Task { try await self.collect(runtime, request: firstRequest, binding: firstBinding) }
        try await wait { await handlerGate.entered }

        let cancelGate = ClaudeWorkspaceGate()
        await client.installCancelGate(cancelGate)
        let cancellation = Task { await runtime.cancel(requestID: firstRequest.requestID) }
        try await wait { await cancelGate.entered }
        XCTAssertFalse(firstBinding.workspace.publicationFence.authorize(grantID: firstBinding.workspace.configuration.grantId))
        let cancelledIDs = await client.snapshot().cancelledRequestIDs
        XCTAssertEqual(cancelledIDs, [firstRequest.requestID])

        let secondRequest = try request(store)
        let secondBinding = try binding(secondRequest)
        do {
            _ = try await collect(runtime, request: secondRequest, binding: secondBinding)
            XCTFail("A second workspace run started before the native handler drained")
        } catch {
            XCTAssertEqual(error as? NativeRuntimeError, .busy)
        }
        XCTAssertFalse(secondBinding.workspace.publicationFence.authorize(grantID: secondBinding.workspace.configuration.grantId))
        let callsWhileHeld = await client.snapshot().workspaceCalls
        XCTAssertEqual(callsWhileHeld, 1)

        await cancelGate.release()
        await handlerGate.release()
        await cancellation.value
        do {
            _ = try await first.value
            XCTFail("Stopped workspace run published after its handler drained")
        } catch {}

        let freshRequest = try request(store)
        let freshBinding = try binding(freshRequest)
        let events = try await collect(runtime, request: freshRequest, binding: freshBinding)
        XCTAssertEqual(events, [.accepted, .delta("Workspace reply"), .completed(text: "Workspace reply", finishReason: "stop", usage: nil)])
        let finalSnapshot = await client.snapshot()
        XCTAssertEqual(finalSnapshot.workspaceCalls, 2)
        await store.disconnect()
    }

    func testDisconnectRevokesOriginalFenceBeforeClientDrainAndRejectsLateOutput() async throws {
        let disconnectGate = ClaudeWorkspaceGate()
        let handlerGate = ClaudeWorkspaceGate()
        let client = ClaudeWorkspaceRuntimeFixture(disconnectGate: disconnectGate)
        let store = try await connected(client)
        let request = try request(store)
        let binding = try binding(request, workspace: workspace(gate: handlerGate))
        let run = Task { try await self.collect(store.makeChatRuntime(), request: request, binding: binding) }
        try await wait { await handlerGate.entered }

        let disconnect = Task { await store.disconnect() }
        try await wait { await disconnectGate.entered }
        XCTAssertFalse(store.workspaceReadsAvailable)
        XCTAssertFalse(binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId))
        let disconnectSnapshot = await client.snapshot()
        let received = try XCTUnwrap(disconnectSnapshot.binding)
        let stillCurrent = await received.isCurrent()
        XCTAssertFalse(stillCurrent)

        await handlerGate.release()
        await disconnectGate.release()
        await disconnect.value
        do {
            _ = try await run.value
            XCTFail("Disconnected workspace run published late output")
        } catch {}
    }

    func testCancelJoinsRuntimeRegistrationEvenWhenClientCancelReturnsBeforeGeneration() async throws {
        let client = ClaudeWorkspaceRuntimeFixture()
        let gate = ClaudeWorkspaceGate()
        let request = try NativeRuntimeGenerateRequest(prompt: "Read", provider: claudeProvider(),
                                                       subscriptionConnectionID: UUID().uuidString)
        let original = try binding(request, workspace: workspace(gate: gate))
        var registrationFinished = false
        var cancelReturned = false
        let runtime = NativeClaudeTextRuntime { _ in
            .init(client: client, isCurrent: { true }, admitWorkspace: { _ in },
                  finishWorkspace: { _ in registrationFinished = true })
        }
        let run = Task { try await self.collect(runtime, request: request, binding: original) }
        try await wait { await gate.entered }
        let cancelled = Task { await runtime.cancel(requestID: request.requestID); cancelReturned = true }
        try await wait { await client.snapshot().cancelledRequestIDs == [request.requestID] }
        // A second actor round trip proves cancelWorkspace returned; generation
        // is independently held in its native callback, not the cancel method.
        _ = await client.snapshot()
        XCTAssertFalse(cancelReturned)
        XCTAssertFalse(registrationFinished)
        await gate.release()
        await cancelled.value
        XCTAssertTrue(registrationFinished)
        do { _ = try await run.value; XCTFail("Cancelled generation completed") } catch {}
        let next = try NativeRuntimeGenerateRequest(prompt: "Read again", provider: claudeProvider(),
                                                    subscriptionConnectionID: request.subscriptionConnectionID)
        let events = try await collect(runtime, request: next, binding: binding(next))
        XCTAssertEqual(events.last, .completed(text: "Workspace reply", finishReason: "stop", usage: nil))
    }

    func testQuitFreezeRevokesOriginalFenceBeforeDrainAndRejectsLateOutput() async throws {
        let disconnectGate = ClaudeWorkspaceGate()
        let handlerGate = ClaudeWorkspaceGate()
        let client = ClaudeWorkspaceRuntimeFixture(disconnectGate: disconnectGate)
        let store = try await connected(client)
        let request = try request(store)
        let binding = try binding(request, workspace: workspace(gate: handlerGate))
        let run = Task { try await self.collect(store.makeChatRuntime(), request: request, binding: binding) }
        try await wait { await handlerGate.entered }

        let preparation = try XCTUnwrap(store.prepareForNativeQuit())
        XCTAssertTrue(preparation.freeze())
        XCTAssertFalse(store.workspaceReadsAvailable)
        XCTAssertFalse(binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId))
        let drain = Task { await preparation.drain() }
        try await wait { await disconnectGate.entered }

        await handlerGate.release()
        await disconnectGate.release()
        let drained = await drain.value
        XCTAssertTrue(drained)
        do {
            _ = try await run.value
            XCTFail("Frozen workspace run published late output")
        } catch {}
    }

    func testUnsupportedWorkspaceFailsClosedWhilePlainTextRemainsAvailable() async throws {
        let client = ClaudeWorkspaceRuntimeFixture(supportsWorkspaceReads: false)
        let store = try await connected(client)
        let runtime = store.makeChatRuntime()
        XCTAssertTrue(store.isConnected)
        XCTAssertFalse(store.workspaceReadsAvailable)

        let workspaceRequest = try request(store)
        let workspaceBinding = try binding(workspaceRequest)
        do {
            _ = try await collect(runtime, request: workspaceRequest, binding: workspaceBinding)
            XCTFail("Unsupported Claude account admitted project reads")
        } catch {
            XCTAssertEqual(error as? NativeRuntimeError, .unsafeCapabilities)
        }
        XCTAssertFalse(workspaceBinding.workspace.publicationFence.authorize(
            grantID: workspaceBinding.workspace.configuration.grantId
        ))
        XCTAssertTrue(store.isConnected)

        let textEvents = try await collect(runtime, request: request(store))
        XCTAssertEqual(textEvents, [.accepted, .delta("Text reply"), .completed(text: "Text reply", finishReason: "stop", usage: nil)])
        let snapshot = await client.snapshot()
        XCTAssertEqual(snapshot.workspaceCalls, 0)
        XCTAssertEqual(snapshot.textCalls, 1)
        await store.disconnect()
    }

    func testDisconnectRevokesRetainedFenceAfterCompletionWasBuffered() async throws {
        let client = ClaudeWorkspaceRuntimeFixture()
        let store = try await connected(client)
        let request = try request(store)
        let binding = try binding(request)
        let runtime = store.makeChatRuntime()
        let stream = runtime.events(
            for: request,
            toolHandler: nil,
            subscriptionBinding: binding
        )
        try await wait { await client.snapshot().finishedWorkspaceCalls == 1 }
        // A successful second request on this same runtime proves its first
        // ownership registration has actually settled, not merely that the
        // provider's synchronous final callback returned.
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        var reused = false
        while !reused && ContinuousClock.now < deadline {
            let probe = try self.request(store)
            do {
                _ = try await collect(runtime, request: probe, binding: self.binding(probe))
                reused = true
            } catch NativeRuntimeError.busy { await Task.yield() }
        }
        XCTAssertTrue(reused, "Runtime must settle before observing buffered delivery")

        XCTAssertTrue(binding.workspace.publicationFence.authorize(
            grantID: binding.workspace.configuration.grantId
        ), "Normal provider completion must not revoke while its output remains buffered")
        await store.disconnect()
        XCTAssertFalse(binding.workspace.publicationFence.authorize(
            grantID: binding.workspace.configuration.grantId
        ), "Account disconnect must revoke a completed run whose output is still buffered")

        var buffered: [NativeRuntimeEvent] = []
        for try await event in stream { buffered.append(event) }
        XCTAssertEqual(buffered, [
            .accepted,
            .delta("Workspace reply"),
            .completed(text: "Workspace reply", finishReason: "stop", usage: nil)
        ])
    }

    private func connected(_ client: ClaudeWorkspaceRuntimeFixture) async throws -> NativeClaudeSubscriptionStore {
        let store = NativeClaudeSubscriptionStore(
            factory: { client },
            openBrowser: { _ in XCTFail("No browser expected"); return false }
        )
        store.reconnectSavedAccount()
        try await wait { store.isConnected }
        return store
    }

    private func claudeProvider() -> NativeLocalModelProvider {
        .init(kind: .claude, providerId: "claude", modelId: "default", baseUrl: "")
    }

    private func request(_ store: NativeClaudeSubscriptionStore) throws -> NativeRuntimeGenerateRequest {
        try .init(
            requestID: UUID().uuidString.lowercased(),
            prompt: "Inspect the project",
            provider: claudeProvider(),
            subscriptionConnectionID: XCTUnwrap(store.chatAdmissionID)
        )
    }

    private func workspace(
        tools: [String] = NativeSubscriptionToolCatalog.readNames,
        gate: ClaudeWorkspaceGate? = nil,
        marker: ClaudeWorkspaceMarker? = nil
    ) throws -> NativeWorkspaceRunBinding {
        try .init(
            configuration: NativeWorkspaceConfiguration(
                grantID: UUID().uuidString.lowercased(),
                tools: tools,
                projectName: "project"
            )
        ) { _, _ in
            await marker?.mark()
            await gate?.hold()
            return .init(success: true, output: "original native handler")
        }
    }

    private func binding(
        _ request: NativeRuntimeGenerateRequest,
        workspace: NativeWorkspaceRunBinding? = nil,
        isCurrent: @escaping @Sendable () async -> Bool = { true }
    ) throws -> NativeSubscriptionRunBinding {
        try .init(
            requestID: request.requestID,
            subscriptionConnectionID: XCTUnwrap(request.subscriptionConnectionID),
            workspace: workspace ?? self.workspace(),
            isCurrent: isCurrent
        )
    }

    private func collect(
        _ runtime: any NativeChatRuntime,
        request: NativeRuntimeGenerateRequest,
        handler: NativeWorkspaceToolHandler? = nil,
        binding: NativeSubscriptionRunBinding? = nil
    ) async throws -> [NativeRuntimeEvent] {
        var events: [NativeRuntimeEvent] = []
        for try await event in runtime.events(for: request, toolHandler: handler, subscriptionBinding: binding) {
            events.append(event)
        }
        return events
    }

    private func wait(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            await Task.yield()
        }
    }
}

private actor ClaudeWorkspaceGate {
    private(set) var entered = false
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?

    func hold() async {
        entered = true
        if !released { await withCheckedContinuation { waiter = $0 } }
    }

    func release() {
        released = true
        waiter?.resume()
        waiter = nil
    }
}

private actor ClaudeWorkspaceMarker {
    private(set) var value = false
    func mark() { value = true }
}

private struct ClaudeWorkspaceRuntimeSnapshot: Sendable {
    let workspaceCalls: Int
    let textCalls: Int
    let binding: NativeSubscriptionRunBinding?
    let requestBrowser: NativeBrowserRunBinding?
    let handlerOutput: String?
    let finishedWorkspaceCalls: Int
    let cancelledRequestIDs: [String]
    let disconnectCalls: Int
}

private actor ClaudeWorkspaceRuntimeFixture: NativeClaudeAccountConnecting {
    nonisolated let supportsWorkspaceReads: Bool
    private let fallbackVersion: String?
    private let disconnectGate: ClaudeWorkspaceGate?
    private var cancelGate: ClaudeWorkspaceGate?
    private var workspaceCalls = 0
    private var textCalls = 0
    private var receivedBinding: NativeSubscriptionRunBinding?
    private var requestBrowser: NativeBrowserRunBinding?
    private var handlerOutput: String?
    private var finishedWorkspaceCalls = 0
    private var cancelledRequestIDs: [String] = []
    private var disconnectCalls = 0
    private var cleanup: NativeRuntimeCleanupState = .pending
    private var disconnectAttempt: Task<NativeRuntimeCleanupState, Never>?

    init(supportsWorkspaceReads: Bool = true, disconnectGate: ClaudeWorkspaceGate? = nil,
         fallbackVersion: String? = nil) {
        self.supportsWorkspaceReads = supportsWorkspaceReads
        self.disconnectGate = disconnectGate
        self.fallbackVersion = fallbackVersion
    }

    func readAccount() async throws -> NativeClaudeAccountSummary? {
        .init(authMethod: "claude.ai", subscriptionType: "pro")
    }

    func login(
        subscription: Bool,
        onChallenge: @escaping @Sendable (NativeClaudeLoginChallenge) async -> Void
    ) async throws {
        throw NativeClaudeAccountError.invalidRequest
    }

    func generateWorkspace(
        _ request: NativeRuntimeGenerateRequest,
        binding: NativeSubscriptionRunBinding,
        onEvent: @escaping @Sendable (NativeRuntimeEvent) throws -> Void
    ) async throws {
        workspaceCalls += 1
        receivedBinding = binding
        requestBrowser = request.browserBinding
        if let fallbackVersion { throw NativeClaudeWorkspaceCapabilityUnavailable(version: fallbackVersion) }
        try onEvent(.accepted)
        let call = NativeWorkspaceToolCall(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.workspace.configuration.grantId,
            toolName: "readFile",
            arguments: .init(path: "value.txt")
        )
        let result = await binding.workspace.handler(call, .unmanaged)
        handlerOutput = result.output
        try onEvent(.delta("Workspace reply"))
        try onEvent(.completed(text: "Workspace reply", finishReason: "stop", usage: nil))
        finishedWorkspaceCalls += 1
    }

    func reserveWorkspace(
        _ request: NativeRuntimeGenerateRequest,
        binding: NativeSubscriptionRunBinding
    ) async throws -> NativeClaudeWorkspaceReservation {
        let receipt = ClaudeWorkspaceFixtureReservationReceipt()
        return NativeClaudeWorkspaceReservation(run: { [self] onEvent in
            guard await receipt.beginRun() else { throw NativeRuntimeError.cancelled }
            do {
                try await generateWorkspace(request, binding: binding, onEvent: onEvent)
                await receipt.finishRun()
            } catch {
                await receipt.finishRun()
                throw error
            }
        }, cleanup: { [self] mode in
            if mode == .cancel, await receipt.beginCancellation() {
                await cancelWorkspace(requestID: request.requestID)
                await receipt.finishCancellation()
            }
            await receipt.waitForRunReturnIfStarted()
            return await receipt.cleanupState
        }, acknowledge: {
            await receipt.canAcknowledge
        })
    }

    func cancelWorkspace(requestID: String) async {
        cancelledRequestIDs.append(requestID)
        await cancelGate?.hold()
    }

    func installCancelGate(_ gate: ClaudeWorkspaceGate) { cancelGate = gate }

    func generateText(
        _ request: NativeRuntimeGenerateRequest,
        onEvent: @escaping @Sendable (NativeRuntimeEvent) async throws -> Void
    ) async throws {
        textCalls += 1
        try await onEvent(.accepted)
        try await onEvent(.delta("Text reply"))
        try await onEvent(.completed(text: "Text reply", finishReason: "stop", usage: nil))
    }

    func cancelText(requestID: String) async {}

    func submitAuthorizationCode(_ value: String, loginID: UUID) async throws {
        throw NativeClaudeAccountError.staleLogin
    }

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
        disconnectCalls += 1
        await disconnectGate?.hold()
        cleanup = .settled
        return cleanup
    }

    func disconnect() async -> Bool { await disconnectState() == .settled }
    var cleanupState: NativeRuntimeCleanupState { cleanup }
    func disconnectState() async -> NativeRuntimeCleanupState { await beginDisconnect().value }
    func observeDisconnectCleanup() -> NativeRuntimeCleanupState {
        _ = beginDisconnect()
        return cleanup
    }

    func snapshot() -> ClaudeWorkspaceRuntimeSnapshot {
        .init(
            workspaceCalls: workspaceCalls,
            textCalls: textCalls,
            binding: receivedBinding,
            requestBrowser: requestBrowser,
            handlerOutput: handlerOutput,
            finishedWorkspaceCalls: finishedWorkspaceCalls,
            cancelledRequestIDs: cancelledRequestIDs,
            disconnectCalls: disconnectCalls
        )
    }
}

private actor ClaudeWorkspaceFixtureReservationReceipt {
    private var runStarted = false
    private var runReturned = false
    private var cancellationStarted = false
    private var cancellationReturned = false
    private var runWaiters: [CheckedContinuation<Void, Never>] = []

    func beginRun() -> Bool {
        guard !runStarted, !cancellationStarted else { return false }
        runStarted = true
        return true
    }

    func finishRun() {
        guard runStarted, !runReturned else { return }
        runReturned = true
        let waiters = runWaiters
        runWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    /// Returns true only for the first caller that owns the fixture's exact
    /// cancellation action. Later cleanup calls observe the same receipt.
    func beginCancellation() -> Bool {
        guard !cancellationStarted else { return false }
        cancellationStarted = true
        return true
    }

    func finishCancellation() { cancellationReturned = true }

    func waitForRunReturnIfStarted() async {
        guard runStarted, !runReturned else { return }
        await withCheckedContinuation { runWaiters.append($0) }
    }

    var cleanupState: NativeRuntimeCleanupState {
        if runStarted, !runReturned { return .pending }
        if cancellationStarted, !cancellationReturned { return .pending }
        return runReturned || cancellationStarted ? .settled : .pending
    }

    var canAcknowledge: Bool { cleanupState == .settled }
}
