import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class NativeCodexPolicyCancellationTests: XCTestCase {
    func testExplicitPolicyCancellationDrainsAndRestoresSavedAccount() async throws {
        let factory = PolicyCancellationAccountFactory(disconnectResults: [true, true])
        let store = try await connected(factory)
        let first = try XCTUnwrap(factory.account(at: 0))
        let (request, binding) = try runInputs(store)
        let run = consume(store, request: request, binding: binding)
        try await wait { await first.workspaceStarted }

        binding.workspace.cancellationIntent.cancel()
        binding.workspace.publicationFence.revoke()
        await first.failWorkspace()

        let didFail = await run.value
        XCTAssertTrue(didFail)
        try await wait { store.isConnected && factory.count == 2 }
        XCTAssertFalse(store.cleanupIncomplete)
        XCTAssertNotEqual(store.chatAdmissionID, request.subscriptionConnectionID)
        let disconnectCount = await first.disconnectCount
        XCTAssertEqual(disconnectCount, 1)
        await store.disconnect()
    }

    func testRevokedFenceWithoutCancellationIntentFailsClosed() async throws {
        let factory = PolicyCancellationAccountFactory(disconnectResults: [true])
        let store = try await connected(factory)
        let first = try XCTUnwrap(factory.account(at: 0))
        let (request, binding) = try runInputs(store)
        let run = consume(store, request: request, binding: binding)
        try await wait { await first.workspaceStarted }

        binding.workspace.publicationFence.revoke()
        await first.failWorkspace()

        let didFail = await run.value
        XCTAssertTrue(didFail)
        try await wait {
            if case .failed = store.state { return true }
            return false
        }
        XCTAssertFalse(binding.workspace.cancellationIntent.isCancelled)
        XCTAssertFalse(store.isConnected)
        XCTAssertEqual(factory.count, 1)
        let disconnectCount = await first.disconnectCount
        XCTAssertEqual(disconnectCount, 1)
    }

    func testPolicyCancellationDoesNotReconnectAfterFailedDrain() async throws {
        let factory = PolicyCancellationAccountFactory(disconnectResults: [false])
        let store = try await connected(factory)
        let first = try XCTUnwrap(factory.account(at: 0))
        let (request, binding) = try runInputs(store)
        let run = consume(store, request: request, binding: binding)
        try await wait { await first.workspaceStarted }

        binding.workspace.cancellationIntent.cancel()
        binding.workspace.publicationFence.revoke()
        await first.failWorkspace()

        let didFail = await run.value
        XCTAssertTrue(didFail)
        try await wait { store.cleanupIncomplete }
        XCTAssertFalse(store.isConnected)
        XCTAssertEqual(factory.count, 1)
        let disconnectCount = await first.disconnectCount
        XCTAssertEqual(disconnectCount, 1)
    }

    func testExternalCancelWinsCatchRaceWithoutStartingASecondReplacement() async throws {
        let factory = PolicyCancellationAccountFactory(disconnectResults: [true, true])
        let store = try await connected(factory)
        let first = try XCTUnwrap(factory.account(at: 0))
        let (request, binding) = try runInputs(store)
        let run = consume(store, request: request, binding: binding)
        try await wait { await first.workspaceStarted }

        binding.workspace.cancellationIntent.cancel()
        let stop = Task { await store.cancelChat(requestID: request.requestID) }

        let didFail = await run.value
        XCTAssertTrue(didFail)
        await stop.value
        try await wait { store.isConnected && factory.count == 2 }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(factory.count, 2)
        let disconnectCount = await first.disconnectCount
        XCTAssertEqual(disconnectCount, 1)
        await store.disconnect()
    }

    func testAccountReplacementSupersedesPolicyCatchRecovery() async throws {
        let factory = PolicyCancellationAccountFactory(disconnectResults: [true, true])
        let store = try await connected(factory)
        let first = try XCTUnwrap(factory.account(at: 0))
        let (request, binding) = try runInputs(store)
        let run = consume(store, request: request, binding: binding)
        try await wait { await first.workspaceStarted }

        binding.workspace.cancellationIntent.cancel()
        await first.accountChanged()

        let didFail = await run.value
        XCTAssertTrue(didFail)
        try await wait { store.isConnected && factory.count == 2 }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(factory.count, 2)
        XCTAssertNotEqual(store.chatAdmissionID, request.subscriptionConnectionID)
        let disconnectCount = await first.disconnectCount
        XCTAssertEqual(disconnectCount, 1)
        await store.disconnect()
    }

    private func connected(_ factory: PolicyCancellationAccountFactory) async throws -> NativeCodexSubscriptionStore {
        let store = NativeCodexSubscriptionStore(
            factory: { factory.make() },
            openBrowser: { _ in XCTFail("Policy cancellation must not open a browser"); return false }
        )
        store.reconnectSavedAccount()
        try await wait { store.isConnected }
        return store
    }

    private func runInputs(
        _ store: NativeCodexSubscriptionStore
    ) throws -> (NativeRuntimeGenerateRequest, NativeSubscriptionRunBinding) {
        let connection = try XCTUnwrap(store.chatAdmissionID)
        let request = try NativeRuntimeGenerateRequest(
            requestID: UUID().uuidString,
            prompt: "Read value.txt",
            provider: .init(
                kind: .codex,
                providerId: "codex",
                modelId: "policy-choice",
                baseUrl: ""
            ),
            subscriptionConnectionID: connection
        )
        let configuration = try NativeWorkspaceConfiguration(
            grantID: UUID().uuidString.lowercased(),
            tools: ["readFile"],
            projectName: "Policy project"
        )
        let workspace = try NativeWorkspaceRunBinding(configuration: configuration) { _, _ in
            .init(success: true, output: "fixture")
        }
        let binding = NativeSubscriptionRunBinding(
            requestID: request.requestID,
            subscriptionConnectionID: connection,
            workspace: workspace,
            isCurrent: {
                workspace.publicationFence.authorize(grantID: configuration.grantId)
            }
        )
        return (request, binding)
    }

    private func consume(
        _ store: NativeCodexSubscriptionStore,
        request: NativeRuntimeGenerateRequest,
        binding: NativeSubscriptionRunBinding
    ) -> Task<Bool, Never> {
        Task {
            do {
                for try await _ in store.makeChatRuntime().events(
                    for: request,
                    toolHandler: nil,
                    subscriptionBinding: binding
                ) {}
                return false
            } catch {
                return true
            }
        }
    }

    private func wait(_ predicate: () async -> Bool) async throws {
        for _ in 0..<1_000 {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTFail("Policy cancellation fixture did not settle")
        throw NativeRuntimeError.timedOut
    }
}

private final class PolicyCancellationAccountFactory: @unchecked Sendable {
    private let lock = NSLock()
    private let disconnectResults: [Bool]
    private var accounts: [PolicyCancellationAccount] = []

    init(disconnectResults: [Bool]) {
        self.disconnectResults = disconnectResults
    }

    var count: Int { lock.withLock { accounts.count } }

    func account(at index: Int) -> PolicyCancellationAccount? {
        lock.withLock { accounts.indices.contains(index) ? accounts[index] : nil }
    }

    func make() -> PolicyCancellationAccount {
        lock.withLock {
            let index = accounts.count
            let account = PolicyCancellationAccount(
                disconnectSucceeds: disconnectResults.indices.contains(index) ? disconnectResults[index] : true
            )
            accounts.append(account)
            return account
        }
    }
}

private actor PolicyCancellationAccount: NativeCodexAccountConnecting {
    nonisolated let supportsWorkspaceReads = true
    private let disconnectSucceeds: Bool
    private var cleanup: NativeRuntimeCleanupState = .pending
    private let accountEvents = AsyncStream<NativeCodexAccountEvent>.makeStream()
    private let workspaceEvents = AsyncThrowingStream<NativeCodexTextEvent, Error>.makeStream()
    private(set) var workspaceStarted = false
    private(set) var disconnectCount = 0

    init(disconnectSucceeds: Bool) {
        self.disconnectSucceeds = disconnectSucceeds
    }

    func prepare() {}
    func events() -> AsyncStream<NativeCodexAccountEvent> { accountEvents.stream }
    func readAccount() -> NativeCodexAccountSummary? { .init(plan: "pro") }
    func login() throws -> NativeCodexLoginChallenge { throw NativeCodexTransportError.invalidRequest }
    func cancelLogin(id: String) {}
    func models() -> [NativeCodexModel] {
        [.init(id: "policy-choice", displayName: "Policy fixture", model: "policy-wire-model")]
    }
    func textEvents(
        model: String,
        reasoningEffort: String? = nil,
        transcript: String,
        timeout: Duration
    ) throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        throw NativeCodexTransportError.capabilityNotAdmitted
    }
    func workspaceReadEvents(
        model: String,
        reasoningEffort: String? = nil,
        transcript: String,
        binding: NativeSubscriptionRunBinding,
        timeout: Duration
    ) -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        workspaceStarted = true
        workspaceEvents.continuation.yield(.accepted)
        return workspaceEvents.stream
    }
    func accountChanged() { accountEvents.continuation.yield(.accountChanged) }
    func failWorkspace() { workspaceEvents.continuation.finish(throwing: NativeCodexTransportError.cancelled) }
    func disconnect() -> Bool {
        disconnectCount += 1
        workspaceEvents.continuation.finish(throwing: NativeCodexTransportError.cancelled)
        accountEvents.continuation.finish()
        if cleanup != .ownershipUnknown {
            cleanup = disconnectSucceeds ? .settled : .ownershipUnknown
        }
        return disconnectSucceeds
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
