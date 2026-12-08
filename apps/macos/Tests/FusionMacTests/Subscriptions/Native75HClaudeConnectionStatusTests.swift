import Foundation
import XCTest
@testable import FusionMac

@MainActor final class Native75HClaudeConnectionStatusTests: XCTestCase {
    func testRestoredAccountCheckShowsConnectedBeforeCatalogFinishes() async throws {
        let account = Claude75HStatusAccount(holdCatalog: true)
        let store = makeStore(account)
        addTeardownBlock { await account.releaseCatalog(); await store.disconnect() }
        store.reconnectSavedAccount()
        try await wait { store.isConnected && store.loadingModels }
        XCTAssertEqual(store.connectionStatusText, "Connected · Claude Pro")
        XCTAssertTrue(store.hasCheckedConnection)
        XCTAssertFalse(store.hasVerifiedTurn)
        await account.releaseCatalog()
    }

    func testSuccessfulStatusCheckIsIndependentOfEmptyOrFailedCatalog() async throws {
        for failCatalog in [false, true] {
            let account = Claude75HStatusAccount(failCatalog: failCatalog)
            let store = makeStore(account)
            addTeardownBlock { await store.disconnect() }
            store.reconnectSavedAccount()
            try await wait { store.isConnected && !store.loadingModels }
            store.loadModels()
            try await wait { !store.loadingModels }
            XCTAssertEqual(store.connectionStatusText, "Connected · Claude Pro")
            XCTAssertTrue(store.hasCheckedConnection)
            XCTAssertFalse(store.hasVerifiedTurn)
            XCTAssertEqual(store.modelStatus != nil, failCatalog)
            await store.disconnect()
        }
    }

    func testPreparedProjectReplyVerifiesOnlySuccessfulCurrentConnection() async throws {
        for failReply in [false, true] {
            let account = Claude75HStatusAccount(failReply: failReply)
            let store = makeStore(account)
            addTeardownBlock { await store.disconnect() }
            store.reconnectSavedAccount()
            try await wait { store.isConnected && !store.loadingModels }
            let ticket = try XCTUnwrap(store.chatAdmissionID)
            let request = try NativeRuntimeGenerateRequest(prompt: "Synthetic project reply",
                provider: .init(kind: .claude, providerId: "claude", modelId: "sonnet", baseUrl: ""),
                timeout: .seconds(5), subscriptionConnectionID: ticket)
            let workspace = try NativeWorkspaceRunBinding(configuration: .init(
                grantID: UUID().uuidString.lowercased(), tools: NativeSubscriptionToolCatalog.readNames)) { _, _ in
                    XCTFail("Status fixture must not execute real tools")
                    return .init(success: false, output: "unused")
                }
            let run = try store.makeChatRuntime().prepareRun(for: request, toolHandler: nil,
                subscriptionBinding: .init(requestID: request.requestID, subscriptionConnectionID: ticket,
                    workspace: workspace, isCurrent: { true }), workspaceBinding: nil)
            do {
                for try await _ in run.events() {}
                XCTAssertFalse(failReply)
            } catch { XCTAssertTrue(failReply) }
            try await wait { await run.cleanup(.finish) == .settled }
            XCTAssertTrue(run.acknowledgeCleanup())
            XCTAssertEqual(store.hasVerifiedTurn, !failReply)
            if !failReply { XCTAssertEqual(store.connectionStatusText, "Connected · Claude Pro") }
            await store.disconnect()
            XCTAssertFalse(store.hasVerifiedTurn)
            XCTAssertFalse(store.hasCheckedConnection)
        }
    }

    /// Analysis fixture: existing identity policy treats a plan-only status change
    /// as an account replacement. The same synthetic principal is present in both
    /// raw status responses but the production summary intentionally omits it.
    func testPlanOnlyStatusChangeUsesExistingAccountChangedPath() async throws {
        let before = try XCTUnwrap(NativeClaudeAccountSummary.parse(Data(
            #"{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","accountId":"same-synthetic-principal","subscriptionType":null}"#.utf8), exitCode: 0))
        let after = try XCTUnwrap(NativeClaudeAccountSummary.parse(Data(
            #"{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","accountId":"same-synthetic-principal","subscriptionType":"pro"}"#.utf8), exitCode: 0))
        let account = Claude75HStatusAccount(summary: before)
        let store = makeStore(account)
        addTeardownBlock { await store.disconnect() }
        store.reconnectSavedAccount()
        try await wait { store.isConnected && !store.loadingModels }
        await account.replaceSummary(after)
        store.loadModels()
        try await wait { if case .failed = store.state { return true }; return false }
        XCTAssertEqual(store.state, .failed("Claude sign-in changed. Connect again before sending."))
        XCTAssertNil(store.chatAdmissionID)
    }

    private func makeStore(_ account: Claude75HStatusAccount) -> NativeClaudeSubscriptionStore {
        .init(factory: { account }, openBrowser: { _ in XCTFail("Synthetic fixture cannot authorize"); return false })
    }
    private func wait(_ predicate: () async -> Bool) async throws {
        for _ in 0..<600 { if await predicate() { return }; try await Task.sleep(for: .milliseconds(5)) }
        throw NativeClaudeAccountError.timedOut
    }
}

private actor Claude75HStatusAccount: NativeClaudeAccountConnecting {
    nonisolated let supportsWorkspaceReads = true
    private var summary: NativeClaudeAccountSummary
    private var holdCatalog: Bool
    private var catalogContinuation: CheckedContinuation<Void, Never>?
    private let failCatalog: Bool, failReply: Bool
    init(summary: NativeClaudeAccountSummary = .init(authMethod: "claude.ai", subscriptionType: "pro"),
         holdCatalog: Bool = false, failCatalog: Bool = false, failReply: Bool = false) {
        self.summary = summary; self.holdCatalog = holdCatalog
        self.failCatalog = failCatalog; self.failReply = failReply
    }
    func replaceSummary(_ summary: NativeClaudeAccountSummary) { self.summary = summary }
    func releaseCatalog() { holdCatalog = false; catalogContinuation?.resume(); catalogContinuation = nil }
    func readAccount() async throws -> NativeClaudeAccountSummary? { summary }
    func models() async throws -> [NativeClaudeModel] {
        if holdCatalog { await withCheckedContinuation { catalogContinuation = $0 } }
        if failCatalog { throw NativeClaudeAccountError.childExited }
        return []
    }
    func reserveWorkspace(_ request: NativeRuntimeGenerateRequest,
                          binding: NativeSubscriptionRunBinding) async throws -> NativeClaudeWorkspaceReservation {
        let failReply = failReply
        return .init(run: { sink in
            if failReply { throw NativeClaudeAccountError.childExited }
            try sink(.accepted)
            try sink(.completed(text: "Synthetic project reply", finishReason: "stop", usage: nil))
        }, cleanup: { _ in .settled }, acknowledge: { true })
    }
    func login(subscription: Bool, onChallenge: @escaping @Sendable (NativeClaudeLoginChallenge) async -> Void) async throws {
        throw NativeClaudeAccountError.invalidRequest
    }
    func disconnect() async -> Bool { await disconnectState() == .settled }
    func disconnectState() async -> NativeRuntimeCleanupState { releaseCatalog(); return .settled }
    var cleanupState: NativeRuntimeCleanupState { get async { .settled } }
    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState { .settled }
}
