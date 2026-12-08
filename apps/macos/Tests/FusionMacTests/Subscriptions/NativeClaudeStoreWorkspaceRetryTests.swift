import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class NativeClaudeStoreWorkspaceRetryTests: XCTestCase {
    func testPendingWorkspaceCancellationRetriesExactDormantRuntimeAndReleasesOriginalRegistration() async throws {
        let gate = ClaudeStoreWorkspaceRetryGate()
        let receipts = ClaudeStoreWorkspaceRetryReceipts(state: .pending)
        let account = ClaudeStoreWorkspaceRetryAccount(receipts: receipts, runGate: gate)
        let store = NativeClaudeSubscriptionStore(factory: { account }, openBrowser: { _ in XCTFail("No browser"); return false })
        addTeardownBlock { await gate.release() }
        store.reconnectSavedAccount()
        try await wait { store.isConnected }
        let (request, binding) = try input(store)
        let runtime = try XCTUnwrap(store.makeChatRuntime() as? NativeClaudeTextRuntime)

        let consumerFinished = expectation(description: "pending workspace consumer finishes")
        let consumer = Task {
            defer { consumerFinished.fulfill() }
            do {
                for try await _ in runtime.events(for: request, toolHandler: nil, subscriptionBinding: binding) {}
            } catch {}
        }
        addTeardownBlock { consumer.cancel() }
        try await waitAsync { await gate.entered }

        let cancellationFinished = expectation(description: "first cancellation returns pending")
        let cancellation = Task {
            await runtime.cancel(requestID: request.requestID)
            cancellationFinished.fulfill()
        }
        addTeardownBlock { cancellation.cancel() }
        try await waitAsync {
            let snapshot = await receipts.snapshot()
            return snapshot.reservationCleanupCalls == 1
        }
        await gate.release()
        try await awaitCompletion(cancellationFinished, task: cancellation, message: "First workspace cancellation did not return")
        try await awaitCompletion(consumerFinished, task: consumer, message: "Pending workspace consumer did not finish")
        try await wait { store.cleanupIncomplete }
        try await waitAsync {
            let snapshot = await receipts.snapshot()
            return snapshot.accountCleanupCalls == 1 && snapshot.reservationCleanupCalls == 2
        }
        XCTAssertEqual(store.cleanupState, .pending)
        let firstRuntimeState = await runtime.workspaceCleanupState(requestID: request.requestID)
        XCTAssertEqual(firstRuntimeState, .pending)
        XCTAssertFalse(store.canConnect)

        await receipts.setState(.settled)
        let retryFinished = expectation(description: "pending store retry returns")
        let retryTask = Task {
            let state = await store.disconnectState()
            retryFinished.fulfill()
            return state
        }
        addTeardownBlock { retryTask.cancel() }
        try await awaitCompletion(retryFinished, task: retryTask, message: "Pending store retry did not return")
        let settled = await retryTask.value
        XCTAssertEqual(settled, .settled)
        XCTAssertEqual(store.cleanupState, .settled)
        let snapshot = await receipts.snapshot()
        XCTAssertEqual(snapshot.runs, 1)
        XCTAssertEqual(snapshot.accountCleanupCalls, 2)
        // The retained delivery has three cleanup attempts before this point:
        // initial runtime cancellation, store's first pending observation, and
        // the exact retained retry. Once that retry settles, the delivery's
        // cancelled finalization invokes its required final exact cancellation
        // before releasing the original registration.
        XCTAssertEqual(snapshot.reservationCleanupCalls, 4)
        XCTAssertEqual(snapshot.acknowledgments, 1)
        XCTAssertEqual(store.state, .disconnected)
        XCTAssertFalse(store.cleanupIncomplete)

        store.reconnectSavedAccount()
        try await wait { store.isConnected }
        let reconnects = await account.readCount
        XCTAssertEqual(reconnects, 2)
        await store.disconnect()
    }

    func testUnknownWorkspaceOrAccountReceiptStaysLockedAfterOptimisticLaterState() async throws {
        let gate = ClaudeStoreWorkspaceRetryGate()
        let receipts = ClaudeStoreWorkspaceRetryReceipts(state: .ownershipUnknown)
        let account = ClaudeStoreWorkspaceRetryAccount(receipts: receipts, runGate: gate)
        let store = NativeClaudeSubscriptionStore(factory: { account }, openBrowser: { _ in XCTFail("No browser"); return false })
        addTeardownBlock { await gate.release() }
        store.reconnectSavedAccount()
        try await wait { store.isConnected }
        let (request, binding) = try input(store)
        let runtime = try XCTUnwrap(store.makeChatRuntime() as? NativeClaudeTextRuntime)

        let consumerFinished = expectation(description: "unknown workspace consumer finishes")
        let consumer = Task {
            defer { consumerFinished.fulfill() }
            do {
                for try await _ in runtime.events(for: request, toolHandler: nil, subscriptionBinding: binding) {}
            } catch {}
        }
        addTeardownBlock { consumer.cancel() }
        try await waitAsync { await gate.entered }
        let cancellationFinished = expectation(description: "unknown cancellation returns")
        let cancellation = Task {
            await runtime.cancel(requestID: request.requestID)
            cancellationFinished.fulfill()
        }
        addTeardownBlock { cancellation.cancel() }
        await gate.release()
        try await awaitCompletion(cancellationFinished, task: cancellation, message: "Unknown workspace cancellation did not return")
        try await awaitCompletion(consumerFinished, task: consumer, message: "Unknown workspace consumer did not finish")
        try await wait { store.cleanupState == .ownershipUnknown }

        await receipts.setState(.settled)
        let retryFinished = expectation(description: "unknown store retry returns")
        let retryTask = Task {
            let state = await store.disconnectState()
            retryFinished.fulfill()
            return state
        }
        addTeardownBlock { retryTask.cancel() }
        try await awaitCompletion(retryFinished, task: retryTask, message: "Unknown store retry did not return")
        let retry = await retryTask.value
        XCTAssertEqual(retry, .ownershipUnknown)
        XCTAssertEqual(store.cleanupState, .ownershipUnknown)
        XCTAssertTrue(store.cleanupIncomplete)
        XCTAssertFalse(store.canConnect)
        let snapshot = await receipts.snapshot()
        XCTAssertEqual(snapshot.runs, 1)
        XCTAssertEqual(snapshot.accountCleanupCalls, 1)
        XCTAssertEqual(snapshot.acknowledgments, 0)
    }

    private func input(_ store: NativeClaudeSubscriptionStore) throws -> (NativeRuntimeGenerateRequest, NativeSubscriptionRunBinding) {
        let ticket = try XCTUnwrap(store.chatAdmissionID)
        let request = try NativeRuntimeGenerateRequest(
            requestID: UUID().uuidString.lowercased(), prompt: "Read project",
            provider: .init(kind: .claude, providerId: "claude", modelId: "default", baseUrl: ""),
            subscriptionConnectionID: ticket
        )
        let workspace = try NativeWorkspaceRunBinding(
            configuration: .init(grantID: UUID().uuidString.lowercased(), tools: NativeSubscriptionToolCatalog.readNames,
                                 projectName: "retry-project")
        ) { _, _ in .init(success: true, output: "read") }
        return (request, .init(requestID: request.requestID, subscriptionConnectionID: ticket, workspace: workspace,
                               isCurrent: { true }))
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

private actor ClaudeStoreWorkspaceRetryGate {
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

private actor ClaudeStoreWorkspaceRetryReceipts {
    struct Snapshot: Sendable {
        let runs: Int
        let accountCleanupCalls: Int
        let reservationCleanupCalls: Int
        let acknowledgments: Int
    }

    private var state: NativeRuntimeCleanupState
    private var runs = 0
    private var accountCleanupCalls = 0
    private var reservationCleanupCalls = 0
    private var acknowledgments = 0

    init(state: NativeRuntimeCleanupState) { self.state = state }
    func setState(_ value: NativeRuntimeCleanupState) { state = value }
    func ran() { runs += 1 }
    func accountCleanup() -> NativeRuntimeCleanupState {
        accountCleanupCalls += 1
        return state
    }
    func reservationCleanup() -> NativeRuntimeCleanupState {
        reservationCleanupCalls += 1
        return state
    }
    func acknowledge() -> Bool {
        acknowledgments += 1
        return state == .settled
    }
    func snapshot() -> Snapshot {
        .init(runs: runs, accountCleanupCalls: accountCleanupCalls,
              reservationCleanupCalls: reservationCleanupCalls, acknowledgments: acknowledgments)
    }
}

private actor ClaudeStoreWorkspaceRetryAccount: NativeClaudeAccountConnecting {
    nonisolated let supportsWorkspaceReads = true
    private let receipts: ClaudeStoreWorkspaceRetryReceipts
    private let runGate: ClaudeStoreWorkspaceRetryGate
    private var cleanup: NativeRuntimeCleanupState = .pending
    private(set) var readCount = 0

    init(receipts: ClaudeStoreWorkspaceRetryReceipts, runGate: ClaudeStoreWorkspaceRetryGate) {
        self.receipts = receipts
        self.runGate = runGate
    }

    func readAccount() async throws -> NativeClaudeAccountSummary? {
        readCount += 1
        return .init(authMethod: "claude.ai", subscriptionType: "pro")
    }
    func login(subscription: Bool, onChallenge: @escaping @Sendable (NativeClaudeLoginChallenge) async -> Void) async throws {
        throw NativeClaudeAccountError.invalidRequest
    }
    func reserveWorkspace(_ request: NativeRuntimeGenerateRequest,
                          binding: NativeSubscriptionRunBinding) async throws -> NativeClaudeWorkspaceReservation {
        .init(run: { [receipts, runGate] _ in
            await receipts.ran()
            await runGate.hold()
        }, cleanup: { [receipts] _ in
            await receipts.reservationCleanup()
        }, acknowledge: { [receipts] in
            await receipts.acknowledge()
        })
    }
    func cancelWorkspace(requestID: String) async {}
    func generateText(_ request: NativeRuntimeGenerateRequest,
                      onEvent: @escaping @Sendable (NativeRuntimeEvent) async throws -> Void) async throws {
        throw NativeRuntimeError.unsafeCapabilities
    }
    func cancelText(requestID: String) async {}
    @discardableResult func disconnect() async -> Bool { await disconnectState() == .settled }
    var cleanupState: NativeRuntimeCleanupState { cleanup }
    func disconnectState() async -> NativeRuntimeCleanupState {
        let observed = await receipts.accountCleanup()
        if cleanup != .ownershipUnknown { cleanup = observed }
        return cleanup
    }
    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState { await disconnectState() }
}
