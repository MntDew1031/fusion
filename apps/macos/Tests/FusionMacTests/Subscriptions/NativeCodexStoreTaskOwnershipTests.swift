import Foundation
import XCTest
@testable import FusionMac

/// Inert account fixtures only. A hook holds the original task after its body;
/// observing the hold therefore cannot be confused with a cancelled task flag.
@MainActor
final class NativeCodexStoreTaskOwnershipTests: XCTestCase {
    func testConnectedAdmissionWaitsForOriginalConnectReturn() async throws {
        let gate = CodexStoreRootGate(), fake = CodexStoreOwnedAccount()
        addTeardownBlock { await gate.release() }
        let store = makeStore(fake, role: .connect, gate: gate)
        store.reconnectSavedAccount()
        try await waitAsync { await gate.entered }
        XCTAssertEqual(store.state, .connecting)
        XCTAssertNil(store.chatAdmissionID)
        store.loadModels(); XCTAssertFalse(store.loadingModels)
        await gate.release()
        try await wait { store.isConnected }
        await store.disconnect()
    }

    func testConnectFailureAndConcurrentDisconnectWaitForOriginalRoot() async throws {
        let gate = CodexStoreRootGate()
        addTeardownBlock { await gate.release() }
        let store = NativeCodexSubscriptionStore(factory: { throw NativeCodexTransportError.invalidRequest },
            openBrowser: { _ in XCTFail("No browser"); return false },
            taskDidReturnBody: { if $0 == .connect { await gate.hold() } })
        store.connect()
        try await waitAsync { await gate.entered }
        var firstReturned = false, secondReturned = false
        let first = Task { await store.disconnect(); firstReturned = true }
        let second = Task { await store.disconnect(); secondReturned = true }
        await spin()
        XCTAssertEqual(store.state, .disconnecting)
        XCTAssertFalse(store.canConnect)
        XCTAssertFalse(firstReturned); XCTAssertFalse(secondReturned)
        await gate.release()
        await first.value; await second.value
        XCTAssertTrue(store.canConnect)
        XCTAssertFalse(store.cleanupIncomplete)
    }

    func testBufferedEarlyLoginCannotPublishReadyFromConnectBody() async throws {
        let gate = CodexStoreRootGate(), fake = CodexStoreOwnedAccount(signedIn: false, earlyLogin: true)
        addTeardownBlock { await gate.release() }
        let store = makeStore(fake, role: .connect, gate: gate)
        store.connect()
        try await waitAsync { await gate.entered }
        XCTAssertEqual(store.state, .verifyingAccount)
        XCTAssertFalse(store.isConnected); XCTAssertNil(store.chatAdmissionID)
        await gate.release()
        try await wait { store.isConnected }
        await store.disconnect()
    }

    func testLoginReadmissionWaitsForCancelledOriginalTimeoutReturn() async throws {
        let gate = CodexStoreRootGate(), fake = CodexStoreOwnedAccount(signedIn: false)
        addTeardownBlock { await gate.release() }
        let store = makeStore(fake, role: .timeout, gate: gate, allowBrowser: true)
        store.connect()
        try await wait { store.state == .awaitingBrowser }
        await fake.completeLogin()
        try await waitAsync { await gate.entered }
        try await waitAsync { await fake.readCount == 2 }
        XCTAssertEqual(store.state, .verifyingAccount)
        XCTAssertNil(store.chatAdmissionID)
        await gate.release()
        try await wait { store.isConnected }
        await store.disconnect()
    }

    func testTimeoutFailureStartsDownstreamBeforeJoiningTimeoutRoot() async throws {
        let gate = CodexStoreRootGate(), fake = CodexStoreOwnedAccount(signedIn: false)
        addTeardownBlock { await gate.release() }
        let store = makeStore(fake, role: .timeout, gate: gate, allowBrowser: true, timeout: .milliseconds(10))
        store.connect()
        try await waitAsync { await gate.entered }
        try await waitAsync { await fake.disconnectCount == 1 }
        XCTAssertEqual(store.state, .disconnecting); XCTAssertFalse(store.canConnect)
        XCTAssertFalse(store.loginTimedOut, "Timeout cause cannot publish before its original root joins")
        await gate.release()
        try await wait { store.canConnect }
        XCTAssertEqual(store.state, .failed("Sign-in timed out. Connect again to retry."))
        XCTAssertTrue(store.loginTimedOut)
    }

    func testTimeoutStillStartsDisconnectConcurrentlyWithLoginCancellation() async throws {
        let fake = CodexStoreOwnedAccount(signedIn: false, cancellationWaitsForDisconnect: true)
        let store = NativeCodexSubscriptionStore(factory: { fake }, openBrowser: { _ in true },
            loginTimeout: .milliseconds(10))
        store.connect()
        try await wait { store.canConnect && store.loginTimedOut }
        let cancellations = await fake.cancelCount, disconnects = await fake.disconnectCount
        XCTAssertEqual(cancellations, 1); XCTAssertEqual(disconnects, 1)
        XCTAssertFalse(store.cleanupIncomplete)
    }

    func testEndedListenerInitiatesDrainWithoutAwaitingItself() async throws {
        let gate = CodexStoreRootGate(), fake = CodexStoreOwnedAccount()
        addTeardownBlock { await gate.release() }
        let store = makeStore(fake, role: .listener, gate: gate)
        store.reconnectSavedAccount(); try await wait { store.isConnected }
        await fake.endEvents()
        try await waitAsync { await gate.entered }
        try await waitAsync { await fake.disconnectCount == 1 }
        XCTAssertEqual(store.state, .disconnecting); XCTAssertFalse(store.canConnect)
        var returned = false
        let disconnect = Task { await store.disconnect(); returned = true }
        await spin(); XCTAssertFalse(returned)
        await gate.release(); await disconnect.value
        XCTAssertTrue(store.canConnect)
    }

    func testModelRefreshRetainsRootThroughAccountChangeAndDisconnect() async throws {
        let gate = CodexStoreRootGate(), fake = CodexStoreOwnedAccount()
        addTeardownBlock { await gate.release() }
        let store = makeStore(fake, role: .models, gate: gate)
        store.reconnectSavedAccount(); try await wait { store.isConnected }
        store.loadModels(); try await waitAsync { await gate.entered }
        XCTAssertTrue(store.loadingModels); XCTAssertEqual(store.models, [])
        await fake.accountChanged()
        try await wait { store.state == .verifyingAccount }
        let reads = await fake.readCount; XCTAssertEqual(reads, 1)
        var returned = false
        let disconnect = Task { await store.disconnect(); returned = true }
        try await waitAsync { await fake.disconnectCount == 1 }
        XCTAssertFalse(returned); XCTAssertFalse(store.canConnect)
        await gate.release(); await disconnect.value
        XCTAssertEqual(store.state, .disconnected); XCTAssertFalse(store.loadingModels)
    }

    func testNormalChatTerminalAndReadmissionWaitForProducerReturn() async throws {
        let gate = CodexStoreRootGate(), fake = CodexStoreOwnedAccount()
        addTeardownBlock { await gate.release() }
        let store = makeStore(fake, role: .chat, gate: gate)
        store.reconnectSavedAccount(); try await wait { store.isConnected }
        let pair = AsyncThrowingStream<NativeRuntimeEvent, Error>.makeStream()
        var events: [NativeRuntimeEvent] = [], returned = false
        let consumer = Task {
            for try await event in pair.stream { events.append(event) }
            returned = true
        }
        store.beginChat(try request(store), continuation: pair.continuation)
        try await waitAsync { await gate.entered }
        await spin()
        XCTAssertEqual(store.activeChatRequestID, "owned-chat")
        XCTAssertFalse(returned)
        XCTAssertFalse(events.contains { if case .completed = $0 { return true }; return false })
        store.loadModels(); XCTAssertFalse(store.loadingModels)
        await gate.release(); try await consumer.value
        XCTAssertEqual(events.last, .completed(text: "fixture", finishReason: "stop", usage: nil))
        XCTAssertNil(store.activeChatRequestID)
        let drains = await fake.disconnectCount; XCTAssertEqual(drains, 0)
        await store.disconnect()
    }

    func testChatFailureTerminalWaitsForProducerAndPhysicalDrain() async throws {
        let gate = CodexStoreRootGate(), fake = CodexStoreOwnedAccount(textFails: true)
        addTeardownBlock { await gate.release() }
        let store = makeStore(fake, role: .chat, gate: gate)
        store.reconnectSavedAccount(); try await wait { store.isConnected }
        let pair = AsyncThrowingStream<NativeRuntimeEvent, Error>.makeStream()
        var returned = false
        let consumer = Task {
            do { for try await _ in pair.stream {} } catch {}
            returned = true
        }
        store.beginChat(try request(store), continuation: pair.continuation)
        try await waitAsync { await gate.entered }
        try await waitAsync { await fake.disconnectCount == 1 }
        XCTAssertFalse(returned); XCTAssertFalse(store.canConnect)
        XCTAssertEqual(store.state, .disconnecting)
        await gate.release(); await consumer.value
        try await wait { store.canConnect }
        XCTAssertNil(store.activeChatRequestID)
    }

    func testCancellationDuringHeldSuccessDoesNotReconnectOrDeliverEarly() async throws {
        let gate = CodexStoreRootGate(), original = CodexStoreOwnedAccount(), successor = CodexStoreOwnedAccount()
        let factory = CodexStoreOwnedFactory([original, successor])
        addTeardownBlock { await gate.release() }
        let store = NativeCodexSubscriptionStore(factory: { await factory.make() }, openBrowser: { _ in XCTFail(); return false },
            taskDidReturnBody: { if $0 == .chat { await gate.hold() } })
        store.reconnectSavedAccount(); try await wait { store.isConnected }
        let pair = AsyncThrowingStream<NativeRuntimeEvent, Error>.makeStream()
        var terminal = false, returned = false
        let consumer = Task {
            do { for try await event in pair.stream { if case .completed = event { terminal = true } } }
            catch { XCTAssertEqual(error as? NativeRuntimeError, .cancelled) }
            returned = true
        }
        store.beginChat(try request(store), continuation: pair.continuation)
        try await waitAsync { await gate.entered }
        let cancellation = Task { await store.cancelChat(requestID: "owned-chat") }
        try await waitAsync { await original.disconnectCount == 1 }
        let heldFactoryCalls = await factory.count; XCTAssertEqual(heldFactoryCalls, 1)
        XCTAssertFalse(returned); XCTAssertFalse(terminal); XCTAssertFalse(store.canConnect)
        await gate.release(); await cancellation.value; await consumer.value
        try await wait { store.isConnected }
        let newFactoryCalls = await factory.count; XCTAssertEqual(newFactoryCalls, 2)
        let newDrains = await successor.disconnectCount; XCTAssertEqual(newDrains, 0)
        XCTAssertFalse(terminal)
        await store.disconnect()
    }

    func testRepeatedNonjoiningObservationPreservesHeldStopReconnectIntent() async throws {
        let gate = CodexStoreRootGate()
        let original = CodexStoreOwnedAccount(), successor = CodexStoreOwnedAccount()
        let factory = CodexStoreOwnedFactory([original, successor])
        addTeardownBlock { await gate.release() }
        let store = NativeCodexSubscriptionStore(factory: { await factory.make() }, openBrowser: { _ in
            XCTFail("No browser")
            return false
        }, taskDidReturnBody: { if $0 == .chat { await gate.hold() } })
        store.reconnectSavedAccount()
        try await wait { store.isConnected }
        let pair = AsyncThrowingStream<NativeRuntimeEvent, Error>.makeStream()
        let consumerFinished = expectation(description: "stopped chat consumer terminates")
        let consumer = Task {
            defer { consumerFinished.fulfill() }
            for try await _ in pair.stream {}
        }
        addTeardownBlock { consumer.cancel() }
        store.beginChat(try request(store), continuation: pair.continuation)
        try await waitAsync { await gate.entered }

        let stopFinished = expectation(description: "held Stop reconnect completes")
        let stop = Task {
            await store.cancelChat(requestID: "owned-chat")
            stopFinished.fulfill()
        }
        addTeardownBlock { stop.cancel() }
        try await waitAsync { await original.disconnectCount == 1 }
        let firstObservation = store.observeDisconnectCleanup()
        let secondObservation = store.observeDisconnectCleanup()
        XCTAssertEqual(firstObservation, .pending)
        XCTAssertEqual(secondObservation, .pending)
        XCTAssertEqual(store.cleanupState, .pending)
        let factoryCallsWhileHeld = await factory.count
        XCTAssertEqual(factoryCallsWhileHeld, 1)

        await gate.release()
        guard await XCTWaiter.fulfillment(of: [stopFinished], timeout: 1) == .completed else {
            stop.cancel()
            consumer.cancel()
            XCTFail("Held Stop did not complete after original root release")
            throw NativeCodexTransportError.timedOut
        }
        await stop.value
        guard await XCTWaiter.fulfillment(of: [consumerFinished], timeout: 1) == .completed else {
            consumer.cancel()
            XCTFail("Stopped chat consumer did not terminate after original root release")
            throw NativeCodexTransportError.timedOut
        }
        _ = try? await consumer.value
        try await wait { store.isConnected }
        let factoryCallsAfterRelease = await factory.count
        XCTAssertEqual(factoryCallsAfterRelease, 2)
        let successorDrains = await successor.disconnectCount
        XCTAssertEqual(successorDrains, 0)
        await store.disconnect()
    }

    func testHeldRetirementHookKeepsStopPendingUntilExactDrainTaskReturns() async throws {
        let chatGate = CodexStoreRootGate()
        let retirementGate = CodexStoreRootGate()
        let original = CodexStoreOwnedAccount(), successor = CodexStoreOwnedAccount()
        let factory = CodexStoreOwnedFactory([original, successor])
        addTeardownBlock {
            await chatGate.release()
            await retirementGate.release()
        }
        let store = NativeCodexSubscriptionStore(factory: { await factory.make() }, openBrowser: { _ in
            XCTFail("No browser")
            return false
        }, taskDidReturnBody: { role in
            if role == .chat { await chatGate.hold() }
            if role == .retirement { await retirementGate.hold() }
        })
        store.reconnectSavedAccount()
        try await wait { store.isConnected }
        let pair = AsyncThrowingStream<NativeRuntimeEvent, Error>.makeStream()
        let consumerFinished = expectation(description: "retirement-held chat consumer terminates")
        let consumer = Task {
            defer { consumerFinished.fulfill() }
            for try await _ in pair.stream {}
        }
        addTeardownBlock { consumer.cancel() }
        store.beginChat(try request(store), continuation: pair.continuation)
        try await waitAsync { await chatGate.entered }

        let stopFinished = expectation(description: "retirement-held Stop reconnect completes")
        let stop = Task {
            await store.cancelChat(requestID: "owned-chat")
            stopFinished.fulfill()
        }
        addTeardownBlock { stop.cancel() }
        try await waitAsync { await original.disconnectCount == 1 }
        await chatGate.release()
        try await waitAsync { await retirementGate.entered }

        let firstObservation = store.observeDisconnectCleanup()
        let secondObservation = store.observeDisconnectCleanup()
        XCTAssertEqual(firstObservation, .pending)
        XCTAssertEqual(secondObservation, .pending)
        XCTAssertEqual(store.cleanupState, .pending)
        let factoryCallsWhileRetirementHeld = await factory.count
        XCTAssertEqual(factoryCallsWhileRetirementHeld, 1)

        await retirementGate.release()
        guard await XCTWaiter.fulfillment(of: [stopFinished], timeout: 1) == .completed else {
            stop.cancel()
            consumer.cancel()
            XCTFail("Stop did not complete after exact retirement task returned")
            throw NativeCodexTransportError.timedOut
        }
        await stop.value
        guard await XCTWaiter.fulfillment(of: [consumerFinished], timeout: 1) == .completed else {
            consumer.cancel()
            XCTFail("Retirement-held chat consumer did not terminate")
            throw NativeCodexTransportError.timedOut
        }
        _ = try? await consumer.value
        try await wait { store.isConnected }
        let factoryCallsAfterRetirement = await factory.count
        XCTAssertEqual(factoryCallsAfterRetirement, 2)
        let successorDrains = await successor.disconnectCount
        XCTAssertEqual(successorDrains, 0)
        await store.disconnect()
    }

    func testLateFactoryIsRetainedAndIncompleteRetryUsesExactOriginalClient() async throws {
        let factoryGate = CodexStoreRootGate(), rootGate = CodexStoreRootGate()
        let original = CodexStoreOwnedAccount(disconnectResults: [false, true]), successor = CodexStoreOwnedAccount()
        let factory = CodexStoreOwnedFactory([original, successor], gate: factoryGate)
        addTeardownBlock { await factoryGate.release(); await rootGate.release() }
        let store = NativeCodexSubscriptionStore(factory: { await factory.make() }, openBrowser: { _ in XCTFail(); return false },
            taskDidReturnBody: { if $0 == .connect { await rootGate.hold() } })
        store.reconnectSavedAccount(); try await waitAsync { await factoryGate.entered }
        var returned = false
        let first = Task { await store.disconnect(); returned = true }
        try await wait { store.state == .disconnecting }
        await factoryGate.release()
        try await waitAsync { await rootGate.entered }
        try await waitAsync { await original.disconnectCount == 1 }
        XCTAssertFalse(returned); XCTAssertFalse(store.canConnect)
        let prepares = await original.prepareCount; XCTAssertEqual(prepares, 0)
        await rootGate.release(); await first.value
        XCTAssertTrue(store.cleanupIncomplete); XCTAssertFalse(store.canConnect)
        store.connect()
        let heldCount = await factory.count; XCTAssertEqual(heldCount, 1)
        await store.disconnect()
        XCTAssertFalse(store.cleanupIncomplete)
        let originalDrains = await original.disconnectCount; XCTAssertEqual(originalDrains, 2)
        store.reconnectSavedAccount(); try await wait { store.isConnected }
        let count = await factory.count; XCTAssertEqual(count, 2)
        let successorDrains = await successor.disconnectCount; XCTAssertEqual(successorDrains, 0)
        await store.disconnect()
    }

    func testTerminatedTerminalDeliveryRetiresExactClient() async throws {
        let gate = CodexStoreRootGate(), fake = CodexStoreOwnedAccount()
        addTeardownBlock { await gate.release() }
        let store = makeStore(fake, role: .chat, gate: gate)
        store.reconnectSavedAccount(); try await wait { store.isConnected }
        let pair = AsyncThrowingStream<NativeRuntimeEvent, Error>.makeStream()
        store.beginChat(try request(store), continuation: pair.continuation)
        try await waitAsync { await gate.entered }
        pair.continuation.finish()
        await gate.release()
        try await waitAsync { await fake.disconnectCount == 1 }
        try await wait { store.canConnect }
        XCTAssertFalse(store.isConnected); XCTAssertNil(store.activeChatRequestID)
    }

    func testQueuedSuccessfulWorkspaceKeepsFenceUntilAccountChange() async throws {
        let fake = CodexStoreOwnedAccount()
        let store = NativeCodexSubscriptionStore(factory: { fake }, openBrowser: { _ in XCTFail(); return false })
        store.reconnectSavedAccount(); try await wait { store.isConnected }
        let request = try request(store), binding = try workspaceBinding(request)
        let pair = AsyncThrowingStream<NativeRuntimeEvent, Error>.makeStream()
        store.beginChat(request, subscriptionBinding: binding, continuation: pair.continuation)
        try await wait { store.activeChatRequestID == nil }
        XCTAssertTrue(binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId))
        let admission = store.chatAdmissionID
        await fake.accountChanged()
        try await wait { store.isConnected && store.chatAdmissionID != admission }
        XCTAssertFalse(binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId))
        await store.disconnect()
    }

    func testConsumedSuccessPreservesFenceAndLaterDisconnectRevokesIt() async throws {
        let fake = CodexStoreOwnedAccount()
        let store = NativeCodexSubscriptionStore(factory: { fake }, openBrowser: { _ in XCTFail(); return false })
        store.reconnectSavedAccount(); try await wait { store.isConnected }
        let request = try request(store), binding = try workspaceBinding(request)
        let pair = AsyncThrowingStream<NativeRuntimeEvent, Error>.makeStream()
        store.beginChat(request, subscriptionBinding: binding, continuation: pair.continuation)
        var completed = false
        for try await event in pair.stream { if case .completed = event { completed = true } }
        XCTAssertTrue(completed)
        XCTAssertTrue(binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId))
        await store.disconnect()
        XCTAssertFalse(binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId))
    }

    private func workspaceBinding(_ request: NativeRuntimeGenerateRequest) throws -> NativeSubscriptionRunBinding {
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(),
            tools: ["readFile"], projectName: "fixture")
        let workspace = try NativeWorkspaceRunBinding(configuration: configuration) { _, _ in .init(success: true, output: "fixture") }
        return .init(requestID: request.requestID, subscriptionConnectionID: try XCTUnwrap(request.subscriptionConnectionID),
            workspace: workspace, isCurrent: { true })
    }

    func testDeinitStartsExactDrainButKeepsClientUntilOriginalListenerReturns() async throws {
        let gate = CodexStoreRootGate(), probe = CodexStoreOrphanProbe()
        addTeardownBlock { await gate.release() }
        var store: NativeCodexSubscriptionStore? = makeOrphanStore(probe: probe, gate: gate, stopped: true)
        store?.reconnectSavedAccount()
        try await wait { store?.isConnected == true }
        weak var originalStore = store
        store = nil
        try await wait { originalStore == nil }
        try await waitAsync { await gate.entered }
        try await wait { probe.trace.snapshot().disconnectResults == [true] }
        XCTAssertNotNil(probe.account)
        XCTAssertNotNil(probe.hookLifetime)
        XCTAssertEqual(probe.trace.snapshot().releasedAccounts, 0)

        await gate.release()
        // The marker is owned only by the hook closure, first by the store and
        // then by original tasks. Its release proves the listener task returned;
        // a released gate or cancellation flag alone would not establish that.
        try await wait { probe.hookLifetime == nil }
        try await wait { probe.account == nil }
        XCTAssertEqual(probe.trace.snapshot().disconnectResults, [true])
        XCTAssertEqual(probe.trace.snapshot().releasedAccounts, 1)
    }

    func testCompletedFalseOrphanDrainRetainsOriginalClientWithoutAutomaticRetry() async throws {
        let gate = CodexStoreRootGate(), probe = CodexStoreOrphanProbe()
        addTeardownBlock { await gate.release() }
        var store: NativeCodexSubscriptionStore? = makeOrphanStore(probe: probe, gate: gate, stopped: false)
        store?.reconnectSavedAccount()
        try await wait { store?.isConnected == true }
        weak var originalStore = store
        store = nil
        try await wait { originalStore == nil }
        try await waitAsync { await gate.entered }
        try await wait { probe.trace.snapshot().disconnectResults == [false] }
        XCTAssertNotNil(probe.account)
        await gate.release()
        try await wait { probe.hookLifetime == nil }
        // This actor barrier follows the synchronous disconnect body. No fixture
        // wait remains, and the only test reference to the client is weak.
        let sawOriginalResult = await originalFalseReturned(probe)
        XCTAssertEqual(sawOriginalResult, true)
        // Observe stability after original-root return and give the outside
        // retirement observer time to finish its finite continuation.
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(2))
            XCTAssertNotNil(probe.account)
            XCTAssertEqual(probe.trace.snapshot().disconnectResults, [false])
        }
        XCTAssertEqual(probe.trace.snapshot().releasedAccounts, 0)
        // The false orphan intentionally remains quarantined by production code;
        // this inert fixture owns no process, filesystem lease, or credentials.
    }

    private func originalFalseReturned(_ probe: CodexStoreOrphanProbe) async -> Bool? {
        // Confine the temporary strong reference needed for actor dispatch to
        // this helper's stack; it is gone before the caller checks retention.
        await probe.account?.hasReturnedFalseDisconnect()
    }

    private func makeOrphanStore(probe: CodexStoreOrphanProbe, gate: CodexStoreRootGate,
                                 stopped: Bool) -> NativeCodexSubscriptionStore {
        let account = CodexStoreOrphanAccount(trace: probe.trace, stopped: stopped)
        let lifetime = CodexStoreHookLifetime()
        probe.account = account; probe.hookLifetime = lifetime
        // Only the store's factory owns this capture. The helper and test retain
        // neither the account nor the hook marker after this function returns.
        return NativeCodexSubscriptionStore(factory: { account }, openBrowser: { _ in XCTFail(); return false },
            taskDidReturnBody: { [lifetime] role in
                if role == .listener { await gate.hold() }
                withExtendedLifetime(lifetime) {}
            })
    }

    private func makeStore(_ fake: CodexStoreOwnedAccount, role: NativeCodexStoreTaskRole,
                           gate: CodexStoreRootGate, allowBrowser: Bool = false,
                           timeout: Duration = .seconds(180)) -> NativeCodexSubscriptionStore {
        NativeCodexSubscriptionStore(factory: { fake }, openBrowser: { _ in
            if !allowBrowser { XCTFail("No browser") }; return allowBrowser
        }, loginTimeout: timeout, taskDidReturnBody: { if $0 == role { await gate.hold() } })
    }
    private func request(_ store: NativeCodexSubscriptionStore) throws -> NativeRuntimeGenerateRequest {
        try .init(requestID: "owned-chat", prompt: "fixture", history: [],
            provider: .init(kind: .codex, providerId: "codex", modelId: "fixture-model", baseUrl: ""),
            timeout: .seconds(2), subscriptionConnectionID: store.chatAdmissionID)
    }
    private func spin() async { for _ in 0..<40 { await Task.yield() } }
    private func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<400 { if predicate() { return }; try await Task.sleep(for: .milliseconds(5)) }
        XCTFail("Original-root fixture did not reach its causal checkpoint")
        throw CodexStoreFixtureFailure.timeout
    }
    private func waitAsync(_ predicate: () async -> Bool) async throws {
        for _ in 0..<400 { if await predicate() { return }; try await Task.sleep(for: .milliseconds(5)) }
        XCTFail("Original-root fixture did not reach its causal checkpoint")
        throw CodexStoreFixtureFailure.timeout
    }
}

private enum CodexStoreFixtureFailure: Error { case timeout }
private actor CodexStoreRootGate {
    private(set) var entered = false
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func hold() async {
        entered = true
        if released { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        released = true
        let pending = waiters; waiters = []
        for waiter in pending { waiter.resume() }
    }
}
private actor CodexStoreOwnedFactory {
    let clients: [CodexStoreOwnedAccount]
    let gate: CodexStoreRootGate?
    private(set) var count = 0
    init(_ clients: [CodexStoreOwnedAccount], gate: CodexStoreRootGate? = nil) { self.clients = clients; self.gate = gate }
    func make() async -> any NativeCodexAccountConnecting {
        let index = count; count += 1
        if index == 0 { await gate?.hold() }
        return clients[min(index, clients.count - 1)]
    }
}
private actor CodexStoreOwnedAccount: NativeCodexAccountConnecting {
    nonisolated let supportsWorkspaceReads = true
    private static let loginID = "33333333-3333-3333-3333-333333333333"
    private var signedIn: Bool
    private let earlyLogin: Bool
    private let textFails: Bool
    private let cancellationWaitsForDisconnect: Bool
    private var disconnectWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var cancelCount = 0
    private var disconnectResults: [Bool]
    private var cleanup: NativeRuntimeCleanupState = .pending
    private let pair = AsyncStream<NativeCodexAccountEvent>.makeStream()
    private(set) var disconnectCount = 0
    private(set) var prepareCount = 0
    private(set) var readCount = 0
    init(signedIn: Bool = true, earlyLogin: Bool = false, textFails: Bool = false, disconnectResults: [Bool] = [true], cancellationWaitsForDisconnect: Bool = false) {
        self.signedIn = signedIn; self.earlyLogin = earlyLogin
        self.textFails = textFails; self.disconnectResults = disconnectResults
        self.cancellationWaitsForDisconnect = cancellationWaitsForDisconnect
    }
    func prepare() { prepareCount += 1 }
    func events() -> AsyncStream<NativeCodexAccountEvent> { pair.stream }
    func readAccount() -> NativeCodexAccountSummary? { readCount += 1; return signedIn ? .init(plan: "plus") : nil }
    func login() async throws -> NativeCodexLoginChallenge {
        if earlyLogin {
            completeLogin()
            // Give the listener its early-completion turn before login returns.
            for _ in 0..<20 { await Task.yield() }
        }
        return try .init(data: Data(#"{"type":"chatgpt","loginId":"33333333-3333-3333-3333-333333333333","authUrl":"https://auth.openai.com/oauth/authorize?state=fixture"}"#.utf8))
    }
    func completeLogin() { signedIn = true; pair.continuation.yield(.loginCompleted(id: Self.loginID, success: true)) }
    func accountChanged() { pair.continuation.yield(.accountChanged) }
    func endEvents() { pair.continuation.finish() }
    func cancelLogin(id: String) async {
        cancelCount += 1
        if cancellationWaitsForDisconnect, disconnectCount == 0 {
            await withCheckedContinuation { disconnectWaiters.append($0) }
        }
    }
    func models() -> [NativeCodexModel] { [.init(id: "fixture-model", displayName: "Fixture", model: "fixture-wire")] }
    func textEvents(model: String, reasoningEffort: String? = nil, transcript: String, timeout: Duration) -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        let pair = AsyncThrowingStream<NativeCodexTextEvent, Error>.makeStream()
        pair.continuation.yield(.accepted)
        if textFails { pair.continuation.finish(throwing: NativeCodexTransportError.childExited) }
        else { pair.continuation.yield(.completed("fixture")); pair.continuation.finish() }
        return pair.stream
    }
    func workspaceReadEvents(model: String, reasoningEffort: String? = nil, transcript: String, binding: NativeSubscriptionRunBinding,
                             timeout: Duration) -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        textEvents(model: model, reasoningEffort: reasoningEffort, transcript: transcript, timeout: timeout)
    }
    func disconnect() -> Bool {
        disconnectCount += 1; pair.continuation.finish()
        let waiting = disconnectWaiters; disconnectWaiters.removeAll(); waiting.forEach { $0.resume() }
        let stopped = disconnectResults.isEmpty ? true : disconnectResults.removeFirst()
        cleanup = stopped ? .settled : .pending
        return stopped
    }
    var cleanupState: NativeRuntimeCleanupState { cleanup }
    func disconnectState() -> NativeRuntimeCleanupState {
        _ = disconnect()
        return cleanup
    }
    func observeDisconnectCleanup() -> NativeRuntimeCleanupState {
        _ = disconnect()
        return cleanup
    }
}

// The probe's weak references cannot themselves keep cleanup owners alive.
@MainActor
private final class CodexStoreOrphanProbe {
    weak var account: CodexStoreOrphanAccount?
    weak var hookLifetime: CodexStoreHookLifetime?
    let trace = CodexStoreOrphanTrace()
}
private final class CodexStoreHookLifetime: @unchecked Sendable {}
private final class CodexStoreOrphanTrace: @unchecked Sendable {
    private let lock = NSLock()
    private var disconnectResults: [Bool] = []
    private var releasedAccounts = 0
    func disconnected(_ result: Bool) { lock.withLock { disconnectResults.append(result) } }
    func released() { lock.withLock { releasedAccounts += 1 } }
    func snapshot() -> (disconnectResults: [Bool], releasedAccounts: Int) {
        lock.withLock { (disconnectResults, releasedAccounts) }
    }
}
private actor CodexStoreOrphanAccount: NativeCodexAccountConnecting {
    private let trace: CodexStoreOrphanTrace
    private let stopped: Bool
    private var didDisconnect = false
    private var cleanup: NativeRuntimeCleanupState = .pending
    private let pair = AsyncStream<NativeCodexAccountEvent>.makeStream()
    init(trace: CodexStoreOrphanTrace, stopped: Bool) { self.trace = trace; self.stopped = stopped }
    deinit { trace.released() }
    func prepare() {}
    func events() -> AsyncStream<NativeCodexAccountEvent> { pair.stream }
    func readAccount() -> NativeCodexAccountSummary? { .init(plan: "plus") }
    func login() throws -> NativeCodexLoginChallenge { throw NativeCodexTransportError.invalidRequest }
    func cancelLogin(id: String) {}
    func models() -> [NativeCodexModel] { [] }
    func disconnect() -> Bool {
        didDisconnect = true
        pair.continuation.finish()
        trace.disconnected(stopped)
        cleanup = stopped ? .settled : .pending
        return stopped
    }
    var cleanupState: NativeRuntimeCleanupState { cleanup }
    func disconnectState() -> NativeRuntimeCleanupState {
        _ = disconnect()
        return cleanup
    }
    func observeDisconnectCleanup() -> NativeRuntimeCleanupState {
        _ = disconnect()
        return cleanup
    }
    func hasReturnedFalseDisconnect() -> Bool { didDisconnect && !stopped }
}
