import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class NativeCodexPreparedRuntimeTests: XCTestCase {
    func testLegacySummaryToolHandlerOverloadRejectsBeforeFakeAccountAdmission() async throws {
        let account = PreparedCodexAccount(), store = makeStore(account)
        store.reconnectSavedAccount()
        try await wait { store.isConnected && store.hasLoadedModels && !store.loadingModels }
        let modelCalls = await account.modelCalls
        let request = try NativeRuntimeGenerateRequest(prompt: "Summarize",
            provider: .init(kind: .codex, providerId: "codex", modelId: "prepared", baseUrl: ""),
            maximumOutputTokens: 1_024, subscriptionConnectionID: store.chatAdmissionID,
            subscriptionPurpose: .summary)
        let runtime: any NativeChatRuntime = store.makeChatRuntime()
        let handler: NativeWorkspaceToolHandler = { _, _ in
            XCTFail("Summary invoked tool handler")
            return .init(success: false, output: "Denied")
        }
        do { for try await _ in runtime.events(for: request, toolHandler: handler) {}; XCTFail("Summary admitted tool handler") }
        catch { XCTAssertEqual(error as? NativeRuntimeError, .unsafeCapabilities) }
        XCTAssertNil(store.activeChatRequestID)
        let finalModels = await account.modelCalls, preparedCalls = await account.preparedCalls
        XCTAssertEqual(finalModels, modelCalls)
        XCTAssertEqual(preparedCalls, 0)
        await store.disconnect()
    }

    func testDirectStoreRejectsSummaryWorkspaceBindingBeforeAccountWork() async throws {
        let store = makeStore(PreparedCodexAccount())
        let connection = UUID().uuidString
        let request = try NativeRuntimeGenerateRequest(requestID: "direct-summary", prompt: "Summarize",
            provider: .init(kind: .codex, providerId: "codex", modelId: "prepared", baseUrl: ""),
            maximumOutputTokens: 1_024, subscriptionConnectionID: connection, subscriptionPurpose: .summary)
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(),
            tools: NativeSubscriptionToolCatalog.readNames)
        let workspace = try NativeWorkspaceRunBinding(configuration: configuration) { _, _ in
            XCTFail("Summary invoked workspace handler")
            return .init(success: false, output: "Denied")
        }
        let binding = NativeSubscriptionRunBinding(requestID: request.requestID,
            subscriptionConnectionID: connection, workspace: workspace, isCurrent: { true })
        let output = AsyncThrowingStream<NativeRuntimeEvent, Error>.makeStream()
        store.beginChat(request, subscriptionBinding: binding, continuation: output.continuation)
        do { for try await _ in output.stream {}; XCTFail("Summary entered account admission") }
        catch { XCTAssertEqual(error as? NativeRuntimeError, .unsafeCapabilities) }
        XCTAssertFalse(workspace.publicationFence.authorize(grantID: configuration.grantId))
        XCTAssertNil(store.activeChatRequestID)
    }

    func testAcceptedCancellationMustFinishApplyingBeforeAcknowledgment() async throws {
        let entered = expectation(description: "cancellation claim entered"), release = DispatchSemaphore(value: 0)
        let owner = NativeCodexPreparedRunOwnership(requestID: "cancel-claim", fence: nil,
            cancellationWillApply: { entered.fulfill(); release.wait() })
        addTeardownBlock { release.signal() }
        let cancelling = Task.detached { owner.requestCancellation() }
        await fulfillment(of: [entered], timeout: 2)
        XCTAssertEqual(owner.state, .settled)
        XCTAssertFalse(owner.acknowledge())
        release.signal(); await cancelling.value
        XCTAssertTrue(owner.acknowledge())
        owner.requestCancellation()
    }

    func testLegacyCancellationSealsRootInstalledAfterCancellation() async throws {
        let legacy = NativeCodexLegacyRunOwnership(requestID: "queued-root", fence: nil)
        XCTAssertTrue(legacy.admit())
        legacy.cancel()
        let gate = PreparedCodexGate()
        let root = Task { await gate.hold() }
        legacy.installRoot(root)
        XCTAssertTrue(root.isCancelled)
        await gate.release(); await root.value
        legacy.finish()
    }

    func testDroppedUnusedTicketReleasesAdmissionWithoutNativeWork() async throws {
        let account = PreparedCodexAccount()
        let directStore = makeStore(account)
        directStore.reconnectSavedAccount(); try await wait { directStore.isConnected }
        let runtime = try XCTUnwrap(directStore.makeChatRuntime() as? NativeCodexChatRuntime)
        var ticket: NativePreparedRuntimeRun? = try runtime.prepareRun(for: try request(directStore),
            toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil)
        XCTAssertNotNil(ticket)
        ticket = nil
        try await wait { directStore.preparedRuns.permits(nil) }
        let calls = await account.preparedCalls
        XCTAssertEqual(calls, 0)
        await directStore.disconnect()
    }

    func testUnusedReservationCancelsSettlesAndAcknowledgesWithoutNativeWork() async throws {
        let account = PreparedCodexAccount(); let store = makeStore(account)
        store.reconnectSavedAccount(); try await wait { store.isConnected && store.hasLoadedModels && !store.loadingModels }
        let initialModelCalls = await account.modelCalls
        let initialPreparedCalls = await account.preparedCalls
        XCTAssertEqual(initialModelCalls, 1, "Connect must complete exactly one automatic catalog discovery")
        XCTAssertEqual(initialPreparedCalls, 0)
        let runtime = try XCTUnwrap(store.makeChatRuntime() as? NativeCodexChatRuntime)
        let run = try runtime.prepareRun(for: try request(store), toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil)
        let state = await run.cleanup(.finish)
        XCTAssertEqual(state, .settled); XCTAssertTrue(run.acknowledgeCleanup())
        let preparedCalls = await account.preparedCalls; let modelCalls = await account.modelCalls
        XCTAssertEqual(preparedCalls, 0); XCTAssertEqual(modelCalls, initialModelCalls, "The unused or cancelled action must not query models")
        _ = try runtime.prepareRun(for: try request(store), toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil)
        await store.disconnect()
    }

    func testCancellationBeforeScheduledMainActorBeginDoesNotReadModelsOrStartNative() async throws {
        let account = PreparedCodexAccount(); let store = makeStore(account)
        store.reconnectSavedAccount(); try await wait { store.isConnected && store.hasLoadedModels && !store.loadingModels }
        let initialModelCalls = await account.modelCalls
        let initialPreparedCalls = await account.preparedCalls
        XCTAssertEqual(initialModelCalls, 1, "Connect must complete exactly one automatic catalog discovery")
        XCTAssertEqual(initialPreparedCalls, 0)
        let runtime = try XCTUnwrap(store.makeChatRuntime() as? NativeCodexChatRuntime)
        let run = try runtime.prepareRun(for: try request(store), toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil)
        _ = run.events(); run.requestCancellation()
        let state = try await settle(run)
        let modelCalls = await account.modelCalls; let preparedCalls = await account.preparedCalls
        XCTAssertEqual(state, .settled); XCTAssertEqual(modelCalls, initialModelCalls, "The unused or cancelled action must not query models"); XCTAssertEqual(preparedCalls, 0)
        XCTAssertTrue(run.acknowledgeCleanup())
        await store.disconnect()
    }

    func testHeldNativeReceiptKeepsPreparedRegistryBusyUntilExactSettlement() async throws {
        let gate = PreparedCodexGate(); let account = PreparedCodexAccount(nativeGate: gate)
        let store = makeStore(account); addTeardownBlock { await gate.release() }
        store.reconnectSavedAccount(); try await wait { store.isConnected }
        let runtime = try XCTUnwrap(store.makeChatRuntime() as? NativeCodexChatRuntime)
        let run = try runtime.prepareRun(for: try request(store), toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil)
        let stream = run.events()
        let consumer = Task { do { for try await _ in stream {} } catch {} }; addTeardownBlock { consumer.cancel() }
        try await waitAsync { await gate.entered }
        let pending = await run.cleanup(.finish); XCTAssertEqual(pending, .pending)
        XCTAssertThrowsError(try runtime.prepareRun(for: try request(store), toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil))
        await gate.release(); try await waitAsync { await run.cleanup(.finish) == .settled }
        await consumer.value; XCTAssertTrue(run.acknowledgeCleanup())
        await store.disconnect()
    }

    func testPendingRetryUsesExactOwnerAndUnknownReceiptCannotAcknowledge() async throws {
        let pending = PreparedCodexAccount(nativeStates: [.pending], disconnectStates: [.settled])
        let pendingStore = makeStore(pending); pendingStore.reconnectSavedAccount(); try await wait { pendingStore.isConnected }
        let runtime = try XCTUnwrap(pendingStore.makeChatRuntime() as? NativeCodexChatRuntime)
        let run = try runtime.prepareRun(for: try request(pendingStore), toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil)
        let stream = run.events()
        let consumer = Task { do { for try await _ in stream {} } catch {} }; addTeardownBlock { consumer.cancel() }
        try await waitAsync { await pending.preparedCalls == 1 }
        try await waitAsync { await run.cleanup(.finish) == .pending }
        let settled = try await settleCancel(run); XCTAssertEqual(settled, .settled); XCTAssertTrue(run.acknowledgeCleanup())
        let disconnectCalls = await pending.disconnectCalls
        XCTAssertEqual(disconnectCalls, 1); await consumer.value; await pendingStore.disconnect()

        let unknown = PreparedCodexAccount(nativeStates: [.ownershipUnknown])
        let unknownStore = makeStore(unknown); unknownStore.reconnectSavedAccount(); try await wait { unknownStore.isConnected }
        let unknownRuntime = try XCTUnwrap(unknownStore.makeChatRuntime() as? NativeCodexChatRuntime)
        let unknownRun = try unknownRuntime.prepareRun(for: try request(unknownStore), toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil)
        let unknownStream = unknownRun.events()
        let unknownConsumer = Task { do { for try await _ in unknownStream {} } catch {} }; addTeardownBlock { unknownConsumer.cancel() }
        try await waitAsync { await unknownRun.cleanup(.finish) == .ownershipUnknown }
        XCTAssertFalse(unknownRun.acknowledgeCleanup()); unknownRun.requestCancellation()
        let unknownState = await unknownRun.cleanup(.cancel)
        XCTAssertEqual(unknownState, .ownershipUnknown); await unknownConsumer.value
    }

    func testAcknowledgedOldTokenCannotCancelSameRequestIDSuccessor() async throws {
        let account = PreparedCodexAccount(); let store = makeStore(account)
        store.reconnectSavedAccount(); try await wait { store.isConnected }
        let runtime = try XCTUnwrap(store.makeChatRuntime() as? NativeCodexChatRuntime)
        let first = try runtime.prepareRun(for: try request(store), toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil)
        let firstStream = first.events()
        let firstConsumer = Task { do { for try await _ in firstStream {} } catch {} }; try await waitAsync { await first.cleanup(.finish) == .settled }
        await firstConsumer.value; XCTAssertTrue(first.acknowledgeCleanup())
        let second = try runtime.prepareRun(for: try request(store), toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil)
        let secondStream = second.events()
        let secondConsumer = Task { do { for try await _ in secondStream {} } catch {} }; try await waitAsync { await account.preparedCalls == 2 }
        first.requestCancellation(); let disconnectCalls = await account.disconnectCalls
        XCTAssertEqual(disconnectCalls, 0)
        try await waitAsync { await second.cleanup(.finish) == .settled }; await secondConsumer.value; XCTAssertTrue(second.acknowledgeCleanup())
        await store.disconnect()
    }

    func testPreparedReservationRejectsLegacyEventsAndLegacyCancelCannotStopIt() async throws {
        let account = PreparedCodexAccount(); let store = makeStore(account)
        store.reconnectSavedAccount(); try await wait { store.isConnected }
        let runtime = try XCTUnwrap(store.makeChatRuntime() as? NativeCodexChatRuntime)
        let run = try runtime.prepareRun(for: try request(store), toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil)
        let legacyRequest = try request(store)
        let legacyFinished = PreparedCodexProbe()
        let legacy = Task { do { for try await _ in runtime.events(for: legacyRequest) {} } catch {}; await legacyFinished.finish() }
        addTeardownBlock { legacy.cancel() }
        try await waitAsync { await legacyFinished.finished }
        await runtime.cancel(requestID: run.requestID)
        let stream = run.events()
        let consumer = Task { do { for try await _ in stream {} } catch {} }; addTeardownBlock { consumer.cancel() }
        try await waitAsync { await account.preparedCalls == 1 }
        let disconnectCalls = await account.disconnectCalls; XCTAssertEqual(disconnectCalls, 0)
        try await waitAsync { await run.cleanup(.finish) == .settled }
        await consumer.value; XCTAssertTrue(run.acknowledgeCleanup())
        await store.disconnect()
    }

    func testHeldChatRootWithholdsTerminalAndKeepsCleanupPending() async throws {
        let gate = PreparedCodexGate(), account = PreparedCodexAccount(), probe = PreparedCodexProbe()
        let store = NativeCodexSubscriptionStore(factory: { account }, openBrowser: { _ in XCTFail("Browser"); return false },
            taskDidReturnBody: { if $0 == .chat { await gate.hold() } })
        addTeardownBlock { await gate.release() }
        store.reconnectSavedAccount(); try await wait { store.isConnected }
        let runtime = try XCTUnwrap(store.makeChatRuntime() as? NativeCodexChatRuntime)
        let run = try runtime.prepareRun(for: try request(store), toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil)
        let stream = run.events()
        let consumer = Task { do { for try await _ in stream {} } catch {}; await probe.finish() }
        addTeardownBlock { consumer.cancel() }
        try await waitAsync { await gate.entered }
        let returnedWhileHeld = await probe.finished; XCTAssertFalse(returnedWhileHeld)
        let pending = await run.cleanup(.finish); XCTAssertEqual(pending, .pending)
        XCTAssertFalse(run.acknowledgeCleanup())
        await gate.release(); try await waitAsync { await probe.finished }
        try await waitAsync { await run.cleanup(.finish) == .settled }
        await consumer.value; XCTAssertTrue(run.acknowledgeCleanup()); await store.disconnect()
    }

    func testPreparedCancellationStartsTypedDisconnectBeforeHeldChatRootJoins() async throws {
        let gate = PreparedCodexGate(), account = PreparedCodexAccount(), probe = PreparedCodexProbe()
        let store = NativeCodexSubscriptionStore(factory: { account }, openBrowser: { _ in XCTFail("Browser"); return false },
            taskDidReturnBody: { if $0 == .chat { await gate.hold() } })
        addTeardownBlock { await gate.release() }
        store.reconnectSavedAccount(); try await wait { store.isConnected }
        let runtime = try XCTUnwrap(store.makeChatRuntime() as? NativeCodexChatRuntime)
        let run = try runtime.prepareRun(for: try request(store), toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil)
        let stream = run.events()
        let consumer = Task { do { for try await _ in stream {} } catch {}; await probe.finish() }
        addTeardownBlock { consumer.cancel() }
        try await waitAsync { await gate.entered }
        run.requestCancellation()
        try await waitAsync { await account.disconnectCalls == 1 }
        let returnedWhileHeld = await probe.finished; XCTAssertFalse(returnedWhileHeld)
        let pending = await run.cleanup(.cancel); XCTAssertEqual(pending, .pending)
        XCTAssertFalse(run.acknowledgeCleanup())
        await gate.release(); try await waitAsync { await probe.finished }
        try await waitAsync { await run.cleanup(.cancel) == .settled }
        await consumer.value; XCTAssertTrue(run.acknowledgeCleanup()); await store.disconnect()
    }

    func testCancelledPreparedRunReconnectsOnlyAfterExactDrainThenAckPermitsSuccessor() async throws {
        let gate = PreparedCodexGate(), original = PreparedCodexAccount(), successor = PreparedCodexAccount()
        let factory = PreparedCodexFactory([original, successor])
        let store = NativeCodexSubscriptionStore(factory: { await factory.make() }, openBrowser: { _ in XCTFail("Browser"); return false },
            taskDidReturnBody: { if $0 == .chat { await gate.hold() } })
        addTeardownBlock { await gate.release() }
        store.reconnectSavedAccount(); try await wait { store.isConnected }
        let runtime = try XCTUnwrap(store.makeChatRuntime() as? NativeCodexChatRuntime)
        let run = try runtime.prepareRun(for: try request(store), toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil)
        let stream = run.events()
        let consumer = Task { do { for try await _ in stream {} } catch {} }; addTeardownBlock { consumer.cancel() }
        try await waitAsync { await gate.entered }; run.requestCancellation()
        try await waitAsync { await original.disconnectCalls == 1 }
        await gate.release(); try await waitAsync { await run.cleanup(.cancel) == .settled }
        await consumer.value; try await wait { store.isConnected }
        let reconnects = await factory.count; XCTAssertEqual(reconnects, 2)
        XCTAssertThrowsError(try runtime.prepareRun(for: try request(store), toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil))
        XCTAssertTrue(run.acknowledgeCleanup())
        let next = try runtime.prepareRun(for: try request(store), toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil)
        let nextState = await next.cleanup(.finish)
        XCTAssertEqual(nextState, .settled); XCTAssertTrue(next.acknowledgeCleanup())
        let successorDrains = await successor.disconnectCalls; XCTAssertEqual(successorDrains, 0)
        await store.disconnect()
    }

    func testPendingPreparedCancellationRetryPreservesOriginalReconnectIntent() async throws {
        let gate = PreparedCodexGate()
        let original = PreparedCodexAccount(disconnectStates: [.pending, .settled]), successor = PreparedCodexAccount()
        let factory = PreparedCodexFactory([original, successor]); let store = NativeCodexSubscriptionStore(factory: { await factory.make() }, openBrowser: { _ in XCTFail("Browser"); return false },
            taskDidReturnBody: { if $0 == .chat { await gate.hold() } })
        addTeardownBlock { await gate.release() }
        store.reconnectSavedAccount(); try await wait { store.isConnected }
        let runtime = try XCTUnwrap(store.makeChatRuntime() as? NativeCodexChatRuntime)
        let run = try runtime.prepareRun(for: try request(store), toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil)
        let stream = run.events()
        let consumer = Task { do { for try await _ in stream {} } catch {} }; addTeardownBlock { consumer.cancel() }
        try await waitAsync { await gate.entered }; run.requestCancellation()
        try await waitAsync { await original.disconnectCalls == 1 }
        await gate.release()
        try await waitAsync { await run.cleanup(.cancel) == .pending }
        let firstFactoryCount = await factory.count; XCTAssertEqual(firstFactoryCount, 1)
        let settled = try await settleCancel(run); XCTAssertEqual(settled, .settled)
        await consumer.value; try await wait { store.isConnected }
        let reconnects = await factory.count; XCTAssertEqual(reconnects, 2)
        XCTAssertTrue(run.acknowledgeCleanup()); await store.disconnect()
    }

    func testLegacySlotBlocksOtherRuntimePreparedReservationUntilCapturedDrainReturns() async throws {
        let gate = PreparedCodexGate(), account = PreparedCodexAccount(legacyGate: gate)
        let store = makeStore(account); addTeardownBlock { await gate.release() }
        store.reconnectSavedAccount(); try await wait { store.isConnected }
        let first = try XCTUnwrap(store.makeChatRuntime() as? NativeCodexChatRuntime)
        let second = try XCTUnwrap(store.makeChatRuntime() as? NativeCodexChatRuntime)
        let legacyRequest = try request(store)
        let legacy = Task { do { for try await _ in first.events(for: legacyRequest) {} } catch {} }
        addTeardownBlock { legacy.cancel() }
        try await waitAsync { await gate.entered }
        XCTAssertThrowsError(try second.prepareRun(for: try request(store), toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil))
        legacy.cancel()
        try await waitAsync { await account.disconnectCalls == 1 }
        await gate.release(); await legacy.value
        try await wait { store.isConnected }
        let prepared = try second.prepareRun(for: try request(store), toolHandler: nil, subscriptionBinding: nil, workspaceBinding: nil)
        // The already-terminated legacy consumer has no identity route to this successor.
        legacy.cancel(); let drains = await account.disconnectCalls; XCTAssertEqual(drains, 1)
        let state = await prepared.cleanup(.finish); XCTAssertEqual(state, .settled); XCTAssertTrue(prepared.acknowledgeCleanup())
        await store.disconnect()
    }

    func testQuitFreezeHeldLegacyRootClearsStaleAdmissionBeforeSavedRecovery() async throws {
        let gate = PreparedCodexGate(), original = PreparedCodexAccount(), successor = PreparedCodexAccount()
        let factory = PreparedCodexFactory([original, successor])
        let store = NativeCodexSubscriptionStore(factory: { await factory.make() }, openBrowser: { _ in XCTFail("Browser"); return false },
            taskDidReturnBody: { if $0 == .chat { await gate.hold() } })
        addTeardownBlock { await gate.release() }
        store.reconnectSavedAccount(); try await wait { store.isConnected }
        let runtime = try XCTUnwrap(store.makeChatRuntime() as? NativeCodexChatRuntime)
        let stream = runtime.events(for: try request(store))
        let consumer = Task { do { for try await _ in stream {} } catch {} }; addTeardownBlock { consumer.cancel() }
        try await waitAsync { await gate.entered }
        let quit = try XCTUnwrap(store.prepareForNativeQuit()); XCTAssertTrue(quit.freeze())
        await gate.release(); await consumer.value
        quit.cancel(); try await wait { store.isConnected }
        XCTAssertNil(store.activeChatRequestID); XCTAssertNotNil(store.chatAdmissionID)
        let reconnects = await factory.count; XCTAssertEqual(reconnects, 2)
        await store.disconnect()
    }

    private func makeStore(_ account: PreparedCodexAccount) -> NativeCodexSubscriptionStore {
        let factory = PreparedCodexFactory([account, PreparedCodexAccount()])
        return .init(factory: { await factory.make() }, openBrowser: { _ in XCTFail("Browser"); return false })
    }
    private func request(_ store: NativeCodexSubscriptionStore) throws -> NativeRuntimeGenerateRequest { try .init(requestID: "prepared-same", prompt: "fixture", history: [], provider: .init(kind: .codex, providerId: "codex", modelId: "prepared", baseUrl: ""), timeout: .seconds(2), subscriptionConnectionID: store.chatAdmissionID) }
    private func wait(_ p: () -> Bool) async throws { for _ in 0..<600 { if p() { return }; try await Task.sleep(for: .milliseconds(5)) }; throw NativeRuntimeError.timedOut }
    private func waitAsync(_ p: () async -> Bool) async throws { for _ in 0..<600 { if await p() { return }; try await Task.sleep(for: .milliseconds(5)) }; throw NativeRuntimeError.timedOut }
    private func settle(_ run: NativePreparedRuntimeRun) async throws -> NativeRuntimeCleanupState { for _ in 0..<600 { let s = await run.cleanup(.finish); if s != .pending { return s }; try await Task.sleep(for: .milliseconds(5)) }; throw NativeRuntimeError.timedOut }
    private func settleCancel(_ run: NativePreparedRuntimeRun) async throws -> NativeRuntimeCleanupState { for _ in 0..<600 { let s = await run.cleanup(.cancel); if s != .pending { return s }; try await Task.sleep(for: .milliseconds(5)) }; throw NativeRuntimeError.timedOut }
}

private actor PreparedCodexGate { private(set) var entered = false; private var released = false; private var waiters: [CheckedContinuation<Void, Never>] = []; func hold() async { entered = true; guard !released else { return }; await withCheckedContinuation { waiters.append($0) } }; func release() { released = true; let w = waiters; waiters = []; w.forEach { $0.resume() } } }
private actor PreparedCodexProbe { private(set) var finished = false; func finish() { finished = true } }
private actor PreparedCodexFactory { private let accounts: [PreparedCodexAccount]; private(set) var count = 0; init(_ accounts: [PreparedCodexAccount]) { self.accounts = accounts }; func make() async -> any NativeCodexAccountConnecting { let index = count; count += 1; return accounts[min(index, accounts.count - 1)] } }

private actor PreparedCodexAccount: NativeCodexAccountConnecting {
    nonisolated let supportsWorkspaceReads = false
    private let nativeGate: PreparedCodexGate?; private let legacyGate: PreparedCodexGate?; private var nativeStates: [NativeRuntimeCleanupState]; private var disconnectStates: [NativeRuntimeCleanupState]
    private let accountEvents = AsyncStream<NativeCodexAccountEvent>.makeStream()
    private(set) var modelCalls = 0; private(set) var preparedCalls = 0; private(set) var disconnectCalls = 0; private var cleanup: NativeRuntimeCleanupState = .pending
    init(nativeGate: PreparedCodexGate? = nil, legacyGate: PreparedCodexGate? = nil, nativeStates: [NativeRuntimeCleanupState] = [.settled], disconnectStates: [NativeRuntimeCleanupState] = [.settled]) { self.nativeGate = nativeGate; self.legacyGate = legacyGate; self.nativeStates = nativeStates; self.disconnectStates = disconnectStates }
    func prepare() async throws {} ; func events() async -> AsyncStream<NativeCodexAccountEvent> { accountEvents.stream }; func readAccount() async throws -> NativeCodexAccountSummary? { .init(plan: "plus") }; func login() async throws -> NativeCodexLoginChallenge { throw NativeCodexTransportError.cancelled }; func cancelLogin(id: String) async {}; func models() async throws -> [NativeCodexModel] { modelCalls += 1; return [.init(id: "prepared", displayName: "Prepared", model: "prepared")] }
    func textEvents(model: String, reasoningEffort: String? = nil, transcript: String, timeout: Duration) async throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> { if let legacyGate { await legacyGate.hold() }; let pair = AsyncThrowingStream<NativeCodexTextEvent, Error>.makeStream(); pair.continuation.yield(.accepted); pair.continuation.yield(.completed("legacy")); pair.continuation.finish(); return pair.stream }
    func workspaceReadEvents(model: String, reasoningEffort: String? = nil, transcript: String, binding: NativeSubscriptionRunBinding, timeout: Duration) async throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> { throw NativeCodexTransportError.capabilityNotAdmitted }
    func preparedTextEvents(model: String, reasoningEffort: String? = nil, transcript: String, timeout: Duration, admission: NativeCodexPreparedNativeAdmission) async throws -> NativeCodexPreparedAccountRun { try admission.check(); preparedCalls += 1; let pair = AsyncThrowingStream<NativeCodexTextEvent, Error>.makeStream(); pair.continuation.yield(.accepted); pair.continuation.yield(.completed("done")); pair.continuation.finish(); return .init(events: pair.stream, waitForSettlement: { [weak self] in guard let self else { return .ownershipUnknown }; await self.nativeGate?.hold(); return await self.nextNative() }) }
    func preparedWorkspaceEvents(model: String, reasoningEffort: String? = nil, transcript: String, binding: NativeSubscriptionRunBinding, timeout: Duration, admission: NativeCodexPreparedNativeAdmission) async throws -> NativeCodexPreparedAccountRun { try await preparedTextEvents(model: model, reasoningEffort: reasoningEffort, transcript: transcript, timeout: timeout, admission: admission) }
    private func nextNative() -> NativeRuntimeCleanupState { nativeStates.isEmpty ? .settled : nativeStates.removeFirst() }
    @discardableResult func disconnect() async -> Bool { await disconnectState() == .settled }; var cleanupState: NativeRuntimeCleanupState { get async { cleanup } }; func disconnectState() async -> NativeRuntimeCleanupState { disconnectCalls += 1; let s = disconnectStates.isEmpty ? .settled : disconnectStates.removeFirst(); if cleanup != .ownershipUnknown { cleanup = s }; return cleanup }; func observeDisconnectCleanup() async -> NativeRuntimeCleanupState { cleanup }
}
