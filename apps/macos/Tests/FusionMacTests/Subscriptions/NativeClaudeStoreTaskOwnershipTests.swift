import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class NativeClaudeStoreTaskOwnershipTests: XCTestCase {
    func testHeldConnectAfterAccountSuccessDelaysReadyAndReadmission() async throws {
        let gate = ClaudeStoreOwnershipGate()
        let account = ClaudeStoreOwnershipAccount(existing: true)
        let factory = ClaudeStoreOwnershipFactory([account])
        addTeardownBlock { await gate.release() }
        let store = makeStore(factory: factory, hook: { if $0 == .connect { await gate.hold() } })

        store.reconnectSavedAccount()
        try await waitAsync { await account.readCount == 1 }
        try await waitAsync { await gate.entered }
        XCTAssertFalse(store.isConnected)
        XCTAssertNil(store.chatAdmissionID)
        store.connect(choice: .console)
        let factoryCallsWhileHeld = await factory.count
        XCTAssertEqual(factoryCallsWhileHeld, 1)

        await gate.release()
        try await wait { store.isConnected }
        XCTAssertNotNil(store.chatAdmissionID)
        let finalFactoryCalls = await factory.count
        XCTAssertEqual(finalFactoryCalls, 1)
        await store.disconnect()
    }

    func testDisconnectStartsLowerBeforeHeldConnectReturns() async throws {
        let gate = ClaudeStoreOwnershipGate()
        let account = ClaudeStoreOwnershipAccount(existing: true)
        let factory = ClaudeStoreOwnershipFactory([account])
        addTeardownBlock { await gate.release() }
        let store = makeStore(factory: factory, hook: { if $0 == .connect { await gate.hold() } })
        store.connect()
        try await waitAsync { await account.readCount == 1 }
        try await waitAsync { await gate.entered }

        let finished = expectation(description: "held connect disconnect finishes")
        let stopping = Task {
            _ = await store.disconnectState()
            finished.fulfill()
        }
        addTeardownBlock { stopping.cancel() }
        try await waitAsync { await account.disconnectCount == 1 }
        XCTAssertEqual(store.cleanupState, .pending)
        XCTAssertEqual(store.state, .stopping)

        await gate.release()
        try await awaitCompletion(finished, task: stopping, message: "Disconnect did not join held connect")
        XCTAssertEqual(store.cleanupState, .settled)
        XCTAssertEqual(store.state, .disconnected)
    }

    func testLateFactoryAfterCancelDrainsExactClientWithoutReadLoginOrSuccessor() async throws {
        let factoryGate = ClaudeStoreOwnershipGate()
        let original = ClaudeStoreOwnershipAccount(existing: true)
        let factory = ClaudeStoreOwnershipFactory([original], gate: factoryGate)
        addTeardownBlock { await factoryGate.release() }
        var browserCalls = 0
        let store = NativeClaudeSubscriptionStore(factory: { await factory.make() }, openBrowser: { _ in
            browserCalls += 1
            return false
        })
        store.connect()
        try await waitAsync { await factoryGate.entered }

        let finished = expectation(description: "late factory cancellation finishes")
        let stopping = Task {
            _ = await store.disconnectState()
            finished.fulfill()
        }
        addTeardownBlock { stopping.cancel() }
        try await wait { store.state == .stopping }
        await factoryGate.release()
        try await waitAsync { await original.disconnectCount == 1 }
        let reads = await original.readCount
        let logins = await original.loginCount
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(logins, 0)
        XCTAssertEqual(browserCalls, 0)
        let factoryCallsWhileJoining = await factory.count
        XCTAssertEqual(factoryCallsWhileJoining, 1)

        try await awaitCompletion(finished, task: stopping, message: "Late factory drain did not finish")
        XCTAssertEqual(store.cleanupState, .settled)
        XCTAssertEqual(store.state, .disconnected)
        let finalFactoryCalls = await factory.count
        XCTAssertEqual(finalFactoryCalls, 1)
    }

    func testHeldManualSubmissionExternalDisconnectStartsLowerBeforeSubmissionJoin() async throws {
        let loginGate = ClaudeStoreOwnershipGate()
        let submissionGate = ClaudeStoreOwnershipGate()
        let account = ClaudeStoreOwnershipAccount(existing: false, loginGate: loginGate, submissionGate: submissionGate)
        let factory = ClaudeStoreOwnershipFactory([account])
        addTeardownBlock {
            await loginGate.release()
            await submissionGate.release()
        }
        let store = makeStore(factory: factory, openBrowser: { _ in true })
        store.connect()
        try await wait { store.state == .awaitingBrowser }
        let loginID = try XCTUnwrap(store.activeLoginID)

        let submissionFinished = expectation(description: "held manual submission returns")
        let submission = Task {
            await store.submitAuthorizationCode("fixture-code#ownership", loginID: loginID)
            submissionFinished.fulfill()
        }
        addTeardownBlock { submission.cancel() }
        try await waitAsync { await account.submissionCount == 1 }
        try await waitAsync { await submissionGate.entered }

        let disconnectFinished = expectation(description: "manual submission disconnect returns")
        let stopping = Task {
            _ = await store.disconnectState()
            disconnectFinished.fulfill()
        }
        addTeardownBlock { stopping.cancel() }
        try await waitAsync { await account.disconnectCount == 1 }
        XCTAssertEqual(store.cleanupState, .pending)

        await submissionGate.release()
        await loginGate.release()
        try await awaitCompletion(disconnectFinished, task: stopping, message: "Disconnect did not join held manual submission")
        try await awaitCompletion(submissionFinished, task: submission, message: "Held manual submission did not return")
        XCTAssertEqual(store.cleanupState, .settled)
    }

    func testHeldRetirementKeepsNonjoiningObservationsPendingAndBlocksConnect() async throws {
        let retirementGate = ClaudeStoreOwnershipGate()
        let original = ClaudeStoreOwnershipAccount(existing: true)
        let successor = ClaudeStoreOwnershipAccount(existing: true)
        let factory = ClaudeStoreOwnershipFactory([original, successor])
        addTeardownBlock { await retirementGate.release() }
        let store = makeStore(factory: factory, hook: { if $0 == .retirement { await retirementGate.hold() } })
        store.connect()
        try await wait { store.isConnected }

        let finished = expectation(description: "retirement-held disconnect finishes")
        let stopping = Task {
            _ = await store.disconnectState()
            finished.fulfill()
        }
        addTeardownBlock { stopping.cancel() }
        try await waitAsync { await original.disconnectCount == 1 }
        try await waitAsync { await retirementGate.entered }
        XCTAssertEqual(store.observeDisconnectCleanup(), .pending)
        XCTAssertEqual(store.observeDisconnectCleanup(), .pending)
        XCTAssertEqual(store.cleanupState, .pending)
        store.connect()
        let factoryCallsWhileHeld = await factory.count
        XCTAssertEqual(factoryCallsWhileHeld, 1)

        await retirementGate.release()
        try await awaitCompletion(finished, task: stopping, message: "Retirement hook did not release disconnect")
        XCTAssertEqual(store.cleanupState, .settled)
        store.connect()
        try await wait { store.isConnected }
        let factoryCallsAfterRelease = await factory.count
        XCTAssertEqual(factoryCallsAfterRelease, 2)
        let successorDisconnects = await successor.disconnectCount
        XCTAssertEqual(successorDisconnects, 0)
        await store.disconnect()
    }

    func testPendingTypedCleanupRetriesExactOriginalClientThenSettles() async throws {
        let original = ClaudeStoreOwnershipAccount(existing: true, drainStates: [.pending, .settled])
        let successor = ClaudeStoreOwnershipAccount(existing: true)
        let factory = ClaudeStoreOwnershipFactory([original, successor])
        let store = makeStore(factory: factory)
        store.connect()
        try await wait { store.isConnected }

        let first = await store.disconnectState()
        XCTAssertEqual(first, .pending)
        XCTAssertEqual(store.cleanupState, .pending)
        XCTAssertTrue(store.cleanupIncomplete)
        store.connect()
        let factoryCallsWhilePending = await factory.count
        XCTAssertEqual(factoryCallsWhilePending, 1)

        let second = await store.disconnectState()
        XCTAssertEqual(second, .settled)
        let originalDisconnects = await original.disconnectCount
        XCTAssertEqual(originalDisconnects, 2)
        XCTAssertFalse(store.cleanupIncomplete)
        store.connect()
        try await wait { store.isConnected }
        let factoryCallsAfterSettlement = await factory.count
        XCTAssertEqual(factoryCallsAfterSettlement, 2)
        await store.disconnect()
    }

    func testUnknownTypedCleanupRemainsLockedDespiteOptimisticBooleanFake() async throws {
        let original = ClaudeStoreOwnershipAccount(existing: true, drainStates: [.ownershipUnknown, .settled], legacyDisconnectResult: true)
        let factory = ClaudeStoreOwnershipFactory([original])
        let store = makeStore(factory: factory)
        store.connect()
        try await wait { store.isConnected }

        let first = await store.disconnectState()
        XCTAssertEqual(first, .ownershipUnknown)
        let retry = await store.disconnectState()
        XCTAssertEqual(retry, .ownershipUnknown)
        XCTAssertEqual(store.cleanupState, .ownershipUnknown)
        XCTAssertTrue(store.cleanupIncomplete)
        XCTAssertFalse(store.canConnect)
        let typedDisconnects = await original.disconnectCount
        XCTAssertEqual(typedDisconnects, 1)
        let legacyCalls = await original.legacyDisconnectCalls
        XCTAssertEqual(legacyCalls, 0)
        store.connect()
        let factoryCalls = await factory.count
        XCTAssertEqual(factoryCalls, 1)
    }

    func testDroppedStoreRetainsLateFactoryClientUntilExactCleanupCompletes() async throws {
        let factoryGate = ClaudeStoreOwnershipGate()
        let original = ClaudeStoreOwnershipAccount(existing: true)
        let factory = ClaudeStoreOwnershipFactory([original], gate: factoryGate)
        addTeardownBlock { await factoryGate.release() }
        var store: NativeClaudeSubscriptionStore? = makeStore(factory: factory)
        store?.connect()
        try await waitAsync { await factoryGate.entered }
        weak var releasedStore = store
        store = nil
        try await wait { releasedStore == nil }

        await factoryGate.release()
        try await waitAsync { await original.disconnectCount == 1 }
        let reads = await original.readCount
        XCTAssertEqual(reads, 0)
        let factoryCalls = await factory.count
        XCTAssertEqual(factoryCalls, 1)
        try await waitAsync { await original.cleanupState == .settled }
        XCTAssertNil(releasedStore)
    }

    func testFrozenQuitHeldConnectRestoresAdmissionOnlyAfterQuitCancel() async throws {
        let connectGate = ClaudeStoreOwnershipGate()
        let account = ClaudeStoreOwnershipAccount(existing: true)
        let factory = ClaudeStoreOwnershipFactory([account])
        addTeardownBlock { await connectGate.release() }
        var browserCalls = 0
        let store = makeStore(factory: factory, openBrowser: { _ in browserCalls += 1; return true },
                              hook: { if $0 == .connect { await connectGate.hold() } })
        store.connect()
        try await waitAsync { await account.readCount == 1 }
        let quit = try XCTUnwrap(store.prepareForNativeQuit())
        XCTAssertTrue(quit.freeze())
        await connectGate.release()
        XCTAssertNil(store.chatAdmissionID)
        XCTAssertEqual(browserCalls, 0)

        quit.cancel()
        try await wait { store.chatAdmissionID != nil }
        XCTAssertEqual(browserCalls, 0)
        await store.disconnect()
    }

    func testFrozenQuitBeforeScheduledConnectDefersFactoryUntilCancelExactlyOnce() async throws {
        let account = ClaudeStoreOwnershipAccount(existing: true)
        let factory = ClaudeStoreOwnershipFactory([account])
        var browserCalls = 0
        let store = makeStore(factory: factory, openBrowser: { _ in browserCalls += 1; return true })

        store.connect()
        let quit = try XCTUnwrap(store.prepareForNativeQuit())
        XCTAssertTrue(quit.freeze())
        try await Task.sleep(for: .milliseconds(50))
        let factoryCallsWhileFrozen = await factory.count
        XCTAssertEqual(factoryCallsWhileFrozen, 0)
        XCTAssertNil(store.chatAdmissionID)
        XCTAssertEqual(browserCalls, 0)

        quit.cancel()
        try await wait { store.isConnected }
        let factoryCallsAfterCancel = await factory.count
        XCTAssertEqual(factoryCallsAfterCancel, 1)
        XCTAssertNotNil(store.chatAdmissionID)
        XCTAssertEqual(browserCalls, 0)
        await store.disconnect()
    }

    func testFrozenDeferredChallengeAfterSuccessfulLoginNeverOpensStaleBrowser() async throws {
        let challengeGate = ClaudeStoreOwnershipGate()
        let account = ClaudeStoreOwnershipAccount(existing: false, challengeGate: challengeGate, loginSucceeds: true)
        let factory = ClaudeStoreOwnershipFactory([account])
        addTeardownBlock { await challengeGate.release() }
        var browserCalls = 0
        let store = makeStore(factory: factory, openBrowser: { _ in browserCalls += 1; return true })
        store.connect()
        try await waitAsync { await account.loginCount == 1 }
        try await waitAsync { await challengeGate.entered }

        let quit = try XCTUnwrap(store.prepareForNativeQuit())
        XCTAssertTrue(quit.freeze())
        await challengeGate.release()
        try await waitAsync { await account.successfulLogins == 1 }
        XCTAssertEqual(browserCalls, 0)
        XCTAssertNil(store.chatAdmissionID)

        quit.cancel()
        try await wait { store.isConnected }
        XCTAssertNotNil(store.chatAdmissionID)
        XCTAssertEqual(browserCalls, 0)
        await store.disconnect()
    }

    private func makeStore(
        factory: ClaudeStoreOwnershipFactory,
        openBrowser: @escaping @MainActor (URL) -> Bool = { _ in false },
        hook: @escaping @Sendable (NativeClaudeStoreTaskRole) async -> Void = { _ in }
    ) -> NativeClaudeSubscriptionStore {
        NativeClaudeSubscriptionStore(factory: { await factory.make() }, openBrowser: openBrowser, taskDidReturnBody: hook)
    }

    private func wait(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func waitAsync(_ predicate: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await predicate()) {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func awaitCompletion<T>(
        _ expectation: XCTestExpectation,
        task: Task<T, Never>,
        message: String
    ) async throws {
        guard await XCTWaiter.fulfillment(of: [expectation], timeout: 3) == .completed else {
            task.cancel()
            XCTFail(message)
            throw NativeRuntimeError.timedOut
        }
        _ = await task.value
    }
}

private actor ClaudeStoreOwnershipGate {
    private(set) var entered = false
    private var released = false
    private var waiters = [CheckedContinuation<Void, Never>]()

    func hold() async {
        entered = true
        guard !released else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

private actor ClaudeStoreOwnershipFactory {
    private let accounts: [ClaudeStoreOwnershipAccount]
    private let gate: ClaudeStoreOwnershipGate?
    private(set) var count = 0

    init(_ accounts: [ClaudeStoreOwnershipAccount], gate: ClaudeStoreOwnershipGate? = nil) {
        self.accounts = accounts
        self.gate = gate
    }

    func make() async -> any NativeClaudeAccountConnecting {
        let index = count
        count += 1
        if index == 0 { await gate?.hold() }
        return accounts[min(index, accounts.count - 1)]
    }
}

private actor ClaudeStoreOwnershipAccount: NativeClaudeAccountConnecting {
    private static let challenge = NativeClaudeLoginChallenge(url: URL(string: "https://claude.com/cai/oauth/authorize?state=ownership")!)
    private var existing: Bool
    private let challengeGate: ClaudeStoreOwnershipGate?
    private let loginGate: ClaudeStoreOwnershipGate?
    private let loginSucceeds: Bool
    private let submissionGate: ClaudeStoreOwnershipGate?
    private let disconnectGate: ClaudeStoreOwnershipGate?
    private var drainStates: [NativeRuntimeCleanupState]
    private let legacyDisconnectResult: Bool
    private var cleanup: NativeRuntimeCleanupState = .pending
    private var disconnectAttempt: (id: UUID, task: Task<NativeRuntimeCleanupState, Never>)?
    private(set) var readCount = 0
    private(set) var loginCount = 0
    private(set) var submissionCount = 0
    private(set) var successfulLogins = 0
    private(set) var disconnectCount = 0
    private(set) var legacyDisconnectCalls = 0

    init(
        existing: Bool,
        challengeGate: ClaudeStoreOwnershipGate? = nil,
        loginGate: ClaudeStoreOwnershipGate? = nil,
        submissionGate: ClaudeStoreOwnershipGate? = nil,
        disconnectGate: ClaudeStoreOwnershipGate? = nil,
        drainStates: [NativeRuntimeCleanupState] = [.settled],
        legacyDisconnectResult: Bool = false,
        loginSucceeds: Bool = false
    ) {
        self.existing = existing
        self.challengeGate = challengeGate
        self.loginGate = loginGate
        self.submissionGate = submissionGate
        self.disconnectGate = disconnectGate
        self.drainStates = drainStates
        self.legacyDisconnectResult = legacyDisconnectResult
        self.loginSucceeds = loginSucceeds
    }

    func readAccount() async throws -> NativeClaudeAccountSummary? {
        readCount += 1
        return existing ? .init(authMethod: "claude.ai", subscriptionType: "pro") : nil
    }

    func login(subscription: Bool, onChallenge: @escaping @Sendable (NativeClaudeLoginChallenge) async -> Void) async throws {
        loginCount += 1
        await challengeGate?.hold()
        await onChallenge(Self.challenge)
        await loginGate?.hold()
        if loginSucceeds {
            existing = true
            successfulLogins += 1
            return
        }
        throw NativeClaudeAccountError.cancelled
    }

    func submitAuthorizationCode(_ value: String, loginID: UUID) async throws {
        submissionCount += 1
        await submissionGate?.hold()
    }

    func generateText(
        _ request: NativeRuntimeGenerateRequest,
        onEvent: @escaping @Sendable (NativeRuntimeEvent) async throws -> Void
    ) async throws {
        throw NativeRuntimeError.unsafeCapabilities
    }

    func cancelText(requestID: String) async {}
    func cancelWorkspace(requestID: String) async {}

    @discardableResult
    func disconnect() async -> Bool {
        legacyDisconnectCalls += 1
        return legacyDisconnectResult
    }

    private func beginDisconnect() -> (id: UUID, task: Task<NativeRuntimeCleanupState, Never>) {
        if let disconnectAttempt { return disconnectAttempt }
        if cleanup != .ownershipUnknown { cleanup = .pending }
        let id = UUID()
        let attempt = Task<NativeRuntimeCleanupState, Never> { [weak self] in
            guard let self else { return .ownershipUnknown }
            return await self.completeDisconnect()
        }
        let receipt: (id: UUID, task: Task<NativeRuntimeCleanupState, Never>) = (id: id, task: attempt)
        disconnectAttempt = receipt
        return receipt
    }

    private func completeDisconnect() async -> NativeRuntimeCleanupState {
        disconnectCount += 1
        await disconnectGate?.hold()
        let state = drainStates.isEmpty ? cleanup : drainStates.removeFirst()
        if cleanup != .ownershipUnknown { cleanup = state }
        return cleanup
    }

    var cleanupState: NativeRuntimeCleanupState { cleanup }
    func disconnectState() async -> NativeRuntimeCleanupState {
        let attempt = beginDisconnect()
        let state = await attempt.task.value
        if state == .pending, disconnectAttempt?.id == attempt.id { disconnectAttempt = nil }
        return state
    }
    func observeDisconnectCleanup() -> NativeRuntimeCleanupState {
        _ = beginDisconnect()
        return cleanup
    }
}
